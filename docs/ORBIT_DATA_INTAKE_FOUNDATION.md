# Orbit Data Intake Foundation

Status: backend foundation implemented in GitHub PR #9 and deployed to Orbit Systems Staging. This document describes the shared backend contract for Central, Control, delegated Command, and the future Bay capability path. Staging deployment is not production approval; parser CI, authenticated end-to-end scope tests, scheduled-worker enablement, and guardian/employee canonical promotion remain gated.

## Product boundary

One ingestion service; multiple authorized module entry points. Central and Control are first-class intake clients. Command is a child capability of the owning Central district or Control contractor tenant and never receives an independent tenant boundary. Bay is a future client of the same service, enabled by capability grants rather than a separate importer.

The intake service imports and reconciles organizational source records. It does not create Supabase Auth users, issue invitations, create family bindings, or grant application roles. Those remain separate, explicitly authorized onboarding workflows.

## Intake modes

1. **Manual file intake** — CSV and XLSX uploads. Files are uploaded to a private quarantine location and parsed server-side with bounded archive and cell limits. Browser parsing may be used for preview only and is never trusted for validation or commit. Raw SQLite/Access database files and arbitrary SQL dumps are not accepted as uploads.
2. **Database migration / initial load** — a one-time, read-only extraction from an approved PostgreSQL source connection, with a Vault-backed source profile and a migration checkpoint. Source host allowlisting, schema/table/key selection, optional scope filter, and column mapping are explicit. Other database engines can be added behind the same adapter interface. A migration is a snapshot import, not an Auth migration.
3. **Recurring sync** — scheduled incremental pulls using a read-only source account, stable source keys, a source watermark/change token where available, and an idempotent upsert. If a source cannot provide a reliable delta token, use bounded snapshot comparison. Never infer deletions from an incomplete snapshot.

Supported file extensions at the interface: `.csv`, `.xlsx`, and a documented database-export package. A raw database file is not universally portable; database-specific backups must be restored/extracted by a trusted operator or source-specific connector. Never accept arbitrary executable SQL, shell scripts, macros, or database binaries for server-side execution.

## Lifecycle

`created -> quarantined -> parsed -> mapped -> validated -> awaiting_review -> committed`

Terminal / exception states: `rejected`, `cancelled`, `failed`, `partially_committed` (only if a future source explicitly supports resumable chunk commits; default is atomic per batch).

- Uploads are size-, row-, column-, cell-, archive-expansion-, and execution-time bounded.
- XLSX formulas are not evaluated. Macros and external links are ignored/rejected.
- SQL dumps are never executed. Supported export formats must be parsed as data, not run as code.
- Mapping is versioned and reusable per source + tenant + dataset.
- Validation reports row number, field, severity, and safe error code; avoid copying student PII into application logs.
- Duplicate detection uses tenant + source system + source record key. No fuzzy merge by name/date of birth.
- Preview shows create/update/unchanged/conflict counts and a sample of field-level changes.
- Student roster commit requires explicit confirmation and is atomic/idempotent: it reconciles school code, tenant, SIS enrollment, and student records, then writes an audit event. Guardian and employee batches remain in the approved roster-sync queue until their identity/account-linking contracts are connected.
- Rollback is a compensating batch operation, not deletion of audit history. Preserve the prior values needed for a reviewed restore.
- Missing rows in a snapshot are **not** deactivated or deleted unless a complete snapshot is explicitly attested and a separate deactivation policy is approved.

## Canonical dataset families

The first implementation supports these logical datasets with configurable field maps. Canonical student promotion is implemented; guardian and employee promotion remains gated on their existing identity and Auth-linking workflows:

- Students: source student ID, local/student number, grade, homeroom, school, enrollment status.
- Parents / guardians / authorized adults: source person ID, contact fields, relationship, authorization status, effective dates.
- Employees: HR source ID, staff identifier, role/title, department, school/contractor assignment, employment status.
- Dispatchers and contractor personnel: employee/person source ID plus organization assignment and dispatch capability metadata.

Do not treat a phone number or email as a durable identity key. Preserve source IDs and source-system namespace. Store relationship and authorization records as separate, effective-dated links. Do not let a roster import create family bindings; the existing invite-email handshake and account-creation flow remain authoritative. Student commits create/update only SIS enrollment and student records; grade and homeroom remain in staged normalized payloads because the inspected canonical tables have no matching fields.

## Tenant and module authorization

Every batch, source profile, mapping, staged row, sync run, and audit event is tenant-scoped. The server derives tenant and actor from a verified authenticated session plus trusted server-side membership/role records. Never accept tenant ID, actor ID, module entitlement, or permission claims from request JSON or user-editable metadata.

Required capabilities (names are contract labels, not claims that current DB roles already exist):

- `intake.view`
- `intake.upload`
- `intake.configure_mapping`
- `intake.validate`
- `intake.commit`
- `intake.manage_sources`
- `intake.manage_schedules`
- `intake.rollback`

