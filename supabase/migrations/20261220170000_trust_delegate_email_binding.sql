
ALTER TABLE public.trust_delegate_invitations
  ADD COLUMN IF NOT EXISTS invited_email text;

DO $constraint$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'trust_delegate_invited_email_normalized'
      AND conrelid = 'public.trust_delegate_invitations'::regclass
  ) THEN
    ALTER TABLE public.trust_delegate_invitations
      ADD CONSTRAINT trust_delegate_invited_email_normalized
      CHECK (invited_email IS NULL OR invited_email = lower(btrim(invited_email)));
  END IF;
END;
$constraint$;

CREATE INDEX IF NOT EXISTS trust_delegate_invites_email_pending_idx
  ON public.trust_delegate_invitations (tenant_id, student_id, invited_email)
  WHERE status = 'PENDING' AND invited_email IS NOT NULL;

CREATE OR REPLACE FUNCTION public.create_trust_delegate_invite_for_email(
  p_student_id uuid,
  p_invited_email text,
  p_relationship_label text,
  p_morning_track_allowed boolean DEFAULT true,
  p_afternoon_track_allowed boolean DEFAULT true,
  p_expires_at timestamptz DEFAULT NULL,
  p_client_request_id uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_email text := lower(btrim(coalesce(p_invited_email, '')));
  v_actor uuid := auth.uid();
  v_tenant uuid := public.jwt_tenant_id();
  v_result jsonb;
  v_invite_id uuid;
  v_existing_email text;
BEGIN
  IF v_actor IS NULL OR v_tenant IS NULL THEN
    RAISE EXCEPTION 'AUTH_REQUIRED' USING errcode = '42501';
  END IF;
  IF v_email = '' OR char_length(v_email) > 254
     OR v_email !~ '^[a-z0-9.!#$%&''*+/=?^_`{|}~-]+@[a-z0-9-]+(\.[a-z0-9-]+)+$' THEN
    RAISE EXCEPTION 'VALID_INVITATION_EMAIL_REQUIRED' USING errcode = '22023';
  END IF;

  PERFORM pg_advisory_xact_lock(
    hashtextextended(v_tenant::text || ':' || p_student_id::text || ':' || v_email, 0)
  );

  v_result := public.create_trust_delegate_invite(
    p_student_id,
    p_relationship_label,
    p_morning_track_allowed,
    p_afternoon_track_allowed,
    p_expires_at,
    p_client_request_id
  );

  v_invite_id := nullif(v_result->>'invite_id', '')::uuid;
  IF v_invite_id IS NULL THEN
    RAISE EXCEPTION 'TRUST_INVITE_CREATION_FAILED' USING errcode = 'P0001';
  END IF;

  SELECT invited_email INTO v_existing_email
  FROM public.trust_delegate_invitations
  WHERE id = v_invite_id AND tenant_id = v_tenant
  FOR UPDATE;

  IF v_result->>'idempotent_replay' = 'true' THEN
    IF v_existing_email IS DISTINCT FROM v_email THEN
      RAISE EXCEPTION 'INVITATION_REQUEST_EMAIL_MISMATCH' USING errcode = '23505';
    END IF;
  ELSE
    UPDATE public.trust_delegate_invitations
    SET invited_email = v_email,
        updated_at = clock_timestamp()
    WHERE id = v_invite_id AND tenant_id = v_tenant;
  END IF;

  RETURN v_result || jsonb_build_object(
    'invited_email', v_email,
    'email_bound', true,
    'delivery_mode', 'COPY_INVITE_LINK'
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.create_trust_delegate_invite_for_email(
  uuid,text,text,boolean,boolean,timestamptz,uuid
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_trust_delegate_invite_for_email(
  uuid,text,text,boolean,boolean,timestamptz,uuid
) TO authenticated;

REVOKE ALL ON FUNCTION public.create_trust_delegate_invite(
  uuid,text,boolean,boolean,timestamptz,uuid
) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.accept_trust_delegate_invite(
  p_token text,
  p_first_name text DEFAULT NULL,
  p_last_name text DEFAULT NULL,
  p_phone_number text DEFAULT NULL,
  p_avatar_url text DEFAULT NULL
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
  v_profile public.secondary_authorized_profiles%rowtype;
  v_authorization_id uuid;
  v_first text;
  v_last text;
  v_auth_email text;
  v_email_confirmed_at timestamptz;
  v_existing public.student_secondary_authorizations%rowtype;
BEGIN
  IF v_actor IS NULL OR v_tenant IS NULL THEN
    RAISE EXCEPTION 'AUTH_REQUIRED' USING errcode = '42501';
  END IF;
  IF p_token IS NULL OR char_length(p_token) <> 48 THEN
    RAISE EXCEPTION 'INVALID_OR_EXPIRED_TRUST_DELEGATE_INVITE' USING errcode = '22023';
  END IF;

  SELECT lower(btrim(u.email)), u.email_confirmed_at
  INTO v_auth_email, v_email_confirmed_at
  FROM auth.users u
  WHERE u.id = v_actor;

  IF v_auth_email IS NULL OR v_email_confirmed_at IS NULL THEN
    RAISE EXCEPTION 'CONFIRMED_AUTH_EMAIL_REQUIRED' USING errcode = '42501';
  END IF;

  SELECT * INTO v_invite
  FROM public.trust_delegate_invitations i
  WHERE i.token_hash = extensions.digest(p_token, 'sha256')
  FOR UPDATE;

  IF NOT FOUND OR v_invite.status <> 'PENDING'
     OR v_invite.expires_at <= clock_timestamp()
     OR v_invite.tenant_id IS DISTINCT FROM v_tenant
     OR v_invite.invited_email IS NULL
     OR v_invite.invited_email IS DISTINCT FROM v_auth_email THEN
    RAISE EXCEPTION 'INVITE_EMAIL_MISMATCH_OR_INVALID' USING errcode = '42501';
  END IF;

  IF v_actor = v_invite.invited_by_parent_id
     OR public.is_parent_of_student(v_invite.student_id, v_actor) THEN
    RAISE EXCEPTION 'GUARDIAN_CANNOT_ACCEPT_TRUST_DELEGATE_INVITE' USING errcode = '42501';
  END IF;

  SELECT * INTO v_profile
  FROM public.secondary_authorized_profiles p
  WHERE p.id = v_actor
  FOR UPDATE;

  v_first := coalesce(nullif(btrim(p_first_name), ''), v_profile.first_name);
  v_last := coalesce(nullif(btrim(p_last_name), ''), v_profile.last_name);
  IF v_first IS NULL OR v_last IS NULL
     OR char_length(v_first) > 100 OR char_length(v_last) > 100 THEN
    RAISE EXCEPTION 'TRUST_PROFILE_NAME_REQUIRED' USING errcode = '22023';
  END IF;
  IF p_phone_number IS NOT NULL AND char_length(btrim(p_phone_number)) > 32 THEN
    RAISE EXCEPTION 'TRUST_PROFILE_PHONE_TOO_LONG' USING errcode = '22023';
  END IF;
  IF p_avatar_url IS NOT NULL AND char_length(btrim(p_avatar_url)) > 2048 THEN
    RAISE EXCEPTION 'TRUST_PROFILE_AVATAR_URL_TOO_LONG' USING errcode = '22023';
  END IF;

  SELECT * INTO v_existing
  FROM public.student_secondary_authorizations ssa
  WHERE ssa.student_id = v_invite.student_id
    AND ssa.secondary_id = v_actor
    AND coalesce(ssa.tenant_id, v_tenant) = v_tenant
  FOR UPDATE;

  IF FOUND THEN
    IF v_existing.authorized_by_parent_id IS DISTINCT FROM v_invite.invited_by_parent_id
       OR v_existing.morning_track_allowed IS DISTINCT FROM v_invite.morning_track_allowed
       OR v_existing.afternoon_track_allowed IS DISTINCT FROM v_invite.afternoon_track_allowed THEN
      RAISE EXCEPTION 'TRUST_DELEGATE_ALREADY_HAS_DIFFERENT_AUTHORIZATION' USING errcode = '23505';
    END IF;
    v_authorization_id := v_existing.id;
  ELSE
    INSERT INTO public.student_secondary_authorizations (
      student_id, secondary_id, authorized_by_parent_id, relationship_label,
      morning_track_allowed, afternoon_track_allowed,
      chaperone_approved_status, tenant_id
    ) VALUES (
      v_invite.student_id, v_actor, v_invite.invited_by_parent_id,
      v_invite.relationship_label, v_invite.morning_track_allowed,
      v_invite.afternoon_track_allowed, false, v_tenant
    )
    RETURNING id INTO v_authorization_id;
  END IF;

  INSERT INTO public.secondary_authorized_profiles (
    id, first_name, last_name, phone_number, avatar_url, tenant_id
  ) VALUES (
    v_actor, v_first, v_last, nullif(btrim(p_phone_number), ''),
    nullif(btrim(p_avatar_url), ''), v_tenant
  )
  ON CONFLICT (id) DO UPDATE SET
    first_name = excluded.first_name,
    last_name = excluded.last_name,
    phone_number = coalesce(excluded.phone_number, public.secondary_authorized_profiles.phone_number),
    avatar_url = coalesce(excluded.avatar_url, public.secondary_authorized_profiles.avatar_url),
    tenant_id = excluded.tenant_id;

  UPDATE public.trust_delegate_invitations
  SET status = 'ACCEPTED',
      accepted_by = v_actor,
      accepted_at = clock_timestamp(),
      updated_at = clock_timestamp()
  WHERE id = v_invite.id;

  INSERT INTO public.audit_worm_ledger (
    tenant_id, actor_id, action_type, source_table, source_record_id,
    new_row, jwt_tenant_id
  ) VALUES (
    v_tenant, v_actor, 'TRUST_DELEGATE_INVITE_ACCEPTED',
    'student_secondary_authorizations', v_authorization_id,
    jsonb_build_object(
      'invite_id', v_invite.id,
      'student_id', v_invite.student_id,
      'secondary_id', v_actor,
      'authorized_by_parent_id', v_invite.invited_by_parent_id,
      'invited_email', v_invite.invited_email,
      'relationship_label', v_invite.relationship_label,
      'morning_track_allowed', v_invite.morning_track_allowed,
      'afternoon_track_allowed', v_invite.afternoon_track_allowed,
      'chaperone_approved_status', false,
      'token_logged', false
    ), v_tenant
  );

  RETURN jsonb_build_object(
    'invite_id', v_invite.id,
    'student_id', v_invite.student_id,
    'authorization_id', v_authorization_id,
    'status', 'ACCEPTED',
    'access_surface', 'TRUST',
    'headshot_required', false
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.accept_trust_delegate_invite(text,text,text,text,text)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.accept_trust_delegate_invite(text,text,text,text,text)
  TO authenticated;
