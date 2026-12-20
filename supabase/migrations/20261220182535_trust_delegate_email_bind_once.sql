CREATE OR REPLACE FUNCTION private.validate_trust_delegate_invitation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
BEGIN
  IF TG_OP = 'UPDATE' THEN
    IF ROW(
      NEW.tenant_id, NEW.student_id, NEW.invited_by_parent_id,
      NEW.client_request_id, NEW.relationship_label,
      NEW.morning_track_allowed, NEW.afternoon_track_allowed,
      NEW.chaperone_approved_status, NEW.token_hash, NEW.expires_at,
      NEW.created_at
    ) IS DISTINCT FROM ROW(
      OLD.tenant_id, OLD.student_id, OLD.invited_by_parent_id,
      OLD.client_request_id, OLD.relationship_label,
      OLD.morning_track_allowed, OLD.afternoon_track_allowed,
      OLD.chaperone_approved_status, OLD.token_hash, OLD.expires_at,
      OLD.created_at
    ) THEN
      RAISE EXCEPTION 'TRUST_DELEGATE_INVITE_CORE_FIELDS_IMMUTABLE'
        USING errcode = '23514';
    END IF;

    IF OLD.invited_email IS NOT NULL
       AND NEW.invited_email IS DISTINCT FROM OLD.invited_email THEN
      RAISE EXCEPTION 'TRUST_DELEGATE_INVITE_EMAIL_IMMUTABLE'
        USING errcode = '23514';
    END IF;

    IF OLD.invited_email IS NULL AND NEW.invited_email IS NOT NULL
       AND OLD.status <> 'PENDING' THEN
      RAISE EXCEPTION 'TRUST_DELEGATE_INVITE_EMAIL_CAN_ONLY_BE_BOUND_WHILE_PENDING'
        USING errcode = '23514';
    END IF;

    IF NEW.status IS DISTINCT FROM OLD.status AND NOT (
      (OLD.status = 'PENDING' AND NEW.status IN ('ACCEPTED', 'REVOKED', 'EXPIRED'))
      OR (OLD.status = 'ACCEPTED' AND NEW.status = 'REVOKED')
    ) THEN
      RAISE EXCEPTION 'INVALID_TRUST_DELEGATE_INVITE_TRANSITION: % -> %',
        OLD.status, NEW.status USING errcode = '23514';
    END IF;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.students s
    WHERE s.id = NEW.student_id
      AND s.tenant_id = NEW.tenant_id
      AND s.archived_at IS NULL
  ) THEN
    RAISE EXCEPTION 'TRUST_DELEGATE_STUDENT_TENANT_MISMATCH' USING errcode = '23514';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.student_guardians sg
    WHERE sg.student_id = NEW.student_id
      AND sg.parent_id = NEW.invited_by_parent_id
      AND (sg.tenant_id = NEW.tenant_id OR sg.tenant_id IS NULL)
  ) THEN
    RAISE EXCEPTION 'TRUST_DELEGATE_GUARDIAN_RELATIONSHIP_REQUIRED' USING errcode = '23514';
  END IF;

  NEW.updated_at := clock_timestamp();
  RETURN NEW;
END;
$function$;