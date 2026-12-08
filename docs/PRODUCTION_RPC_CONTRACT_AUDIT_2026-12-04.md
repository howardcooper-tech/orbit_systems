# Production RPC Contract and Authorization Audit

**Environment:** Orbit Systems Production `aprspmeofvyaftsbnrry`  
**Audit date:** 2026-12-04  
**Method:** Read-only PostgreSQL catalog inspection and review of deployed function definitions. No production rows, grants, policies, or function bodies were changed by this audit.

## Executive result

The production database already contains substantial Node, Trust, Point, and Venue Mesh RPC implementations. The correct next step is to map clients to these exact contracts, not create parallel RPCs.

Two Venue Mesh functions remain blocked for broad mobile enablement:

1. `venue_mesh_record_transport_position` verifies trip tenant, bus tenant, phase, and geofence, but does not visibly verify that `auth.uid()` is an authorized operator for that bus/trip.
2. `venue_mesh_begin_emergency_adoption` validates ownership for at least one requested student, then updates all supplied student IDs. It also does not consistently prove the receiving actor is an eligible member of the same active mesh session when an authorized lead/admin initiates the adoption.

Neither function was modified or revoked. Production remains unchanged.

## Newly verified authorization details

### Emergency adoption

The current function body:
- Checks that at least one row in `venue_mesh_accountability` for the session has `owner_actor_id = p_failed_actor_id` and a student ID in the supplied array.
- Then updates every accountability row in the session whose student ID appears in the supplied array, regardless of whether each row was owned by the failed actor.
- Does not reject an empty or duplicate student array explicitly.
- Allows an authority caller to nominate a receiving actor without applying the same receiving-actor eligibility check used when the caller is the receiving actor.
- Assigns receiving role using `transit_hierarchy_for`; if the nominated actor is not in the roster it falls through to `NODE`.

The existing, already-used Venue Mesh heartbeat role model is grounded in these records:
- `transit_satellite_roster` hierarchy roles: `primary_lead`, `co_lead`, `basic`.
- `trip_chaperone_groups.node_id` for assigned Node.
- `venue_mesh_co_nodes` for active co-Node relationship.
- The heartbeat maps these to `LEAD_SATELLITE`, `SATELLITE`, `CO_NODE`, and `NODE`.

The remediation should be all-or-nothing: require a non-empty, duplicate-free set; prove every requested student has an active accountability row owned by the failed actor in the same session; prove the receiving actor is eligible under the established trip/session role model; then transition only those validated rows to pending transfer. Keep the existing physical confirmation and Lead/Satellite authority confirmation as separate steps. The final confirmation function should also verify that the number of rows transitioned equals the requested set size before marking the adoption completed.

### Transport fence position

The current function:
- Calls `venue_mesh_assert_trip_tenant`, which requires authentication, matching JWT tenant, and the Venue Mesh capability.
- Verifies the bus is in the same district/tenant.
- Validates `ARRIVAL` / `DEPARTURE` and computes the parking polygon transition server-side.
- Writes `recorded_by = auth.uid()` and an audit event.
- Does not check the caller's trip roster, Node assignment, bus assignment, driver assignment, gateway session, or Command authority before writing.

The existing heartbeat function has an established trip-role check for Lead/Satellite, Co-Node, and assigned Node. That is not by itself proof of vehicle-operation authority. Before remediation, the product owner must confirm whether transport fence events may be recorded by:
- only the assigned driver/Pilot or authorized vehicle gateway; or
- those actors plus authorized Command/dispatch personnel.

Once defined, enforce it using the actual trip/bus assignment and/or active gateway session. Do not accept a caller-supplied role as proof.

## Previously verified client-callable contracts

All entries below were present in `public` and had `anon EXECUTE = false`, `authenticated EXECUTE = true` at audit time, unless noted.

### Trust

| RPC | Exact arguments | Returns | Verified authorization behavior |
|---|---|---|---|
| `create_trust_delegate_invite` | `p_student_id uuid, p_relationship_label text, p_morning_track_allowed boolean, p_afternoon_track_allowed boolean, p_expires_at timestamptz, p_client_request_id uuid` | `jsonb` | Requires signed-in user and tenant claim; proves caller is guardian of student in tenant; limits expiry to 10 minutes–7 days; limits open invitations; idempotent request key; stores token hash and audits creation. |
| `accept_trust_delegate_invite` | `p_token text, p_first_name text, p_last_name text, p_phone_number text, p_avatar_url text` | `jsonb` | Requires signed-in user and tenant; validates hashed token, pending status, expiry, tenant; prevents guardian accepting own delegate invite; creates authorization without granting chaperone approval. |
| `acknowledge_transport_alert` | `p_alert_id uuid, p_acknowledgement_type text, p_context jsonb` | `jsonb` | Requires user and tenant; alert must belong to tenant and recipient; validates acknowledgement type and consumer surface. |

### Node

