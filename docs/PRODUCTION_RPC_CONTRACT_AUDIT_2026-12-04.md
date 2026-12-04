# Production RPC Contract and Authorization Audit

**Environment:** Orbit Systems Production `aprspmeofvyaftsbnrry`  
**Audit date:** 2026-12-04  
**Method:** Read-only PostgreSQL catalog inspection and review of deployed function definitions. No production rows, grants, policies, or function bodies were changed by this audit.

## Executive result

The production database already contains substantial Node, Trust, Point Zone-1, and Venue Mesh RPC implementations. The correct next step is to map clients to these exact contracts, not create parallel RPCs.

Two Venue Mesh functions require authorization review before broad mobile use:
1. `venue_mesh_record_transport_position` is executable by `authenticated` and checks that the trip and bus belong to the same tenant, but its body does not visibly verify that `auth.uid()` is an authorized driver, pilot, dispatcher, or trip operator before writing fence events.
2. `venue_mesh_begin_emergency_adoption` checks that at least one requested student is owned by the failed actor, then updates accountability rows for every supplied student ID in the session. The authorization model for Lead/Satellite actors may intentionally permit broad reassignment, but the set-membership check should be made all-or-nothing and the receiving actor's session eligibility should be validated before relying on this RPC from a client.

Neither function was modified or revoked. Both need owner-approved authorization semantics and negative tests before production mobile enablement.

## Verified client-callable contracts

All entries below were present in `public` and had `anon EXECUTE = false`, `authenticated EXECUTE = true` at audit time, unless noted.

### Trust

| RPC | Exact arguments | Returns | Verified authorization behavior |
|---|---|---|---|
| `create_trust_delegate_invite` | `p_student_id uuid, p_relationship_label text, p_morning_track_allowed boolean, p_afternoon_track_allowed boolean, p_expires_at timestamptz, p_client_request_id uuid` | `jsonb` | Requires signed-in user and tenant claim; proves the caller is a guardian of the student in that tenant; limits expiry to 10 minutes–7 days; limits open invitations; idempotent request key; stores token hash and audits creation. |
| `accept_trust_delegate_invite` | `p_token text, p_first_name text, p_last_name text, p_phone_number text, p_avatar_url text` | `jsonb` | Requires signed-in user and tenant; validates hashed token, pending status, expiry, and tenant; prevents guardian accepting their own delegate invite; creates authorization without granting chaperone approval. |
| `acknowledge_transport_alert` | `p_alert_id uuid, p_acknowledgement_type text, p_context jsonb` | `jsonb` | Requires signed-in user and tenant; alert must belong to tenant and recipient; validates acknowledgement type and consumer surface for mismatch reports. |

### Node

| RPC | Exact arguments | Returns | Verified authorization behavior |
|---|---|---|---|
| `get_my_node_mode` | none | table | Authenticated-only; returns current user's Node entitlements. |
| `accept_node_confidentiality` | `p_trip_id uuid, p_policy_version text` | `boolean` | Requires current user's active/pending Node entitlement and verified identity; checks temporary Node legal prerequisites; records consent and immutable audit event. |
| `accept_temporary_node_legal` | `p_trip_id uuid, p_terms_version text, p_id_disclosure_version text` | `jsonb` | Requires user-owned profile in JWT tenant and valid profile state; records both consent events and audit. |
| `redeem_temporary_node_invite` | `p_token text` | `jsonb` | Requires authenticated standalone account; excludes existing Orbit parent/staff/Trust profiles; validates unused/unexpired token and pre-provisioned identity/profile/entitlement; binds identity to caller; leaves status pending legal/identity verification. |
| `complete_node_checkin` | `p_trip_id uuid, p_challenge_id uuid, p_nonce text, p_device_timestamp timestamptz` | `jsonb` | Authenticated-only; challenge/nonce handshake. Client must preserve server challenge flow and never manufacture nonce or bypass server timestamp validation. |

### Venue Mesh / field trip

