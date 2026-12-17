# Orbit Data Intake UX Handoff

Status: backend API deployed to Orbit Systems Staging. This is the implementation contract for the Central and Control UX and delegated Command entry point. Do not create a second importer or duplicate server-side validation.

## Entry points and ownership

- **Central Admin**: district intake; a Principal is limited to the assigned school.
- **Control Contractors**: contractor-scoped employee and dispatch intake; requires the existing `ROSTER_SYNC_FORCE` permission.
- **Command**: appears inside its selected parent portal (Central or Control). It inherits that parent’s tenant and school/contractor scope. It is not an independent tenant.
- **Bay**: show as unavailable / future capability only. Do not enable an intake action or grant Bay access.

## Guided workflow

1. **Choose intake** — dataset (Students, Guardians, Employees, Dispatch Personnel) and mode (CSV/XLSX file, initial PostgreSQL migration, or manual full/delta sync).
2. **Upload / connect** — accept CSV/XLSX only for file uploads. For a database source, collect the source profile fields and send credentials only to the server-side source registration endpoint. Never persist credentials in browser storage, logs, analytics, or GitHub.
3. **Select worksheet** — if XLSX has multiple non-empty worksheets, show the returned worksheet names and require an explicit selection. For the HR sample, the roster sheet is `Employee_Intake`, not `Dashboard`.
4. **Map columns** — display backend mapping suggestions as suggestions only. Require operator review and save an explicit canonical-field-to-source-header mapping. Do not offer sensitive source columns as valid targets.
5. **Validate** — show total, valid, invalid, duplicate, restricted-data-held, and tenant-partition-held counts. Show field-level issue codes and row numbers, not raw sensitive values.
6. **Review** — let authorized operators correct the source or mapping and re-upload/remap. Never silently discard or override validation issues.
7. **Commit / approve** — Students use the explicit commit action only after every blocking issue is resolved. Guardian and employee batches enter the existing roster-sync reconciliation queue; do not create Auth users, family bindings, staff profiles, or app roles here.
8. **Audit / status** — show batch state, actor, time, action, and safe counts. No source credentials or restricted values in the UI.

## Required UX guardrails

- Treat the server response as authoritative. Browser preview is informational only.
- No mock-success state. If a request fails or authorization is denied, show the actual failure and preserve the batch for review.
- Keep tenant, school, and contractor scope visible in the batch summary. Never allow the client to choose another tenant.
- Student enrollment must be `ACTIVE` for the current commit path. `PENDING_VERIFY`, `WITHDRAWN`, and unknown statuses are held for separate reconciliation.
- Employee employment status is required. Only `ACTIVE` rows can proceed to the current employee queue; `PENDING_ONBOARDING`, `ON_LEAVE`, and `TERMINATED` are held.
- Source values such as `CENTRAL`, `PILOT`, `BAY_ADMIN`, or `BAY_TECH` are source labels, not grants of Orbit permissions. Account creation and app-role assignment happen in the separate verified signup / identity workflow.
- Populated identity, DOB/SSN, medical/allergy, custody, restricted-adult, pickup, CDL/license, endorsement, background-check, age, or other restricted qualification fields cause a blocking review issue. Do not display or retain their values in the roster preview.
- A populated `tenant_code` column blocks the batch. Split mixed-tenant exports before upload; one batch must represent one tenant.
- Do not import passwords. People establish their own credentials during the separate verified signup flow.
- Guardian relationship records do not create family bindings. The existing invite-email handshake remains mandatory.
- Do not make employee identities or `staff_profiles` without an actual authenticated identity.
- Grade and homeroom can be shown as staged data but are not yet committed to canonical student tables.
- Keep scheduled sync controls disabled until the scheduled worker is implemented and verified.

## API operations

Use the exact routes, request shapes, portal/parentPortal rules, and response contracts in `supabase/functions/orbit-data-intake/README.md` and `docs/ORBIT_DATA_INTAKE_API_V1.yaml`. All requests require a valid user JWT; the backend independently authorizes tenant and module scope.

## Acceptance checks before UX release

- Central district operator can create, upload, map, validate, review, and commit an ACTIVE synthetic student roster.
- Central Principal cannot view or commit another school’s batch.
- Control contractor can intake only the assigned contractor’s employee/dispatch records.
- Command inherits the selected Central or Control parent scope and cannot switch it client-side.
- Multi-sheet HR workbook prompts for worksheet selection and reads only `Employee_Intake`.
- Sensitive/restricted rows are blocked without exposing the values.
- Mixed-tenant rows are blocked until the source is split.
- Non-active student/employee records are blocked from the current promotion path.
- Employee role labels do not create application permissions.
- Guardian approval queues reconciliation only; no family binding is created.
- No Auth passwords or credentials are imported.
- Bay remains disabled.
