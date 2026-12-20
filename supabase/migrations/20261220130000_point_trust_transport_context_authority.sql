-- Restore a dedicated, least-privilege Trust roster and close broad consumer
-- access paths that could bypass Point's delegated AM/PM authority.

CREATE OR REPLACE FUNCTION public.get_my_trust_student_authorizations()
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

  SELECT coalesce(
    jsonb_agg(
      jsonb_build_object(
        'student_id', s.id,
        'student_label', coalesce(nullif(btrim(en.full_name), ''), 'Authorized student'),
        'status', 'active',
        'tenant_id', v_tenant,
        'school', sch.school_name,
        'transport_context',
          CASE
            WHEN ssa.morning_track_allowed AND ssa.afternoon_track_allowed
              THEN 'AM and PM'
            WHEN ssa.morning_track_allowed THEN 'AM only'
            WHEN ssa.afternoon_track_allowed THEN 'PM only'
            ELSE 'No transport period'
          END,
        'pickup_window',
          CASE
            WHEN ssa.morning_track_allowed AND ssa.afternoon_track_allowed
              THEN 'AM and PM'
            WHEN ssa.morning_track_allowed THEN 'AM only'
            WHEN ssa.afternoon_track_allowed THEN 'PM only'
            ELSE null
          END,
        'expires_at', NULL,
        'pickup_permitted', EXISTS (
          SELECT 1
          FROM public.curbside_registrations cr
          JOIN public.curbside_authorized_pickups cap
            ON cap.registration_id = cr.id
          WHERE cr.student_id = s.id
            AND cr.tenant_id = v_tenant
            AND cr.status = 'ACTIVE'
            AND cr.valid_from <= current_date
            AND (cr.valid_to IS NULL OR cr.valid_to >= current_date)
            AND cap.tenant_id = v_tenant
            AND cap.auth_user_id = v_actor
            AND cap.is_active
            AND cap.valid_from <= current_date
            AND (cap.valid_to IS NULL OR cap.valid_to >= current_date)
        ),
        'notices', '[]'::jsonb,
        'morning_track_allowed', ssa.morning_track_allowed,
        'afternoon_track_allowed', ssa.afternoon_track_allowed,
        'relationship_label', ssa.relationship_label
      )
      ORDER BY coalesce(nullif(btrim(en.full_name), ''), 'Authorized student')
    ),
    '[]'::jsonb
  )
  INTO v_result
  FROM public.student_secondary_authorizations ssa
  JOIN public.students s
    ON s.id = ssa.student_id
   AND s.tenant_id = v_tenant
   AND s.archived_at IS NULL
  JOIN public.schools sch
    ON sch.id = s.school_id
   AND sch.tenant_id = v_tenant
  LEFT JOIN LATERAL (
    SELECT e.full_name
    FROM public.student_sis_enrollment e
    WHERE e.sis_student_id = s.sis_student_id
      AND e.school_id = s.school_id
      AND e.tenant_id = v_tenant
      AND e.archived_at IS NULL
    ORDER BY e.updated_at DESC
    LIMIT 1
  ) en ON true
  WHERE ssa.secondary_id = v_actor
    AND coalesce(ssa.tenant_id, v_tenant) = v_tenant
    AND (ssa.morning_track_allowed OR ssa.afternoon_track_allowed);

  RETURN v_result;
END;
$function$;

REVOKE ALL ON FUNCTION public.get_my_trust_student_authorizations()
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_my_trust_student_authorizations()
  TO authenticated;

