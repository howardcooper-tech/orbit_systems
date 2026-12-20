-- Restrict consumer route, route-stop, bus, and route-assignment reads
-- to the same service-period-aware guardian/delegate scope used by schedules.
-- Staging-first migration. Trust cannot read AM/PM routes outside the
-- corresponding Point-issued authorization window.

CREATE OR REPLACE FUNCTION private.consumer_can_view_student_service_period(
  p_student_id uuid,
  p_service_period text
)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $function$
  SELECT EXISTS (
    SELECT 1
    FROM public.students s
    WHERE s.id = p_student_id
      AND s.tenant_id = public.jwt_tenant_id()
      AND s.archived_at IS NULL
      AND private.can_view_transport_schedule(
        s.tenant_id,
        s.id,
        s.school_id,
        p_service_period
      )
  );
$function$;

REVOKE ALL ON FUNCTION private.consumer_can_view_student_service_period(uuid, text)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION private.consumer_can_view_student_service_period(uuid, text)
  TO authenticated;

CREATE OR REPLACE FUNCTION private.consumer_can_view_route(p_route_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $function$
  SELECT EXISTS (
    SELECT 1
    FROM public.student_route_assignments sra
    WHERE sra.route_id = p_route_id
      AND sra.tenant_id = public.jwt_tenant_id()
      AND sra.status = 'ACTIVE'
      AND sra.effective_from <= current_date
      AND (sra.effective_until IS NULL OR sra.effective_until >= current_date)
      AND private.consumer_can_view_student_service_period(
        sra.student_id,
        sra.service_period
      )
  );
$function$;

DROP POLICY IF EXISTS consumer_read_active_route_assignments
  ON public.student_route_assignments;

CREATE POLICY consumer_read_active_route_assignments
  ON public.student_route_assignments
  FOR SELECT
  TO authenticated
  USING (
    tenant_id = public.jwt_tenant_id()
    AND status = 'ACTIVE'
    AND effective_from <= current_date
    AND (effective_until IS NULL OR effective_until >= current_date)
    AND private.consumer_can_view_student_service_period(
      student_id,
      service_period
    )
  );
