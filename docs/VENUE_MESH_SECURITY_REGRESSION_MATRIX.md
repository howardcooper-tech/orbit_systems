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
