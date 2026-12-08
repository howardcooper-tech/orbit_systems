# Venue Mesh Fence Governance — Authorization Contract

**Environment reviewed:** Orbit Systems Production `aprspmeofvyaftsbnrry`  
**Status:** Product-owner direction captured; implementation specification only. No production schema, RLS, RPC, or data changes were made.

## Owner-approved role responsibilities

### Command — transport and macro-fence operations
- Command users may record bus arrival/departure fence events for trips in their own district.
- Command creates the trip's **macro fence**: the broad operational perimeter used to establish the event/venue boundary and coordinate bus/transport operations.
- The Command-created macro fence is visible to authorized Central users for verification and coordination.
- Command does not get to silently replace a Central-authored inner venue safety zone.

### Central — district safety-zone authority
- Central users may also record bus arrival/departure fence events for trips in their own district.
- Central can view Command's macro fence and its creator, creation time, revision/status, and verification history.
- Central creates the **venue safety geofence**: the on-site safety zone governing the trip-goer / student safety area.
- The venue safety geofence is a distinct geometry from the macro fence and parking/transport fence. Central's edits must not overwrite either of those geometries.
- The system should make the relationship visible: venue safety geofence should be contained within the macro perimeter when the polygons are spatially compatible; violations should be surfaced for review rather than silently accepted.

## Existing production schema and implications

The current `public.field_trip_venues` table has only:
- `macro_geofence_polygon geography`
- `parking_area_polygon geography`
- `emergency_buffer_meters integer`
- `tenant_id uuid`

There is no distinct Central-owned venue safety-zone geometry or fence approval/revision metadata in this table today.

Current usage:
- `venue_mesh_record_heartbeat` reads `macro_geofence_polygon` to compute actor boundary state.
- `satellite_mark_venue_arrival` uses `macro_geofence_polygon` to validate on-site arrival.
- `venue_mesh_record_transport_position` reads `parking_area_polygon` for bus arrival/departure fence transitions.
- RLS on `field_trip_venues` enforces tenant equality for authenticated users but does not, by itself, distinguish Command from Central authority.

## Required implementation shape

Do not overload the two existing geometries. Add an independently governed venue safety-zone geometry and explicit audit metadata. A suitable data contract should preserve:
- macro fence geometry, author (Command), authored timestamp, revision, status, and Central verification decision/actor/timestamp;
- venue safety-zone geometry, author (Central), authored timestamp, revision, status;
- parking/transport fence geometry as a separate operational boundary;
- immutable audit events for create, revise, verify, reject, and retire actions.

The write RPCs must derive identity and role from `auth.uid()`, `staff_profiles`, and the trip's tenant/district. Do not accept a caller-supplied role, tenant, or author ID as authority. Both Command and Central transport-fence recording must verify an active staff profile and same-district trip. The database should record the authenticated actor on each transition.

The geometry-write RPCs should:
1. Require a signed-in user, `VENUE_MESH` capability, active staff profile, and matching tenant/district.
2. Allow only Command to create/revise the macro fence.
3. Allow only Central to create/revise the venue safety geofence.
4. Expose the Command macro fence read-only to Central for verification/coordination.
5. Validate polygon type, SRID 4326, non-empty/valid geometry, reasonable area, and coordinate bounds.
6. Check the venue safety zone against the macro perimeter and return a reviewable validation result when it extends outside.
7. Write append-only audit events and keep previous revisions recoverable.
8. Keep direct table writes from becoming an authorization bypass; use narrowly scoped RPCs and restrict grants accordingly.

## Emergency-adoption correction remains required

The deployed `venue_mesh_begin_emergency_adoption` has a set-validation flaw: it checks that at least one requested student belongs to the failed actor, then marks every supplied student ID pending transfer. It also derives a default receiving role of `NODE` when the receiver is not in the Satellite roster, without consistently proving a current same-session Node/co-Node assignment.

The correction must:
- reject null, empty, or duplicate student arrays;
- lock and validate every requested accountability row in the same trip/session;
- require every row to be actively owned by `p_failed_actor_id` before changing any row;
- require receiving actor to be an eligible same-trip/same-session Node, active co-Node, Satellite, or Lead Satellite using the same role derivation already used by `venue_mesh_record_heartbeat`;
- update exactly the validated student set, with row-count equality;
- preserve receiving actor physical confirmation and separate Lead/Satellite authority confirmation;
- on final confirmation, verify all requested rows are still pending transfer and update count equals the adoption's student array cardinality before marking the adoption completed.

## Transport-position correction

The deployed `venue_mesh_record_transport_position` currently checks trip tenant, bus district, phase, and parking polygon, but does not authorize the caller's role. Owner-approved caller roles are:
- `Command`
- `Central`

The function should additionally require an active `staff_profiles` row for `auth.uid()`, matching the trip's tenant/district, and a role in that exact allowlist. Continue validating that the bus belongs to the same tenant. Preserve audit attribution to `auth.uid()`.

## Verification matrix

| Scenario | Expected |
|---|---|
| Command records bus arrival/departure for own-district trip | Allow |
| Central records bus arrival/departure for own-district trip | Allow |
| Pilot/Node/parent records transport fence event through this RPC | Deny |
| Command creates/revises macro fence for own-district trip | Allow |
| Central views Command macro fence and audit/revision state | Allow, read-only verification workflow |
| Central creates/revises venue safety geofence | Allow |
| Command creates/revises Central venue safety geofence | Deny |
| Central edit attempts to overwrite macro or parking geometry | Deny |
| Cross-tenant/district caller attempts any write | Deny |
| Venue safety geofence extends outside macro perimeter | Return explicit validation warning/review state |
| Emergency adoption includes one student not owned by failed actor | Reject entire request; no rows changed |
| Emergency adoption includes empty or duplicate IDs | Reject; no rows changed |
| Receiving actor is not eligible in the same trip/session | Reject |
| Valid Node receiver confirms physically, then authorized Lead/Satellite confirms | Complete with exact row-count match |

## Deployment guardrail

This is a specification, not an applied migration. Do not deploy until the SQL migration and regression tests are reviewed against the full table definitions, trigger behavior, grant model, and existing clients. No production data has been changed.
