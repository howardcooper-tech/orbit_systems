-- Orbit Phase 2 — secure shared intake batches (Central / Control / delegated Command / future Bay)
-- This migration is additive. It does not alter canonical student, guardian, employee, or Auth records.

BEGIN;

CREATE TABLE IF NOT EXISTS public.orbit_intake_batches (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid NOT NULL REFERENCES public.districts(id) ON DELETE RESTRICT,
  created_by uuid NOT NULL REFERENCES auth.users(id) ON DELETE RESTRICT,
  portal_source text NOT NULL CHECK (portal_source IN ('CENTRAL','CONTROL','COMMAND','BAY')),
  parent_portal text CHECK (parent_portal IS NULL OR parent_portal IN ('CENTRAL','CONTROL')),
  CONSTRAINT orbit_intake_batches_parent_scope_check CHECK ((portal_source = 'COMMAND' AND parent_portal IS NOT NULL) OR (portal_source <> 'COMMAND' AND parent_portal IS NULL)),
  dataset_type text NOT NULL CHECK (dataset_type IN ('STUDENTS','GUARDIANS','EMPLOYEES','DISPATCH_PERSONNEL')),
  intake_mode text NOT NULL CHECK (intake_mode IN ('MANUAL_FILE','DATABASE_MIGRATION','RECURRING_SYNC')),
  status text NOT NULL DEFAULT 'CREATED' CHECK (status IN (
    'CREATED','QUARANTINED','PARSED','MAPPED','VALIDATED','AWAITING_REVIEW',
    'APPROVED_FOR_SYNC','REJECTED','CANCELLED','FAILED'
  )),
  source_id uuid REFERENCES public.orbit_integration_sources(id) ON DELETE SET NULL,
  scope_type text NOT NULL CHECK (scope_type IN ('TENANT','DISTRICT','SCHOOL','CONTRACTOR')),
  scope_id uuid,
  file_name text,
  file_size_bytes bigint CHECK (file_size_bytes IS NULL OR file_size_bytes BETWEEN 1 AND 10485760),
  file_sha256 text,
  storage_path text,
  mapping jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(mapping) = 'object'),
  counts jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(counts) = 'object'),
  error_summary jsonb NOT NULL DEFAULT '[]'::jsonb CHECK (jsonb_typeof(error_summary) = 'array'),
  idempotency_key text,
  sync_request_id uuid REFERENCES public.orbit_roster_sync_requests(id) ON DELETE SET NULL,
  source_watermark text,
  reviewed_by uuid REFERENCES auth.users(id) ON DELETE RESTRICT,
  reviewed_at timestamptz,
  committed_at timestamptz,
  expires_at timestamptz NOT NULL DEFAULT (clock_timestamp() + interval '7 days'),
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT orbit_intake_batches_id_tenant_uq UNIQUE (id, tenant_id),
  CONSTRAINT orbit_intake_batches_file_metadata_check CHECK (
    (storage_path IS NULL AND file_name IS NULL AND file_size_bytes IS NULL AND file_sha256 IS NULL)
    OR
    (storage_path IS NOT NULL AND file_name IS NOT NULL AND file_size_bytes IS NOT NULL AND file_sha256 IS NOT NULL)
  )
);

CREATE UNIQUE INDEX IF NOT EXISTS orbit_intake_batches_idempotency_uq
  ON public.orbit_intake_batches (tenant_id, idempotency_key)
  WHERE idempotency_key IS NOT NULL;
CREATE INDEX IF NOT EXISTS orbit_intake_batches_tenant_created_idx
  ON public.orbit_intake_batches (tenant_id, created_at DESC);
CREATE INDEX IF NOT EXISTS orbit_intake_batches_status_idx
  ON public.orbit_intake_batches (status, updated_at);

CREATE TABLE IF NOT EXISTS public.orbit_intake_staged_rows (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid NOT NULL REFERENCES public.districts(id) ON DELETE RESTRICT,
  batch_id uuid NOT NULL REFERENCES public.orbit_intake_batches(id) ON DELETE CASCADE,
  row_number integer NOT NULL CHECK (row_number > 0),
  source_record_key text,
  raw_payload jsonb NOT NULL CHECK (jsonb_typeof(raw_payload) = 'object'),
  normalized_payload jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(normalized_payload) = 'object'),
  validation_issues jsonb NOT NULL DEFAULT '[]'::jsonb CHECK (jsonb_typeof(validation_issues) = 'array'),
  row_status text NOT NULL DEFAULT 'PENDING' CHECK (row_status IN ('PENDING','VALID','INVALID','DUPLICATE','CONFLICT','APPROVED')),
  change_action text NOT NULL DEFAULT 'UNASSESSED' CHECK (change_action IN ('UNASSESSED','CREATE','UPDATE','UNCHANGED','CONFLICT')),
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT orbit_intake_staged_rows_batch_row_uq UNIQUE (batch_id, row_number),
  CONSTRAINT orbit_intake_staged_rows_tenant_batch_fk FOREIGN KEY (batch_id, tenant_id)
    REFERENCES public.orbit_intake_batches(id, tenant_id) ON DELETE CASCADE
);

CREATE UNIQUE INDEX IF NOT EXISTS orbit_intake_staged_rows_source_key_uq
  ON public.orbit_intake_staged_rows (tenant_id, batch_id, source_record_key)
  WHERE source_record_key IS NOT NULL;
CREATE INDEX IF NOT EXISTS orbit_intake_staged_rows_batch_status_idx
  ON public.orbit_intake_staged_rows (tenant_id, batch_id, row_status);

