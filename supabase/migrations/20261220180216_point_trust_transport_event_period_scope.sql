-- Apply Point's AM/PM delegation flags to Trust transport-change reads.
-- Parent, Pin, driver, and authorized staff visibility is preserved.

CREATE OR REPLACE FUNCTION private.consumer_can_view_transport_change_event_period(
  p_tenant_id uuid,
  p_school_id uuid,
  p_student_id uuid,
  p_driver_staff_id uuid,
  p_service_period text
)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $function$
  SELECT auth.uid() IS NOT NULL
    AND p_tenant_id = public.jwt_tenant_id()
    AND (
      p_driver_staff_id = auth.uid()
      OR (
        p_student_id IS NOT NULL
        AND private.can_view_transport_schedule(
          p_tenant_id,
          p_student_id,
          p_school_id,
          p_service_period
        )
      )
      OR EXISTS (
        SELECT 1
        FROM public.staff_profiles sp
        WHERE sp.id = auth.uid()
          AND coalesce(sp.tenant_id, sp.district_id) = p_tenant_id
          AND sp.is_active
          AND sp.archived_at IS NULL
          AND (
            sp.role IN ('Command', 'Superintendent')
            OR (
              sp.role IN ('Central', 'Principal')
              AND (sp.school_id IS NULL OR sp.school_id = p_school_id)
            )
            OR (
              sp.role = 'Central_Express'
              AND p_student_id IS NULL
              AND private.central_express_can_access_school(
                p_school_id,
                'VIEW_INBOUND'
              )
            )
          )
      )
    );
$function$;

REVOKE ALL ON FUNCTION private.consumer_can_view_transport_change_event_period(
  uuid, uuid, uuid, uuid, text
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION private.consumer_can_view_transport_change_event_period(
  uuid, uuid, uuid, uuid, text
) TO authenticated;

DROP POLICY IF EXISTS transport_change_events_read
  ON public.transport_change_events;

CREATE POLICY transport_change_events_read
  ON public.transport_change_events
  FOR SELECT
  TO authenticated
  USING (
    private.consumer_can_view_transport_change_event_period(
      tenant_id,
      school_id,
      student_id,
      driver_staff_id,
      service_period
    )
  );
