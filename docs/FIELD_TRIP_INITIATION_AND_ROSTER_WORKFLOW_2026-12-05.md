# Orbit field-trip initiation and roster workflow

**Status:** implementation contract and SQL draft; not deployed.  
**Target:** Orbit Systems Production schema reviewed 2026-12-05.  
**Related SQL:** `docs/sql-drafts/venue_mesh_authorization_and_fences_2026-12-04.draft.sql` and `docs/drafts/FIELD_TRIP_INIT_AND_FENCE_RPC_ADDENDUM_2026-12-05.sql`.

## Roles and handoffs

- **Central** owns trip creation, school/class assignments, invitations, parent-consent oversight, approved Node/Satellite group creation, manifest-to-group allocation, macro-fence verification, and the inner venue safety zone.
- **Command** owns bus assignment and bus-to-chaperone-group allocation after the bus-trip handshake; it authors the macro perimeter and records transport arrival/departure fence events.
- **Satellite / Lead Satellite** owns field-trip supervision, trip hierarchy and physical verification tasks.
- **Node** is a verified guardian/chaperone approved for this trip. A Node is not treated as a staff-profile Satellite.
- **Point** is where the parent/guardian receives the invitation, submits permission and applies to chaperone.
- Parent permission and chaperone approval are separate decisions. An invitation alone is not a manifest entry.

## Initiation sequence

### 1. Central creates the trip

Call `central_initialize_field_trip` with:
- venue indicator and trip date;
- school and destination;
- assigned Lead Satellite;
- an existing `field_trip_venues.id` belonging to the caller's tenant;
- trip type (`Field_Trip`, `Athletics`, or `Special_Event`).

The wrapper delegates to the existing `central_create_field_trip` contract, then ensures:
- the `transit_trips` operational session and Lead Satellite roster row;
- a `venue_mesh_sessions` row in its planned state.

A venue is required for this initialization path. It does not activate Venue Mesh or mark the bus as arrived.

### 2. Central creates class/student invitation roster

Call `central_assign_field_trip_roster` with a JSON array of class objects. Each class identifies a teacher, class label, student UUIDs, and optional chaperone capacity.

The wrapper delegates every class to the existing `central_assign_field_trip_class` function, which:
- validates teacher, school, district and student membership;
- creates/updates `field_trip_teacher_assignments`;
- places the assigned teacher in `transit_satellite_roster` (including Lead Satellite hierarchy);
- creates `field_trip_student_invitations` rows;
- emits the existing invitation notifications.

A student may appear in only one class in a single batch. If any class fails validation, the entire RPC transaction rolls back.

### 3. Point permission creates the actual student manifest

Point receives the invitation. The parent/guardian submits the digital permission using the existing `point_submit_field_trip_permission` RPC.

That function:
- verifies the caller is a guardian of that student;
- requires a current invitation;
- records the signed permission evidence;
- inserts/updates `trip_manifest` with `EXPECTED` status.

**Important distinction:** `field_trip_student_invitations` is the invitation queue. `trip_manifest` is the permissioned operational student manifest. Do not create manifest rows merely because a student was invited.

### 4. Point chaperone application and Central review

A parent/guardian applies through `point_apply_field_trip_chaperone`. Satellite/Central review is handled through the existing review workflow. Only an application with `application_status='APPROVED'` and a verified Node profile is eligible for group assignment.

The draft `central_create_trip_chaperone_group`:
- requires the approved trip application;
- requires the Node's verified status;
- requires the assigned Satellite to exist on this trip's `transit_satellite_roster`;
- creates or updates one group for that Node on that trip.

It does not accept bus IDs. Fleet assignment remains with Command.

### 5. Central assigns permissioned manifest students to Node groups

Call `central_assign_trip_manifest_group` with the trip, group and exact student UUID array.

The RPC requires every student to:
- already have a `trip_manifest` row;
- have a matching `field_trip_permissions.permission_status='RECEIVED'` row;
- belong to the same trip and tenant.