CREATE TABLE IF NOT EXISTS public.orbit_intake_audit_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid NOT NULL REFERENCES public.districts(id) ON DELETE RESTRICT,
  batch_id uuid REFERENCES public.orbit_intake_batches(id) ON DELETE SET NULL,
  actor_id uuid REFERENCES auth.users(id) ON DELETE RESTRICT,
  event_type text NOT NULL,
  event_data jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(event_data) = 'object'),
  created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX IF NOT EXISTS orbit_intake_audit_tenant_created_idx
  ON public.orbit_intake_audit_events (tenant_id, created_at DESC);

ALTER TABLE public.orbit_intake_batches ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.orbit_intake_batches FORCE ROW LEVEL SECURITY;
ALTER TABLE public.orbit_intake_staged_rows ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.orbit_intake_staged_rows FORCE ROW LEVEL SECURITY;
ALTER TABLE public.orbit_intake_audit_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.orbit_intake_audit_events FORCE ROW LEVEL SECURITY;

REVOKE ALL ON public.orbit_intake_batches FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.orbit_intake_staged_rows FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.orbit_intake_audit_events FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.orbit_intake_batches TO service_role;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.orbit_intake_staged_rows TO service_role;
GRANT SELECT, INSERT ON public.orbit_intake_audit_events TO service_role;

INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES (
  'orbit-intake-quarantine',
  'orbit-intake-quarantine',
  false,
  10485760,
  ARRAY[
    'text/csv',
    'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
    'application/octet-stream'
  ]
)
ON CONFLICT (id) DO UPDATE
SET public = false,
    file_size_limit = 10485760,
    allowed_mime_types = EXCLUDED.allowed_mime_types;

-- No client storage policies are created. Only the server-side Edge Function service role
-- can read/write quarantine objects. The Edge Function enforces actor/tenant scope itself.

-- Per-source connection credentials are encrypted by Supabase Vault. Plaintext credentials
-- never enter Orbit application tables, audit events, browser storage, or Git.
CREATE TABLE IF NOT EXISTS public.orbit_intake_source_credentials (
  source_id uuid PRIMARY KEY REFERENCES public.orbit_integration_sources(id) ON DELETE CASCADE,
  tenant_id uuid NOT NULL REFERENCES public.districts(id) ON DELETE RESTRICT,
  vault_secret_id uuid NOT NULL,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  updated_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
ALTER TABLE public.orbit_intake_source_credentials ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.orbit_intake_source_credentials FORCE ROW LEVEL SECURITY;
REVOKE ALL ON public.orbit_intake_source_credentials FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.orbit_intake_source_credentials TO service_role;

CREATE OR REPLACE FUNCTION public.orbit_intake_store_source_secret(
  p_tenant_id uuid, p_source_id uuid, p_secret text
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_secret_id uuid;
  v_name text;
BEGIN
  IF coalesce(auth.jwt()->>'role','') <> 'service_role' THEN
    RAISE EXCEPTION 'SERVICE_ROLE_REQUIRED' USING ERRCODE='42501';
  END IF;
  IF p_tenant_id IS NULL OR p_source_id IS NULL OR p_secret IS NULL OR length(p_secret) NOT BETWEEN 1 AND 4096 THEN
    RAISE EXCEPTION 'INVALID_SOURCE_SECRET' USING ERRCODE='22023';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.orbit_integration_sources s
    WHERE s.id=p_source_id AND s.tenant_id=p_tenant_id
  ) THEN
    RAISE EXCEPTION 'SOURCE_NOT_FOUND' USING ERRCODE='42501';
  END IF;
  v_name := 'orbit-intake-source-' || p_tenant_id::text || '-' || p_source_id::text;
  SELECT c.vault_secret_id INTO v_secret_id
  FROM public.orbit_intake_source_credentials c
  WHERE c.source_id=p_source_id AND c.tenant_id=p_tenant_id;
  IF v_secret_id IS NULL THEN
    v_secret_id := vault.create_secret(p_secret,v_name,'Orbit read-only database source credential',NULL);
    INSERT INTO public.orbit_intake_source_credentials(source_id,tenant_id,vault_secret_id)
    VALUES(p_source_id,p_tenant_id,v_secret_id);
  ELSE
    PERFORM vault.update_secret(v_secret_id,p_secret,v_name,'Orbit read-only database source credential',NULL);
    UPDATE public.orbit_intake_source_credentials
    SET updated_at=clock_timestamp()
    WHERE source_id=p_source_id AND tenant_id=p_tenant_id;
  END IF;
  RETURN v_secret_id;
END
$function$;

CREATE OR REPLACE FUNCTION public.orbit_intake_read_source_secret(p_source_id uuid)
RETURNS text
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE v_secret text;
BEGIN
  IF coalesce(auth.jwt()->>'role','') <> 'service_role' THEN
    RAISE EXCEPTION 'SERVICE_ROLE_REQUIRED' USING ERRCODE='42501';
  END IF;
  SELECT d.decrypted_secret INTO v_secret
  FROM public.orbit_intake_source_credentials c
  JOIN vault.decrypted_secrets d ON d.id=c.vault_secret_id
  WHERE c.source_id=p_source_id;
  IF v_secret IS NULL THEN RAISE EXCEPTION 'SOURCE_SECRET_NOT_FOUND' USING ERRCODE='P0002'; END IF;
  RETURN v_secret;
END
$function$;

REVOKE ALL ON FUNCTION public.orbit_intake_store_source_secret(uuid,uuid,text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.orbit_intake_read_source_secret(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.orbit_intake_store_source_secret(uuid,uuid,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.orbit_intake_read_source_secret(uuid) TO service_role;

COMMIT;
