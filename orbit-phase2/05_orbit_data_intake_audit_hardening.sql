-- Tighten service-role table privileges for Orbit intake.
-- Staging-first additive hardening; does not change existing Orbit tables.
BEGIN;
REVOKE TRUNCATE, REFERENCES, TRIGGER ON public.orbit_intake_batches FROM service_role;
REVOKE TRUNCATE, REFERENCES, TRIGGER ON public.orbit_intake_staged_rows FROM service_role;
REVOKE TRUNCATE, REFERENCES, TRIGGER ON public.orbit_intake_source_credentials FROM service_role;
REVOKE UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER ON public.orbit_intake_audit_events FROM service_role;
GRANT SELECT, INSERT ON public.orbit_intake_audit_events TO service_role;
COMMIT;