It writes `assigned_group_id`, `group_assigned_by`, and `group_assigned_at`. Missing, duplicate, unpermissioned, or cross-trip student IDs reject the whole operation.

### 6. Command assigns buses

Command uses the existing `command_assign_bus_to_field_trip` flow to create/refresh the bus-trip handshake. After the required handshake exists, call `command_assign_trip_group_buses` to attach outbound and optional return buses to the specific chaperone group.

This preserves the split:
- Central forms the student/chaperone supervision groups.
- Command assigns fleet vehicles and links buses to those groups.

### 7. Fence governance and readiness

1. Command creates/revises the macro fence with `venue_mesh_command_set_macro_fence`.
2. Central reads the geometry, author, revision and status through `venue_mesh_get_fence_governance`.
3. Central verifies/rejects the exact current macro revision with `venue_mesh_central_verify_macro_fence`.
4. Central creates/revises the distinct inner participant safety zone with `venue_mesh_central_set_safety_fence`.
5. The parking polygon remains the separate bus arrival/departure fence. Command and Central can record transport position transitions through the role-checked transport RPC.
6. Venue Mesh remains planned until operational activation; fence creation is not arrival, activation, or a completed student headcount.

## Readiness gates before trip launch

A trip should not be considered launch-ready until Central can see:
- trip date, destination, school, venue, Lead Satellite and trip code;
- each class/teacher assignment and invitation totals;
- permission-received manifest count (separate from invitation count);
- chaperone applications and approval/denial state;
- each approved Node/Satellite group and its assigned students;
- outbound/return bus links and handshake state;
- macro fence author/revision and Central verification;
- inner safety-zone author/revision and containment/review state;
- parking arrival/departure fence configured independently.

The current database does not make a trip "fully ready" just because a trip row exists. In particular, unreturned parent permissions, unapproved chaperones, missing group allocation, unassigned buses, or unverified macro geometry must remain visible as outstanding readiness items.

## RPC contract summary

| Stage | RPC | Authority |
|---|---|---|
| Initialize trip + transit/Venue Mesh sessions | `central_initialize_field_trip` | Central |
| Batch class/student invitations | `central_assign_field_trip_roster` | Central |
| Submit guardian permission | `point_submit_field_trip_permission` | Parent/guardian |
| Apply to chaperone | `point_apply_field_trip_chaperone` | Parent/guardian |
| Review application | `satellite_review_chaperone_application` | Authorized Satellite/Central per existing contract |
| Create Node/Satellite group | `central_create_trip_chaperone_group` | Central |
| Allocate permissioned students to group | `central_assign_trip_manifest_group` | Central |
| Assign bus to trip | `command_assign_bus_to_field_trip` | Command |
| Link buses to group | `command_assign_trip_group_buses` | Command |
| Create macro fence | `venue_mesh_command_set_macro_fence` | Command |
| Read fence governance | `venue_mesh_get_fence_governance` | Command/Central |
| Verify macro fence | `venue_mesh_central_verify_macro_fence` | Central |
| Create inner safety fence | `venue_mesh_central_set_safety_fence` | Central |

## Inner safety-zone runtime integration boundary

The Central safety-fence RPC stores a separate, revisioned participant-zone polygon and
the governance read RPC exposes it. The production function catalog review found no
existing runtime function consuming a separate participant safety-zone column (the
current heartbeat/arrival readers consume only the macro perimeter). Therefore this
stage establishes authorship, verification, containment/review state, and read access;
it does **not** yet claim student-level entry/exit alerts are driven by the inner
polygon. Before a live field trip, the student-presence/zone evaluator and the Point /
Node / Satellite map surfaces must consume the Central-approved safety-zone revision.
Until that integration is implemented and tested, the inner fence is configured but
not an active student-monitoring boundary.

## Non-deployment status

These new RPCs are in draft SQL only. The app/submodule call sites have not yet been migrated to these signatures, the database draft has not been replayed on a disposable clone, and no synthetic runtime matrix has been executed. Do not merge/deploy or revoke existing direct table writers until those gates pass.
