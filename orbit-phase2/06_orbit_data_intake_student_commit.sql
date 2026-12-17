-- Atomic, tenant-checked promotion for the first canonical SIS dataset.
-- Guardian and employee records remain staged until their Auth/identity contracts are linked.
BEGIN;

CREATE OR REPLACE FUNCTION public.orbit_intake_commit_students(
  p_tenant_id uuid,
  p_batch_id uuid,
  p_actor_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_batch public.orbit_intake_batches%ROWTYPE;
  v_row record;
  v_school_id uuid;
  v_existing_tenant uuid;
  v_existing_school uuid;
  v_sis_id text;
  v_name text;
  v_school_code text;
  v_enrollment_status text;
  v_created integer := 0;
  v_updated integer := 0;
  v_total integer := 0;
  v_was_existing boolean := false;
BEGIN
  IF coalesce(auth.jwt()->>'role','') <> 'service_role' THEN
    RAISE EXCEPTION 'SERVICE_ROLE_REQUIRED' USING ERRCODE='42501';
  END IF;
  IF p_tenant_id IS NULL OR p_batch_id IS NULL OR p_actor_id IS NULL THEN
    RAISE EXCEPTION 'INVALID_COMMIT_REQUEST' USING ERRCODE='22023';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.staff_profiles sp
    WHERE sp.id=p_actor_id AND sp.tenant_id=p_tenant_id AND sp.is_active=true AND sp.archived_at IS NULL
  ) THEN
    RAISE EXCEPTION 'ACTIVE_TENANT_STAFF_REQUIRED' USING ERRCODE='42501';
  END IF;

  SELECT * INTO v_batch
  FROM public.orbit_intake_batches
  WHERE id=p_batch_id AND tenant_id=p_tenant_id
  FOR UPDATE;

  IF NOT FOUND THEN RAISE EXCEPTION 'BATCH_NOT_FOUND' USING ERRCODE='P0002'; END IF;
  IF v_batch.status='COMMITTED' THEN
    RETURN jsonb_build_object('ok',true,'already_committed',true,'batch_id',p_batch_id,'counts',v_batch.counts);
  END IF;
  IF v_batch.status <> 'VALIDATED' OR v_batch.dataset_type <> 'STUDENTS' THEN
    RAISE EXCEPTION 'BATCH_NOT_READY_FOR_STUDENT_COMMIT' USING ERRCODE='55000';
  END IF;
  IF v_batch.portal_source NOT IN ('CENTRAL','COMMAND') OR
     (v_batch.portal_source='COMMAND' AND v_batch.parent_portal <> 'CENTRAL') THEN
    RAISE EXCEPTION 'STUDENT_COMMIT_PORTAL_NOT_ALLOWED' USING ERRCODE='42501';
  END IF;
  IF v_batch.scope_type NOT IN ('DISTRICT','SCHOOL') OR
     (v_batch.scope_type='DISTRICT' AND v_batch.scope_id <> p_tenant_id) THEN
    RAISE EXCEPTION 'STUDENT_COMMIT_SCOPE_INVALID' USING ERRCODE='42501';
  END IF;

  SELECT count(*) INTO v_total
  FROM public.orbit_intake_staged_rows
  WHERE tenant_id=p_tenant_id AND batch_id=p_batch_id;
  IF v_total=0 THEN RAISE EXCEPTION 'EMPTY_STUDENT_BATCH' USING ERRCODE='22023'; END IF;
  IF EXISTS (
    SELECT 1 FROM public.orbit_intake_staged_rows
    WHERE tenant_id=p_tenant_id AND batch_id=p_batch_id AND row_status <> 'VALID'
  ) THEN
    RAISE EXCEPTION 'STUDENT_BATCH_HAS_INVALID_ROWS' USING ERRCODE='23514';
  END IF;

  FOR v_row IN
    SELECT id, normalized_payload
    FROM public.orbit_intake_staged_rows
    WHERE tenant_id=p_tenant_id AND batch_id=p_batch_id
    ORDER BY row_number
    FOR UPDATE
  LOOP
    v_sis_id := nullif(btrim(v_row.normalized_payload->>'source_student_id'),'');
    v_name := nullif(btrim(v_row.normalized_payload->>'full_name'),'');
    v_school_code := nullif(btrim(v_row.normalized_payload->>'school_code'),'');
    v_enrollment_status := lower(coalesce(nullif(btrim(v_row.normalized_payload->>'enrollment_status'),''),'active'));

    IF v_sis_id IS NULL OR v_name IS NULL OR v_school_code IS NULL THEN
      RAISE EXCEPTION 'STUDENT_REQUIRED_FIELD_MISSING' USING ERRCODE='23514';
    END IF;
    IF v_enrollment_status NOT IN ('active','graduated','withdrawn','transferred','suspended') THEN
      RAISE EXCEPTION 'INVALID_ENROLLMENT_STATUS' USING ERRCODE='23514';
    END IF;

    SELECT s.id INTO v_school_id
    FROM public.schools s
    WHERE s.district_id=p_tenant_id
      AND s.tenant_id=p_tenant_id
      AND s.school_code=v_school_code;
    IF v_school_id IS NULL THEN RAISE EXCEPTION 'SCHOOL_CODE_NOT_FOUND' USING ERRCODE='23503'; END IF;
    IF v_batch.scope_type='SCHOOL' AND v_batch.scope_id <> v_school_id THEN
      RAISE EXCEPTION 'STUDENT_OUTSIDE_ASSIGNED_SCHOOL' USING ERRCODE='42501';
    END IF;

    v_was_existing := false;
    SELECT e.tenant_id,e.school_id INTO v_existing_tenant,v_existing_school
    FROM public.student_sis_enrollment e
    WHERE e.sis_student_id=v_sis_id
    FOR UPDATE;
    IF FOUND THEN
      IF v_existing_tenant IS DISTINCT FROM p_tenant_id OR v_existing_school IS DISTINCT FROM v_school_id THEN
        RAISE EXCEPTION 'EXISTING_STUDENT_TENANT_OR_SCHOOL_CONFLICT' USING ERRCODE='23505';
      END IF;
      UPDATE public.student_sis_enrollment
      SET full_name=v_name,enrollment_status=v_enrollment_status,updated_at=clock_timestamp()
      WHERE sis_student_id=v_sis_id AND tenant_id=p_tenant_id;
      v_updated := v_updated + 1;
      v_was_existing := true;
    ELSE
      INSERT INTO public.student_sis_enrollment (
        sis_student_id,school_id,enrollment_status,full_name,tenant_id,demographics_source
      ) VALUES (
        v_sis_id,v_school_id,v_enrollment_status,v_name,p_tenant_id,'SIS'
      );
      v_created := v_created + 1;
    END IF;

    SELECT s.tenant_id,s.school_id INTO v_existing_tenant,v_existing_school
    FROM public.students s
    WHERE s.sis_student_id=v_sis_id
    FOR UPDATE;
    IF FOUND THEN
      IF v_existing_tenant IS DISTINCT FROM p_tenant_id OR v_existing_school IS DISTINCT FROM v_school_id THEN
        RAISE EXCEPTION 'EXISTING_STUDENT_RECORD_CONFLICT' USING ERRCODE='23505';
      END IF;
    ELSE
      INSERT INTO public.students (sis_student_id,school_id,tenant_id)
      VALUES (v_sis_id,v_school_id,p_tenant_id);
    END IF;

    UPDATE public.orbit_intake_staged_rows
    SET row_status='APPROVED',change_action=CASE WHEN v_was_existing THEN 'UPDATE' ELSE 'CREATE' END
    WHERE id=v_row.id AND tenant_id=p_tenant_id;
  END LOOP;

  UPDATE public.orbit_intake_batches
  SET status='COMMITTED',
      counts=coalesce(counts,'{}'::jsonb) || jsonb_build_object(
        'total',v_total,'created',v_created,'updated',v_updated,'committed',v_total
      ),
      reviewed_by=p_actor_id,reviewed_at=clock_timestamp(),committed_at=clock_timestamp(),updated_at=clock_timestamp()
  WHERE id=p_batch_id AND tenant_id=p_tenant_id;

  INSERT INTO public.orbit_intake_audit_events(tenant_id,batch_id,actor_id,event_type,event_data)
  VALUES(p_tenant_id,p_batch_id,p_actor_id,'INTAKE_STUDENT_BATCH_COMMITTED',
    jsonb_build_object('created',v_created,'updated',v_updated,'total',v_total,'scope_type',v_batch.scope_type,'scope_id',v_batch.scope_id));

  RETURN jsonb_build_object('ok',true,'already_committed',false,'batch_id',p_batch_id,
    'counts',jsonb_build_object('total',v_total,'created',v_created,'updated',v_updated));
END
$function$;

REVOKE ALL ON FUNCTION public.orbit_intake_commit_students(uuid,uuid,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.orbit_intake_commit_students(uuid,uuid,uuid) TO service_role;

COMMIT;