-- The broad consumer context is for Point and Pin only. Trust must use the
-- service-period-filtered caretaker card and must never receive this payload.
CREATE OR REPLACE FUNCTION public.consumer_get_transport_context()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_tenant uuid := public.jwt_tenant_id();
  v_result jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_tenant IS NULL THEN
    RAISE EXCEPTION 'AUTH_REQUIRED' USING errcode = '42501';
  END IF;

  SELECT coalesce(
    jsonb_agg(
      jsonb_strip_nulls(
        jsonb_build_object(
          'access_kind',
            CASE
              WHEN EXISTS (
                SELECT 1 FROM public.student_app_accounts saa0
                WHERE saa0.student_id = s.id
                  AND saa0.user_id = auth.uid()
                  AND saa0.tenant_id = v_tenant
                  AND saa0.status = 'ACTIVE'
              ) THEN 'Pin'
              ELSE 'Point'
            END,
          'student_id', s.id,
          'sis_student_id', s.sis_student_id,
          'current_status', s.current_status,
          'missing_status', s.missing_status,
          'assigned_stop',
            CASE WHEN s.assigned_stop_point IS NULL THEN NULL ELSE
              jsonb_build_object(
                'latitude', public.st_y(s.assigned_stop_point::public.geometry),
                'longitude', public.st_x(s.assigned_stop_point::public.geometry)
              )
            END,
          'route',
            CASE WHEN sra.id IS NULL THEN NULL ELSE
              jsonb_build_object(
                'route_id', r.id,
                'route_number', r.route_number,
                'route_name', r.route_name,
                'service_period', sra.service_period
              )
            END,
          'transport',
            CASE WHEN rta.id IS NULL THEN NULL ELSE
              jsonb_build_object(
                'transport_assignment_id', rta.id,
                'bus_id', b.id,
                'bus_number', b.bus_number,
                'bus_status', b.status,
                'route_status', b.route_status,
                'motion_status', b.motion_status,
                'bus_location',
                  CASE
                    WHEN gps.id IS NOT NULL
                     AND gps.valid_fix IS TRUE
                     AND gps.fix_time >= (clock_timestamp() - interval '2 minutes')
                    THEN jsonb_build_object(
                      'latitude', gps.latitude,
                      'longitude', gps.longitude
                    )
                    ELSE NULL
                  END,
                'gps_fix_time', gps.fix_time,
                'gps_received_at', gps.received_at,
                'gps_provider', gps.provider,
                'gps_freshness',
                  CASE
                    WHEN gps.id IS NULL THEN 'NO GPS'
                    WHEN gps.valid_fix IS NOT TRUE THEN 'INVALID'
                    WHEN gps.fix_time >= (clock_timestamp() - interval '30 seconds') THEN 'LIVE'
                    WHEN gps.fix_time >= (clock_timestamp() - interval '2 minutes') THEN 'DELAYED'
                    ELSE 'STALE'
                  END,
                'location_source',
                  CASE WHEN gps.id IS NULL THEN 'NO GPS' ELSE 'GPS' END,
                'speed_kph', gps.speed_kph,
                'accuracy_m', gps.accuracy_m,
                'trip_id', t.id,
                'trip_code', t.trip_code,
                'trip_status', t.status,
                'handshake_status', h.status,
                'driver_card',
                  CASE WHEN d.id IS NULL THEN NULL ELSE
                    jsonb_build_object(
                      'display_name', d.display_name,
                      'public_driver_code', d.public_driver_code,
                      'photo_ref', d.photo_ref,
                      'organization_name', d.organization_name,
                      'service_start_date', d.service_start_date,
                      'card_status', d.card_status
                    )
                  END
              )
            END
        )
      )
      ORDER BY s.sis_student_id
    ),
    '[]'::jsonb
  )
  INTO v_result
  FROM public.students s
  LEFT JOIN LATERAL (
    SELECT x.*
    FROM public.student_route_assignments x
    WHERE x.student_id = s.id
      AND x.tenant_id = v_tenant
      AND x.status = 'ACTIVE'
      AND x.effective_from <= current_date
      AND (x.effective_until IS NULL OR x.effective_until >= current_date)
    ORDER BY
      CASE x.service_period WHEN 'AM' THEN 0 WHEN 'BOTH' THEN 1 ELSE 2 END,
      x.effective_from DESC,
      x.created_at DESC
    LIMIT 1
  ) sra ON true
  LEFT JOIN public.routes r ON r.id = sra.route_id
  LEFT JOIN LATERAL (
    SELECT x.*
    FROM public.route_transport_assignments x
    WHERE x.route_id = sra.route_id
      AND x.tenant_id = v_tenant
      AND x.status = 'ACTIVE'
      AND x.effective_from <= clock_timestamp()
      AND (x.effective_until IS NULL OR x.effective_until > clock_timestamp())
    ORDER BY x.effective_from DESC, x.created_at DESC
    LIMIT 1
  ) rta ON true
  LEFT JOIN public.buses b ON b.id = rta.bus_id
  LEFT JOIN LATERAL (
    SELECT p.*
    FROM private.orbit_vehicle_positions p
    WHERE p.bus_id = b.id
    ORDER BY p.fix_time DESC, p.received_at DESC
    LIMIT 1
  ) gps ON true
  LEFT JOIN public.trips t ON t.id = rta.trip_id
  LEFT JOIN public.bus_trip_handshakes h
    ON h.trip_id = t.id AND h.bus_id = b.id
  LEFT JOIN public.driver_public_profiles d
    ON d.id = rta.driver_public_profile_id
  WHERE s.tenant_id = v_tenant
    AND s.archived_at IS NULL
    AND (
      EXISTS (
        SELECT 1
        FROM public.student_guardians sg
        WHERE sg.student_id = s.id
          AND sg.parent_id = auth.uid()
          AND (sg.tenant_id = v_tenant OR sg.tenant_id IS NULL)
      )
      OR EXISTS (
        SELECT 1
        FROM public.student_app_accounts saa
        WHERE saa.student_id = s.id
          AND saa.user_id = auth.uid()
          AND saa.tenant_id = v_tenant
          AND saa.status = 'ACTIVE'
      )
    );

  RETURN jsonb_build_object(
    'tenant_id', v_tenant,
    'generated_at', statement_timestamp(),
    'students', v_result
  );
