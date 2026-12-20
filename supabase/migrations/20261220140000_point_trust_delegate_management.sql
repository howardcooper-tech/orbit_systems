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

REVOKE ALL ON FUNCTION public.get_my_trust_delegate_authorizations()
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_my_trust_delegate_authorizations()
  TO authenticated;

CREATE OR REPLACE FUNCTION public.revoke_trust_delegate_authorization(
  p_student_id uuid,
  p_secondary_id uuid,
  p_reason text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_actor uuid := auth.uid();
  v_tenant uuid := public.jwt_tenant_id();
  v_authorization public.student_secondary_authorizations%rowtype;
  v_authorization_found boolean := false;
  v_invites_revoked integer := 0;
  v_pickups_revoked integer := 0;
BEGIN
  IF v_actor IS NULL OR v_tenant IS NULL THEN
    RAISE EXCEPTION 'AUTH_REQUIRED' USING errcode = '42501';
  END IF;
  IF p_student_id IS NULL OR p_secondary_id IS NULL THEN
    RAISE EXCEPTION 'STUDENT_AND_DELEGATE_REQUIRED' USING errcode = '22023';
  END IF;
  IF p_reason IS NOT NULL AND char_length(p_reason) > 500 THEN
    RAISE EXCEPTION 'REVOCATION_REASON_TOO_LONG' USING errcode = '22023';
  END IF;
  IF NOT public.is_parent_of_student(p_student_id, v_actor) THEN
    RAISE EXCEPTION 'AUTHORITY_ERROR: Point guardian required' USING errcode = '42501';
  END IF;

  SELECT *
  INTO v_authorization
  FROM public.student_secondary_authorizations ssa
  WHERE ssa.student_id = p_student_id
    AND ssa.secondary_id = p_secondary_id
    AND coalesce(ssa.tenant_id, v_tenant) = v_tenant
  FOR UPDATE;

  v_authorization_found := FOUND;

  IF v_authorization_found THEN
    DELETE FROM public.student_secondary_authorizations
    WHERE id = v_authorization.id;
  END IF;

  UPDATE public.trust_delegate_invitations i
  SET status = 'REVOKED',
      accepted_by = NULL,
      accepted_at = NULL,
      updated_at = clock_timestamp()
  WHERE i.tenant_id = v_tenant
    AND i.student_id = p_student_id
    AND i.accepted_by = p_secondary_id
    AND i.status = 'ACCEPTED';
  GET DIAGNOSTICS v_invites_revoked = ROW_COUNT;

  UPDATE public.curbside_authorized_pickups cap
  SET is_active = false,
      updated_by = v_actor,
      updated_at = clock_timestamp()
  FROM public.curbside_registrations cr
  WHERE cap.registration_id = cr.id
    AND cr.student_id = p_student_id
    AND cr.tenant_id = v_tenant
    AND cap.tenant_id = v_tenant
    AND cap.auth_user_id = p_secondary_id
    AND cap.is_active;
  GET DIAGNOSTICS v_pickups_revoked = ROW_COUNT;

  IF v_authorization_found OR v_invites_revoked > 0 OR v_pickups_revoked > 0 THEN
    INSERT INTO public.audit_worm_ledger (
      tenant_id, actor_id, action_type, source_table, source_record_id,
      old_row, new_row, jwt_tenant_id
    ) VALUES (
      v_tenant,
      v_actor,
      'TRUST_DELEGATE_AUTHORIZATION_REVOKED',
      'student_secondary_authorizations',
      coalesce(v_authorization.id, p_student_id),
      CASE WHEN v_authorization_found THEN
        jsonb_build_object(
          'student_id', p_student_id,
          'secondary_id', p_secondary_id,
          'relationship_label', v_authorization.relationship_label,
          'morning_track_allowed', v_authorization.morning_track_allowed,
          'afternoon_track_allowed', v_authorization.afternoon_track_allowed
        )
      ELSE '{}'::jsonb END,
      jsonb_build_object(
        'status', 'REVOKED',
        'reason', nullif(btrim(p_reason), ''),
        'trust_invites_revoked', v_invites_revoked,
        'pickup_authorizations_revoked', v_pickups_revoked
      ),
      v_tenant
    );
  END IF;

  RETURN jsonb_build_object(
    'student_id', p_student_id,
    'secondary_id', p_secondary_id,
    'revoked', v_authorization_found OR v_invites_revoked > 0 OR v_pickups_revoked > 0,
    'already_revoked', NOT (v_authorization_found OR v_invites_revoked > 0 OR v_pickups_revoked > 0),
    'trust_invites_revoked', v_invites_revoked,
    'pickup_authorizations_revoked', v_pickups_revoked
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.revoke_trust_delegate_authorization(uuid, uuid, text)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.revoke_trust_delegate_authorization(uuid, uuid, text)
  TO authenticated;

CREATE OR REPLACE FUNCTION public.cancel_trust_delegate_invite(
  p_invite_id uuid,
  p_reason text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_actor uuid := auth.uid();
  v_tenant uuid := public.jwt_tenant_id();
  v_invite public.trust_delegate_invitations%rowtype;
BEGIN
  IF v_actor IS NULL OR v_tenant IS NULL THEN
    RAISE EXCEPTION 'AUTH_REQUIRED' USING errcode = '42501';
  END IF;
  IF p_reason IS NOT NULL AND char_length(p_reason) > 500 THEN
    RAISE EXCEPTION 'REVOCATION_REASON_TOO_LONG' USING errcode = '22023';
  END IF;

  SELECT *
  INTO v_invite
  FROM public.trust_delegate_invitations i
  WHERE i.id = p_invite_id
    AND i.tenant_id = v_tenant
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'TRUST_DELEGATE_INVITE_NOT_FOUND' USING errcode = '42501';
  END IF;
  IF NOT public.is_parent_of_student(v_invite.student_id, v_actor) THEN
    RAISE EXCEPTION 'AUTHORITY_ERROR: Point guardian required' USING errcode = '42501';
  END IF;

  IF v_invite.status = 'ACCEPTED' AND v_invite.accepted_by IS NOT NULL THEN
    RETURN public.revoke_trust_delegate_authorization(
      v_invite.student_id,
      v_invite.accepted_by,
      p_reason
    );
  END IF;

  IF v_invite.status <> 'PENDING' THEN
    RETURN jsonb_build_object(
      'invite_id', v_invite.id,
      'status', v_invite.status,
      'revoked', false,
      'already_closed', true
    );
  END IF;

  UPDATE public.trust_delegate_invitations
  SET status = 'REVOKED',
      accepted_by = NULL,
      accepted_at = NULL,
      updated_at = clock_timestamp()
  WHERE id = v_invite.id;

  INSERT INTO public.audit_worm_ledger (
    tenant_id, actor_id, action_type, source_table, source_record_id,
    old_row, new_row, jwt_tenant_id
  ) VALUES (
    v_tenant,
    v_actor,
    'TRUST_DELEGATE_INVITE_REVOKED',
    'trust_delegate_invitations',
    v_invite.id,
    jsonb_build_object('status', v_invite.status),
    jsonb_build_object(
      'status', 'REVOKED',
      'reason', nullif(btrim(p_reason), ''),
      'student_id', v_invite.student_id
    ),
    v_tenant
  );

  RETURN jsonb_build_object(
    'invite_id', v_invite.id,
    'status', 'REVOKED',
    'revoked', true
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.cancel_trust_delegate_invite(uuid, text)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.cancel_trust_delegate_invite(uuid, text)
  TO authenticated;
