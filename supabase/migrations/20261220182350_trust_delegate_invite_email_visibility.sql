-- Parent-controlled Trust delegate inventory, revocation, and pending-invite cancellation.

CREATE OR REPLACE FUNCTION public.get_my_trust_delegate_authorizations()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_actor uuid := auth.uid();
  v_tenant uuid := public.jwt_tenant_id();
  v_result jsonb;
BEGIN
  IF v_actor IS NULL OR v_tenant IS NULL THEN
    RAISE EXCEPTION 'AUTH_REQUIRED' USING errcode = '42501';
  END IF;

  WITH family_students AS (
    SELECT s.id, s.sis_student_id, s.school_id
    FROM public.students s
    JOIN public.student_guardians sg ON sg.student_id = s.id
    WHERE s.tenant_id = v_tenant
      AND s.archived_at IS NULL
      AND sg.parent_id = v_actor
      AND (sg.tenant_id = v_tenant OR sg.tenant_id IS NULL)
  ),
  student_labels AS (
    SELECT fs.id AS student_id,
           coalesce(nullif(btrim(en.full_name), ''), 'Student') AS student_label,
           sch.school_name
    FROM family_students fs
    JOIN public.schools sch ON sch.id = fs.school_id
    LEFT JOIN LATERAL (
      SELECT e.full_name
      FROM public.student_sis_enrollment e
      WHERE e.sis_student_id = fs.sis_student_id
        AND e.school_id = fs.school_id
        AND e.tenant_id = v_tenant
        AND e.archived_at IS NULL
      ORDER BY e.updated_at DESC
      LIMIT 1
    ) en ON true
  ),
  active_delegates AS (
    SELECT
      sl.student_id,
      sl.student_label,
      sl.school_name,
      ssa.secondary_id,
      NULL::uuid AS invite_id,
      NULL::text AS invited_email,
      coalesce(
        nullif(btrim(concat_ws(' ', sap.first_name, sap.last_name)), ''),
        'Authorized adult'
      ) AS delegate_name,
      ssa.relationship_label,
      'ACTIVE'::text AS status,
      ssa.morning_track_allowed,
      ssa.afternoon_track_allowed,
      ssa.chaperone_approved_status,
      NULL::timestamptz AS expires_at,
      ssa.created_at,
      EXISTS (
        SELECT 1
        FROM public.curbside_registrations cr
        JOIN public.curbside_authorized_pickups cap
          ON cap.registration_id = cr.id
        WHERE cr.student_id = sl.student_id
          AND cr.tenant_id = v_tenant
          AND cr.status = 'ACTIVE'
          AND cr.valid_from <= current_date
          AND (cr.valid_to IS NULL OR cr.valid_to >= current_date)
          AND cap.tenant_id = v_tenant
          AND cap.auth_user_id = ssa.secondary_id
          AND cap.is_active
          AND cap.valid_from <= current_date
          AND (cap.valid_to IS NULL OR cap.valid_to >= current_date)
      ) AS pickup_permitted
    FROM student_labels sl
    JOIN public.student_secondary_authorizations ssa
      ON ssa.student_id = sl.student_id
     AND coalesce(ssa.tenant_id, v_tenant) = v_tenant
    LEFT JOIN public.secondary_authorized_profiles sap
      ON sap.id = ssa.secondary_id
     AND sap.tenant_id = v_tenant
  ),
  pending_invites AS (
    SELECT
      sl.student_id,
      sl.student_label,
      sl.school_name,
      NULL::uuid AS secondary_id,
      i.id AS invite_id,
      i.invited_email,
      'Invitation pending'::text AS delegate_name,
      i.relationship_label,
      'PENDING'::text AS status,
      i.morning_track_allowed,
      i.afternoon_track_allowed,
      i.chaperone_approved_status,
      i.expires_at,
      i.created_at,
      false AS pickup_permitted
    FROM student_labels sl
    JOIN public.trust_delegate_invitations i
      ON i.student_id = sl.student_id
     AND i.tenant_id = v_tenant
     AND i.status = 'PENDING'
     AND i.expires_at > clock_timestamp()
  )
  SELECT coalesce(
    jsonb_agg(
      jsonb_build_object(
        'student_id', x.student_id,
        'student_label', x.student_label,
        'school', x.school_name,
        'secondary_id', x.secondary_id,
        'invite_id', x.invite_id,
        'invited_email', x.invited_email,
        'delegate_name', x.delegate_name,
        'relationship_label', x.relationship_label,
        'status', x.status,
        'morning_track_allowed', x.morning_track_allowed,
        'afternoon_track_allowed', x.afternoon_track_allowed,
        'chaperone_approved_status', x.chaperone_approved_status,
        'pickup_permitted', x.pickup_permitted,
        'expires_at', x.expires_at,
        'created_at', x.created_at
      )
      ORDER BY x.student_label, x.status, x.delegate_name
    ),
    '[]'::jsonb
  )
  INTO v_result
  FROM (
    SELECT * FROM active_delegates
    UNION ALL
    SELECT * FROM pending_invites
  ) x;

  RETURN v_result;
END;
$function$;

REVOKE ALL ON FUNCTION public.get_my_trust_delegate_authorizations() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_my_trust_delegate_authorizations() TO authenticated;
