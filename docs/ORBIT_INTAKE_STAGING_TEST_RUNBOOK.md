# Orbit Intake — Staging Test Runbook

Status: preparation guide for the existing Staging-only intake foundation. No production changes are authorized by this runbook.

## Important identity and credential boundary

Roster files normally do **not** contain application passwords. Orbit must never import, request, store, or log passwords from SIS/HR CSV/XLSX files. Passwords are created or established by the person during Orbit account signup (or through the approved identity-provider flow), after the account's verification and authorization checks pass.

Roster ingestion creates/reconciles organizational records only. It does not create Supabase Auth users, issue credentials, invite users, or create guardian/family bindings. A later signup flow performs identity proofing and account association using the approved Orbit workflow.

Do not put SSNs, full dates of birth, passwords, security answers, government-ID images, or authentication codes in roster CSV/XLSX files. SSN is especially sensitive and should not be used as a routine roster-matching key. Email and phone are contact/routing attributes, not durable identity keys; they can change or be shared. DOB is sensitive and should only be collected in a separately approved verification workflow when strictly necessary, never as a general intake column. Prefer stable SIS/HR source IDs plus tenant/school/contractor scope. If stronger identity proofing is needed, use a dedicated verification provider/workflow that returns a limited verification result or reference—not raw identity evidence to the roster importer.

## What is prepared now

- Central, Control, and delegated Command API routes are documented in the function README.
- CSV/XLSX upload is supported by the staging Edge Function.
- Student roster validation and atomic student commit are implemented.
- Guardian and employee data can be staged and reviewed, but canonical promotion remains gated on existing invite/Auth identity contracts.
- Database source connection uses a separate read-only PostgreSQL connector and requires the exact hostname allowlist secret.
- The GitHub CI workflow runs parser tests; check the PR's Actions tab for the first result.

## Verified Staging preflight — 2026-12-17

The current Staging database has two district/tenant records:
- `11111111-1111-1111-1111-111111111111`: **Duval County Public Schools (DEV)**, with school code `DEV-001` and active contractor code `DEVBUS`.
- `81d25f6a-c459-5b6b-bc83-8e29e5847d50`: **Orbit Central Unified School District**, with school code `SCH-101` and active contractor code `SIM-TRANS`.

The supplied review package uses tenant labels `DUVAL-SIM` / `STJOHNS-SIM`, school codes `SCH-CEN-01` / `SCH-STJ-01`, and contractor codes `CON-ALPHA-01` / `CON-BETA-02`. These do not match the current Staging reference records. Do not rewrite the files to force a match or insert guessed reference rows. Confirm the intended mapping of the two sample tenant labels to the two existing Staging tenant IDs—or provision a clearly named St. Johns synthetic tenant with its full trusted authorization setup—before upload.

Current active staff profile inventory: one Central, one Control, two Command, two Pilot, and one Principal. All seven profile IDs have matching Auth users. All seven profiles currently belong to the Orbit Central Unified tenant; there is no active Central/Control/Command profile under the Duval DEV tenant. Control has a contractor scope; Principal has a school scope. This is enough to identify existing synthetic identities, but it is not yet a two-tenant Central/Control E2E test matrix.

No intake batches, staged rows, audit events, or quarantine objects were present during the read-only preflight. No test records were uploaded or committed. Passwords and live JWTs were not accessed.

**E2E status: BLOCKED pending explicit tenant/reference mapping and an authorized login session for the synthetic staff accounts.** The Edge Function invocation tool is not available in the connected Supabase actions, so a valid user session must be used through the app/API test client. Do not substitute the service-role key or SQL editor for a real user JWT; that would not test the intended authorization boundary.

## Host allowlist: only needed for database-source sync

A CSV/XLSX upload does **not** require a database host allowlist. Do not add a wildcard, IP range, or guessed hostname.

When a PostgreSQL source is ready:
1. Identify the exact DNS hostname used by the source database endpoint (hostname only; no scheme, port, username, password, or connection string).
2. Confirm that the source owner approves a dedicated read-only database account and TLS.
3. In Supabase Dashboard, open **Orbit Systems Staging** → **Edge Functions** → **Secrets**.
4. Add `ORBIT_INTAKE_DB_HOST_ALLOWLIST` with a comma-separated list of exact approved hostnames only.
5. Add the database connection through the authorized Central/Control UI/API. The connection secret is stored in Supabase Vault; never paste it into chat, GitHub, CSV, or client settings.
6. Verify source registration and a bounded read-only test using synthetic/non-sensitive rows before scheduling sync.

Do not configure this secret until a real PostgreSQL source hostname is known. The app fails closed for database sync while the allowlist is absent.

## Synthetic test accounts

Create separate, synthetic Staging Auth users through the normal approved signup/admin process:
- Central district administrator (Tenant A)
- Central school principal assigned to one synthetic school (Tenant A)
- Control contractor administrator (Tenant B)
- Command operator delegated under Central (Tenant A, school scope)
- Command operator delegated under Control (Tenant B, contractor scope)

Use mailboxes controlled by the test operator or a safe email sandbox. Use unique synthetic names and synthetic source IDs. Do not use real student, guardian, employee, SSN, DOB, or phone data. Do not assign a role by editing user-editable metadata. Grant roles only through the existing trusted staff/membership authorization process. The exact role/profile prerequisites must be met in the existing schema; do not fabricate staff IDs or tenant claims.

Negative tests:
- Central A cannot list, inspect, upload to, validate, or commit Control B batches.
- Control B cannot access Central A batches.
- Central principal cannot commit students outside assigned school scope.
- Command under Central cannot access another school or Control contractor data.
- Command under Control requires the existing contractor roster-sync permission and cannot access Central.
- Unauthenticated requests fail.
- No intake operation creates Auth users, passwords, invitations, or family bindings.

## CSV test sequence

1. Start with the header-only template in `docs/intake-templates/`.
2. Add only fabricated rows with stable fake source IDs and a synthetic school code that exists in the Staging test tenant.
3. In Central, create a STUDENTS batch, upload CSV, parse, map headers, validate, inspect row-level issues and preview counts.
4. Confirm invalid school/tenant scope and duplicate source IDs are rejected or surfaced as issues.
5. Correct the CSV and re-upload/remap; verify the validation report is clear.
6. Commit only the validated synthetic Central batch.
7. Read back only the synthetic test records and confirm the batch commit is idempotent (a repeat commit must not duplicate records).
8. Repeat scope/negative authorization checks using Control and both Command parent contexts. Control is limited to EMPLOYEES and DISPATCH_PERSONNEL; it must not import student records.
9. For GUARDIANS and EMPLOYEES, test parse/validate/review/approve-to-queue only. Do not claim canonical account linking or family binding is complete.

## CSV field templates

Use the header-only CSV files in `docs/intake-templates/`. Templates intentionally omit passwords, SSNs, DOB, authentication codes, and government-ID fields.

## Evidence to capture

Record batch ID, tenant/module scope, synthetic source IDs, row counts, validation issue codes, commit result, and sanitized request correlation IDs. Do not capture raw student/guardian records, access tokens, connection strings, passwords, or identity documents in GitHub issues or logs.

## Exit criteria

- CI parser tests pass.
- Central and Control synthetic sessions pass authorized positive tests.
- Cross-tenant, wrong-school, unauthenticated, and wrong-parent Command tests fail closed.
- Student commit is idempotent and writes only expected synthetic rows.
- No Auth user, password, invite, or family binding is created by ingestion.
- No real data or production environment is used.
- Database sync remains disabled until an approved source hostname, Vault-backed secret, read-only permissions, and successful staging test exist.