END;
$function$;

-- The general consumer driver-card function has no service-period argument.
-- Trust must use get_caretaker_transport_card(..., 'TRUST') instead.
CREATE OR REPLACE FUNCTION private.consumer_transport_surface(p_student_id uuid)
RETURNS text
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_uid uuid := auth.uid();
  v_tenant uuid := public.jwt_tenant_id();
  v_student_tenant uuid;
BEGIN
  IF v_uid IS NULL OR p_student_id IS NULL OR v_tenant IS NULL THEN
    RETURN NULL;
  END IF;

  SELECT coalesce(s.tenant_id, sch.district_id)
  INTO v_student_tenant
  FROM public.students s
  JOIN public.schools sch ON sch.id = s.school_id
  WHERE s.id = p_student_id
    AND s.archived_at IS NULL;

  IF v_student_tenant IS DISTINCT FROM v_tenant THEN
    RETURN NULL;
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.student_app_accounts saa
    WHERE saa.student_id = p_student_id
      AND saa.user_id = v_uid
      AND saa.tenant_id = v_tenant
      AND saa.status = 'ACTIVE'
  ) THEN
    RETURN 'PIN';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.student_guardians sg
    WHERE sg.student_id = p_student_id
      AND sg.parent_id = v_uid
      AND coalesce(sg.tenant_id, v_tenant) = v_tenant
  ) THEN
    RETURN 'POINT';
  END IF;

  RETURN NULL;
END;
$function$;

-- Consumer applications use scoped RPCs, not direct reads of buses.current_location.
DROP POLICY IF EXISTS buses_read_authorized ON public.buses;

CREATE POLICY buses_read_authorized
  ON public.buses
  FOR SELECT
  TO authenticated
  USING (
    tenant_id = public.jwt_tenant_id()
    AND (
      (
        public.get_my_role() = ANY (
          ARRAY['Command', 'Central', 'Superintendent', 'Crew']::text[]
        )
        AND district_id = public.get_my_district()
      )
      OR (
        public.get_my_role() = ANY (ARRAY['Pilot', 'Halo']::text[])
        AND (
          assigned_pilot_id = auth.uid()
          OR contractor_id = public.get_my_contractor()
        )
      )
      OR private.control_can_view_bus(id)
    )
  );