Central receives these through a district/school administration grant. Control receives them through a contractor organization grant. Command inherits only the explicitly delegated subset from its parent tenant and assigned operational scope; no implicit cross-tenant access. Bay later receives the same capability interface under its own authorized operational scope. UI visibility is not authorization.

## Database source connection model

Database credentials are stored only in an approved server-side secret store, referenced by opaque secret IDs. The application database stores non-secret connection metadata: tenant, source type, host/database identifier, secret reference, read-only verification status, last successful check, and schedule state. Never store plaintext passwords, connection strings, private keys, or service-role credentials in Git, browser storage, logs, or intake rows.

Require TLS, network allow-listing/private connectivity where available, read-only source permissions, query/table allow-lists, statement timeouts, bounded extraction, and credential rotation. Source profiles default disabled until a server-side connectivity check succeeds. Never allow arbitrary hostnames from an untrusted browser request (SSRF protection).

## Sync semantics

- Stable identity: `(tenant_id, source_system_id, dataset_type, source_record_key)`.
- Each run has a unique idempotency key, start/end timestamps, source watermark, counts, status, and sanitized error summary.
- Use a per-source advisory lock or equivalent lease to prevent overlapping runs.
- Upsert only changed fields from mapped source columns; preserve Orbit-managed fields that are not source-owned.
- Conflicts between source-owned and Orbit-managed fields are surfaced for review, not silently overwritten.
- Retry transient failures with bounded exponential backoff; do not retry validation or authorization failures.
- A schedule is paused after repeated failures or expired credentials and requires an authorized operator to resume.

## API contract (version 1)

All routes require a verified user JWT and server-side capability check. All writes are server-side. Request bodies do not carry trusted tenant/actor identifiers.

- `POST /intake/v1/batches` — create a manual-upload or database-migration batch.
- `POST /intake/v1/batches/{id}/upload` — attach a quarantined file to a batch.
- `POST /intake/v1/batches/{id}/parse` — parse and normalize.
- `PUT /intake/v1/batches/{id}/mapping` — save a versioned field map.
- `POST /intake/v1/batches/{id}/validate` — validate, deduplicate, and calculate delta.
- `GET /intake/v1/batches/{id}` — status, counts, validation summary, and audit history.
- `POST /intake/v1/batches/{id}/commit` — explicit, idempotent commit after review.
- `POST /intake/v1/batches/{id}/cancel` — cancel an uncommitted batch.
- `POST /intake/v1/sources` — create a disabled database source profile.
- `POST /intake/v1/sources/{id}/test` — server-side connection test.
- `POST /intake/v1/sources/{id}/migrations` — create an initial-load run.
- `PUT /intake/v1/sources/{id}/schedule` — configure recurring sync.
- `POST /intake/v1/sources/{id}/sync` — request an authorized manual sync.
- `POST /intake/v1/runs/{id}/rollback` — request a separately authorized compensating rollback.

Responses include `contract_version`, opaque IDs, lifecycle status, counts, and safe error codes. Never return raw source credentials or unrestricted staged student records.

## Persistence contract to reconcile before SQL implementation

The following logical entities are required, but physical table names, schemas, foreign keys, tenant resolver, authorization functions, storage bucket policies, and existing audit conventions must be reconciled against the live schema before a migration is authored:

- intake source profiles
- intake batches
- private quarantined file objects
- dataset and mapping versions
- staged normalized records
- row/field validation issues
- batch commit ledger and idempotency keys
- sync runs and source watermarks
- append-only intake audit events
- module capability grants

Do not create parallel tenant, membership, person, student, guardian, employee, or family-binding tables if Orbit already has canonical equivalents. Do not add permissive RLS policies. Prefer private schemas/storage and narrowly scoped server operations. Any privileged function must have a fixed search_path, explicit actor/tenant authorization, minimal grants, and security review.

## Rollout gates

1. Inspect production and staging schemas read-only; identify canonical tenant, membership, student, guardian, employee, storage, and audit contracts.
2. Reconcile this logical model with existing phase 1/2/3 SQL and existing SIS helpers. Reuse existing canonical entities; no guessed replacements.
3. Author migration using the repository's established migration workflow; apply to staging only.
4. Test RLS and capability boundaries with distinct synthetic Central and Control tenants, including a Command child scope and cross-tenant negative tests.
5. Test parser limits, malformed files, duplicate keys, idempotent commits, retry behavior, snapshot omissions, rollback, and no-auth-user-creation.
6. Add recurring sync only after a real approved source connector and secret store are configured.
7. Only after staging evidence and explicit approval, plan production rollout.

## UI handoff

Central and Control screens should be thin clients over the same API: Intake Overview, Upload / Connect Database, Dataset + Mapping, Validation Review, Change Preview, Commit Confirmation, Sync Schedule, Run History, and Error Resolution. Display tenant/module scope and permission state. Command shows the inherited intake view only when the parent explicitly delegates it. Bay can reuse the same screens with a different capability grant and dataset allow-list.

The earlier Lovable draft parser is not a trusted server implementation and is not part of this backend contract until ported, reviewed, and tested in this repository.
