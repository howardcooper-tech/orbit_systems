-- Duplicate source keys are retained as validation issues, not rejected by storage.
BEGIN;
DROP INDEX IF EXISTS public.orbit_intake_staged_rows_source_key_uq;
CREATE INDEX IF NOT EXISTS orbit_intake_staged_rows_source_key_idx
  ON public.orbit_intake_staged_rows (tenant_id, batch_id, source_record_key)
  WHERE source_record_key IS NOT NULL;
COMMIT;