| RPC | Exact arguments | Returns | Notes |
|---|---|---|---|
| `venue_mesh_record_heartbeat` | `p_trip_id uuid, p_latitude float8, p_longitude float8, p_accuracy_meters numeric, p_battery_percent smallint, p_location_services_enabled boolean, p_ble_enabled boolean, p_device_fingerprint text, p_metadata jsonb` | `jsonb` | Checks trip tenant and derives actor role from trip hierarchy, co-Node assignment, or trip chaperone membership. Computes venue boundary state server-side. |
| `venue_mesh_report_lost_child` | `p_trip_id uuid, p_student_id uuid, p_latitude float8, p_longitude float8` | `uuid` | Requires caller to own student accountability or be assigned Satellite/Lead Satellite for that student; creates 15-minute search incident and audit. |
| `venue_mesh_begin_emergency_adoption` | `p_trip_id uuid, p_failed_actor_id uuid, p_receiving_actor_id uuid, p_student_ids uuid[]` | `uuid` | Checks tenant, some accountability ownership, and hierarchy/receiving-actor conditions. See authorization review blocker above. |
| `venue_mesh_confirm_emergency_adoption` | `p_adoption_id uuid, p_physical_confirmation boolean` | `jsonb` | Requires receiving actor for physical confirmation, then a Lead/Satellite hierarchy role for authority confirmation; enforces physical confirmation for receiving Node. |
| `venue_mesh_record_transport_position` | `p_trip_id uuid, p_bus_id uuid, p_latitude float8, p_longitude float8, p_phase text, p_metadata jsonb` | `jsonb` | **BLOCKED FOR CLIENT ENABLEMENT:** checks tenant match and phase/geofence but does not visibly authorize caller as the vehicle operator for this trip. |

### Point / Zone 1

| RPC | Exact arguments | Returns | Verified authorization behavior |
|---|---|---|---|
| `parent_zone1_im_here` | `p_student_id uuid, p_trip_id uuid, p_latitude float8, p_longitude float8, p_stop_id uuid, p_waypoint_id uuid, p_device_timestamp timestamptz` | `jsonb` | Requires signed-in guardian link; checks active trip manifest; validates stop/waypoint geofence; resolves bus and assigned Pilot; inserts a Zone-1 scan event with short idempotency window. |

## Server-only functions: do not expose through mobile RPC clients

The following functions were confirmed not executable by anon or authenticated roles and should remain server/admin-only:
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

1. Use the exact function names, argument keys, and argument types above. Do not infer aliases from screen names.
2. Never send tenant IDs, guardian IDs, recipient IDs, or actor IDs as authority claims unless the contract explicitly requires an actor ID and independently validates it.
3. Never let clients call server-only functions using elevated credentials.
4. Keep Node identity verification, Trust invitation acceptance, guardian relationship materialization, emergency escalation, and audit-ledger writes on the server.
5. Preserve fail-closed behavior where the Flutter package currently has a `GatedRpc` placeholder. A visible screen is not proof of a production-ready operation.
6. Require tenant-A/tenant-B negative tests, unauthorized-role tests, replay tests, and wrong-student tests before enabling a mobile action.

## Next backend remediation sequence

1. Define the authorized roles for `venue_mesh_record_transport_position` (e.g. assigned driver/Pilot device and authorized Command role), then add server-side proof tied to the trip/bus assignment and audit that actor. Do not rely only on tenant equality.
2. Make emergency-adoption student ownership validation all-or-nothing and verify the receiving actor is a currently eligible member of the same active Venue Mesh session. Preserve the separate physical and authority confirmations.
3. Obtain the actual Flutter package repository/branch before editing mobile contracts. The root GitHub repository's current `main` tree does not contain the Flutter package path; a historical branch name supplied in prior project notes is no longer present in the accessible branch list.
4. Only after these changes, map the existing Trust/Node/Strobe UI actions to the production RPC contracts and run Android build + authenticated tenant-isolation tests.

## Deployment status

This document is an audit artifact only. It does not deploy or alter SQL. No notification provider, Traccar secret, GPS device binding, production tenant test account, or Mapbox client token was created during this audit.