| RPC | Exact arguments | Returns | Verified authorization behavior |
|---|---|---|---|
| `get_my_node_mode` | none | table | Authenticated-only; returns current user's Node entitlements. |
| `accept_node_confidentiality` | `p_trip_id uuid, p_policy_version text` | `boolean` | Requires current user's active/pending Node entitlement and verified identity; checks temporary Node legal prerequisites; records consent and immutable audit event. |
| `accept_temporary_node_legal` | `p_trip_id uuid, p_terms_version text, p_id_disclosure_version text` | `jsonb` | Requires user-owned profile in JWT tenant and valid profile state; records consent and audit. |
| `redeem_temporary_node_invite` | `p_token text` | `jsonb` | Requires authenticated standalone account; excludes existing Orbit parent/staff/Trust profiles; validates unused/unexpired token and pre-provisioned identity/profile/entitlement; binds identity to caller; leaves status pending legal/identity verification. |
| `complete_node_checkin` | `p_trip_id uuid, p_challenge_id uuid, p_nonce text, p_device_timestamp timestamptz` | `jsonb` | Authenticated-only challenge/nonce handshake. Client must preserve server challenge flow and never manufacture nonce or bypass server timestamp validation. |

### Venue Mesh / field trip

| RPC | Exact arguments | Returns | Notes |
|---|---|---|---|
| `venue_mesh_record_heartbeat` | `p_trip_id uuid, p_latitude float8, p_longitude float8, p_accuracy_meters numeric, p_battery_percent smallint, p_location_services_enabled boolean, p_ble_enabled boolean, p_device_fingerprint text, p_metadata jsonb` | `jsonb` | Checks trip tenant and derives actor role from trip hierarchy, co-Node assignment, or trip chaperone membership. Computes venue boundary state server-side. |
| `venue_mesh_report_lost_child` | `p_trip_id uuid, p_student_id uuid, p_latitude float8, p_longitude float8` | `uuid` | Requires caller to own student accountability or be assigned Satellite/Lead Satellite for that student; creates 15-minute search incident and audit. |
| `venue_mesh_begin_emergency_adoption` | `p_trip_id uuid, p_failed_actor_id uuid, p_receiving_actor_id uuid, p_student_ids uuid[]` | `uuid` | **BLOCKED:** see newly verified authorization details above. |
| `venue_mesh_confirm_emergency_adoption` | `p_adoption_id uuid, p_physical_confirmation boolean` | `jsonb` | Requires receiving actor for physical confirmation, then Lead/Satellite hierarchy role for authority confirmation; enforces physical confirmation for receiving Node. |
| `venue_mesh_record_transport_position` | `p_trip_id uuid, p_bus_id uuid, p_latitude float8, p_longitude float8, p_phase text, p_metadata jsonb` | `jsonb` | **BLOCKED:** tenant and geofence checks exist, but caller-to-vehicle operator authorization is not visible. |

### Point / Zone 1

| RPC | Exact arguments | Returns | Verified authorization behavior |
|---|---|---|---|
| `parent_zone1_im_here` | `p_student_id uuid, p_trip_id uuid, p_latitude float8, p_longitude float8, p_stop_id uuid, p_waypoint_id uuid, p_device_timestamp timestamptz` | `jsonb` | Requires signed-in guardian link; checks active trip manifest; validates stop/waypoint geofence; resolves bus and assigned Pilot; inserts Zone-1 scan event with short idempotency window. |

## Server-only functions

The following were confirmed not executable by anon or authenticated roles and should remain server/admin-only:
- `complete_temporary_node_identity_verification_server`
- `issue_temporary_node_invite_server`
- `prepare_temporary_node_onboarding_server`
- `orbit_materialize_guardian_links`
- `ensure_parent_guardian_profile`
- `ensure_adult_guardian_profile_server`
- `venue_mesh_watchdog_tick`
- `venue_mesh_build_missing_child_action_packet`
- `venue_mesh_purge_expired_appearance_snapshots`

## Client integration rules

1. Use exact function names, argument keys, and argument types. Do not infer aliases from screen names.
2. Never send tenant IDs, guardian IDs, recipient IDs, or actor IDs as authority claims unless the contract explicitly requires an actor ID and independently validates it.
3. Never let clients call server-only functions using elevated credentials.
4. Keep Node identity verification, Trust invitation acceptance, guardian relationship materialization, emergency escalation, and audit-ledger writes on the server.
5. Preserve fail-closed behavior where the Flutter package currently has a `GatedRpc` placeholder. A visible screen is not proof of a production-ready operation.
6. Require tenant-A/tenant-B negative tests, unauthorized-role tests, replay tests, and wrong-student tests before enabling a mobile action.

## Next backend remediation sequence

1. Confirm whether transport fence reporting is restricted to assigned driver/Pilot/gateway or also includes Command/dispatch.
2. Implement the emergency-adoption all-or-nothing ownership and receiving-actor eligibility checks on a reviewed migration branch, then add SQL regression tests for mixed-owned student arrays, empty/duplicate arrays, wrong-session receiver, unauthorized caller, and valid Node/Lead flows.
3. Add equivalent row-count integrity checks to emergency-adoption completion.
4. Obtain the actual Flutter package repository/branch before editing mobile contracts. The root GitHub repository's current `main` tree does not contain the Flutter package path.
5. Only after remediation, map existing Trust/Node/Strobe UI actions to production RPC contracts and run Android build + authenticated tenant-isolation tests.

## Deployment status

This document is an audit artifact only. It does not deploy or alter SQL. No notification provider, Traccar secret, GPS device binding, production tenant test account, or Mapbox client token was created during this audit.
