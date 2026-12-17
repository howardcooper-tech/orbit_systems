# Orbit Data Intake Edge Function

## Routes

All requests require a valid Supabase user JWT. The function independently verifies the user, tenant claim, active staff profile, module role, and (for Control or Command-under-Control) the existing `ROSTER_SYNC_FORCE` contractor permission.

- `GET /batches?portal=CENTRAL|CONTROL|COMMAND&parentPortal=CENTRAL|CONTROL`
- `POST /batches` — `portalSource`, optional `parentPortal`, `datasetType`, `mode`, optional `sourceId`, optional `idempotencyKey`
- `POST /batches/{id}/upload?portal=...` — multipart `file`; CSV/XLSX only
- `POST /batches/{id}/parse?portal=...` — for multi-sheet XLSX, pass JSON `{ "sheetName": "Employee_Intake" }`; if omitted, the API returns available worksheet names and requires an explicit selection.
- `PUT /batches/{id}/mapping?portal=...` — field-to-header map
- `POST /batches/{id}/validate?portal=...`
- `POST /batches/{id}/commit?portal=...` — atomically commits a validated Central/Command student roster into canonical SIS enrollment and student records.
- `POST /batches/{id}/approve?portal=...` — queues reviewed guardian/employee batches in the existing roster sync request table
- `GET /batches/{id}?portal=...`
- `GET /sources?portal=...`
- `POST /sources` — create and test an allowlisted read-only PostgreSQL source
- `PUT /sources/{id}/schedule?portal=...` — records a schedule preference; does not enable cron while a worker is not configured
- `POST /batches/{id}/sync?portal=...` — initial full or watermark-based delta read from the PostgreSQL source into private staging

For Command, pass `parentPortal=CENTRAL` or `parentPortal=CONTROL` on every request. A Control-parented Command request must have an assigned contractor and the existing contractor roster-sync permission.

## Required Edge Function secrets / environment

- Supabase injects `SUPABASE_URL`, `SUPABASE_ANON_KEY`, and `SUPABASE_SERVICE_ROLE_KEY`.
- `ORBIT_INTAKE_ALLOWED_ORIGINS`: optional comma-separated exact web origins permitted by CORS. If omitted, the function uses wildcard CORS; bearer JWT verification and server-side module authorization remain mandatory.
- `ORBIT_INTAKE_DB_HOST_ALLOWLIST`: required comma-separated exact PostgreSQL hostnames permitted for outbound source connections. Until configured, database source registration and sync fail closed.

The PostgreSQL connector requires TLS and a source database role with no superuser, create-role, create-database, replication, bypass-RLS, database-create, schema-create, table INSERT, UPDATE, DELETE, or TRUNCATE privileges. Principal, Command, and Control sources must also provide a source scope column and exact school/contractor value; the connector adds that filter to every read. The connector runs reads inside read-only transactions. Connection strings are stored through Supabase Vault; they are never returned or logged.

## Dataset mapping

- Students: `source_student_id`, `full_name`, `school_code`, and required `enrollment_status`; optional `grade`, `homeroom`.
- Employees / dispatch personnel: `employee_id`, `full_name`, `role`, and required `employment_status`; optional names/email/phone/title/department/school/contractor.
- Guardians: `source_person_id`, `email`, `relationship`, `source_student_id`, optional name/phone/authorization/effective dates.


## Worksheet, mapping, and restricted-data handling

XLSX workbooks with multiple non-empty worksheets require an explicit worksheet name; the parser never silently chooses a dashboard or summary tab. Header-based mapping suggestions are returned as suggestions only and must be reviewed and saved by an authorized operator. Populated SSN/DOB/government-ID, password/token, medical/allergy, custody, restricted-adult, pickup-restriction, CDL/license/endorsement, background-check, current-age, and other restricted qualification columns are excluded from staged payloads. The affected rows receive a blocking restricted-data validation issue; the original quarantined upload is purged after successful parsing. If purge fails, the batch is not advanced for approval. A populated `tenant_code` column is dropped and causes a blocking tenant-partition issue. A boolean `restricted_data_present=true` sidecar marker can carry a hold without copying the restricted values; `false` does not hold a row; mixed-tenant exports must be split into one tenant per batch before upload. HR aliases include `orbit_portal_role`, `role_title`, `work_email`, `phone_number`, `contractor_id`, and `school_code`; first and last name are combined into the required display name. Contractor codes are checked against the tenant's active carrier records, and school codes against the tenant's schools.

Student enrollment status must be ACTIVE for the existing atomic commit. PENDING_VERIFY, WITHDRAWN, and unknown statuses are held for separate reconciliation. Employee rows require explicit employment status; non-ACTIVE rows are held. Source role labels are descriptive only and never grant Orbit app roles or permissions.

## Deliberate safety boundary

This service imports source rows into a private-to-client staging surface. Validated student batches can be atomically committed into canonical `student_sis_enrollment` and `students` rows through a narrowly granted service-role function. Guardian and employee batches are approved into the existing roster-sync queue pending their identity/linking contract. The service does **not** create Supabase Auth users, invite users, or create guardian/student account bindings; it does not create staff_profiles without an authenticated employee identity. Those final writes require a separately reviewed canonical reconciliation contract. Grade and homeroom are preserved in normalized staging but have no confirmed canonical destination in the inspected staging schema.

The first implementation supports CSV/XLSX file intake and PostgreSQL read-only source connections. Arbitrary SQL dumps and raw SQLite/Access/database binaries are not executed or restored. Additional source engines can implement the same adapter contract later.

## Resource bounds

10 MiB upload, 5,000 rows, 64 columns, 2,048 characters per cell, 256 XLSX archive entries, 20 MiB expanded archive size, 100:1 compression ratio. XLSX formulas, external links, macros, and unsafe archive paths are rejected. No student data is written to function logs.
