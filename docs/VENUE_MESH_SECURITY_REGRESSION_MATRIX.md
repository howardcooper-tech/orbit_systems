# Venue Mesh security regression matrix

This matrix is required before the draft SQL can be promoted from review status.
Run only against a disposable Supabase branch with synthetic fixtures. Never use
production student, parent, staff, or trip records as test fixtures.

## Automated catalog contract
Run `supabase/tests/venue_mesh_authorization_contract.sql` after applying the
candidate migration. It verifies fence-column separation, required RPCs, execute
ACLs, direct-write closure, RLS, and append-only triggers.

## Runtime role matrix

| Actor / condition | Transport ARRIVAL/DEPARTURE | Create macro | Verify macro | Create safety zone |
|---|---:|---:|---:|---:|
| Active Command, same tenant + district | Allow | Allow | Deny | Deny |
| Active Central, same tenant + district | Allow | Deny | Allow | Allow |
| Superintendent | Deny | Deny | Deny | Deny |
| Principal / Control / Pilot / Node / Satellite | Deny | Deny | Deny | Deny |
| Inactive Command or Central | Deny | Deny | Deny | Deny |
| Archived Command or Central | Deny | Deny | Deny | Deny |
| Active Command/Central, wrong tenant | Deny | Deny | Deny | Deny |
| Active Command/Central, wrong district | Deny | Deny | Deny | Deny |
| Anonymous | Deny | Deny | Deny | Deny |

## Emergency adoption scenarios

1. One student, all rows ACTIVE and owned by failed actor: initiate succeeds.
2. Multiple students, all rows ACTIVE and owned by failed actor: initiate succeeds.
3. Mixed owner IDs: reject; no adoption row and no accountability mutation.
4. One requested student missing: reject; no partial mutation.
5. Duplicate student IDs: reject.
6. Empty array, null array, or null element: reject.
7. Student row already PENDING_TRANSFER / CLOSED / RECOVERED: reject.
8. Receiver not assigned as a Node, active Co-Node, or trip Satellite: reject.
9. Node physical confirmation followed by Lead/Satellite confirmation: succeeds.
10. Node confirmation without physical confirmation: reject.
11. Lead/Satellite receiver follows the exact authority-confirmation contract.
12. Repeat completion or stale adoption status: reject without changing ownership.
13. Concurrent adoption attempts for overlapping students: only one transaction may
    complete; verify row locks and exact row counts prevent double transfer.

For every rejected case, assert that both `venue_mesh_adoptions` and
`venue_mesh_accountability` remain unchanged.

## Fence geometry scenarios

1. Valid Polygon GeoJSON: accepted and revision increments exactly once.
2. Point, LineString, MultiPolygon, malformed JSON, empty Polygon: reject.
3. Self-intersecting polygon: reject.
4. Out-of-range longitude/latitude: reject.
5. Central safety zone fully within a verified macro fence: accepted.
6. Safety zone outside macro fence: saved only in review state or rejected; never
   silently activated.
7. Central attempt to edit Command macro geometry: reject.
8. Command attempt to edit Central safety geometry: reject.
9. Updating macro fence resets Central verification for the new revision.
10. Parking polygon remains byte-for-byte/geometrically unchanged through macro
    and safety-zone create/revise/verify operations.
11. Revisions and verification events reject UPDATE and DELETE.
12. Tenant A cannot read Tenant B revisions or verification events.


## Field-trip initiation and roster workflow scenarios

Run against an isolated Supabase branch with synthetic tenant, school, venue,
teacher, guardian, student, bus, and Satellite records.

1. Active Central initializes a field trip with a same-tenant venue. Expect one
   trip, one transit session, one planned Venue Mesh session, and the Lead
   Satellite in the transit roster.
2. Central initializes with a missing or cross-tenant venue. Reject without
   creating a trip.
3. Inactive, archived, wrong-district, or non-Central caller initializes a trip.
   Reject.
4. Central submits a multi-class roster batch. Expect one teacher assignment per
   class, one invitation per student, and the assigned teachers in the
   transit-Satellite roster.
5. A student appears twice in one class or across two classes. Reject the whole
   batch; no partial assignments or invitations.
6. A teacher/student belongs to another school or tenant. Reject the batch.
7. An invitation is created but no guardian permission is submitted. Confirm no
   `trip_manifest` row is created merely by invitation.
8. The linked guardian submits permission through Point. Confirm permission
   evidence is recorded and the manifest row is created as EXPECTED.
9. A chaperone application is SUBMITTED or DENIED. Reject Node group creation.
10. A verified Node with an APPROVED application and assigned Satellite can be
    grouped. An unverified Node, wrong-trip application, inactive Satellite, or
    cross-tenant actor is rejected.
11. Central assigns manifest students to a group. Require a RECEIVED permission
    row and existing manifest row for every student; missing/unpermissioned/
    duplicate IDs reject the whole set.
12. Command cannot link a bus to a group until the existing bus-trip handshake
    exists. Central cannot call the Command bus-link RPC.
13. A trip with incomplete permission, chaperone, group, bus, or fence stages
    remains visibly incomplete; trip creation alone must not report operational
    readiness.
14. Repeated group-creation calls for the same trip/Node return/update the same
    group and do not create duplicate Node groups.

## Fence RPC scenarios

- Command creates macro revision 1; revision and authenticated author are stored.
- Central can read macro geometry and revision metadata but cannot edit it.
- Central verifies/rejects the current macro revision; a subsequent Command
  revision resets verification to UNVERIFIED.
- Central creates the independent venue safety geometry. If it extends outside
  macro perimeter or macro is absent, it remains a review state and is not
  represented as active.
- Command cannot create/revise Central safety geometry; Central cannot create or
  revise the Command macro geometry.
- Parking geometry is unchanged by all three fence RPCs.
- Null, malformed, non-Polygon, invalid, self-intersecting, out-of-range or
  excessive-area GeoJSON is rejected.


15. A newly authored macro fence remains DRAFT/UNVERIFIED. Heartbeat reports
    boundary UNKNOWN rather than OUTSIDE/INTERIOR and does not create an
    unauthorized-exit incident based on an unverified polygon.
16. Central verifies the current macro revision. Subsequent heartbeat boundary
    evaluation uses that verified geometry.
17. Command revises the macro fence after verification. Verification resets;
    heartbeat returns UNKNOWN until Central verifies the new revision.
18. Lead Satellite arrival marking is rejected until the trip has a current
    Central-verified macro polygon, and is rejected when the reported point is
    outside that polygon.

## Deployment gates

- Inventory every client write path to `field_trip_venues` before revoking
  authenticated table UPDATE/INSERT/DELETE. The app implementation is in a Git
  submodule and was not present in this repository tree during this audit.
- Replace direct geometry writes with the role-checked RPCs before enforcing
  column-level/table-level privilege removal.
- Confirm the actual Node/Co-Node/Satellite actor-ID semantics with synthetic
  fixtures.
- Verify RPC argument and return contracts against all mobile/web call sites.
- Run the full matrix twice, including a second tenant, and retain test output.
- Do not merge or deploy until all tests pass and the PR review is approved.
