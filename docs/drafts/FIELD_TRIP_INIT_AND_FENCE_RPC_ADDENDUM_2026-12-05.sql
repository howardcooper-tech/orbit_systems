-- REVIEW DRAFT ONLY — NOT A PRODUCTION MIGRATION.
-- Addendum to docs/sql-drafts/venue_mesh_authorization_and_fences_2026-12-04.draft.sql
-- Adds: explicit Central read view, complete Central trip-initiation wrapper,
-- batch class/student roster assignment, approved Node/Satellite group creation,
-- and assignment of permissioned manifest students to a chaperone group.
--
-- Apply only after replaying the base draft on a disposable clone and running
-- the full Venue Mesh regression matrix. No production changes are made here.

begin;

-- ---------------------------------------------------------------------------
-- 1) Central read-only governance view through an RPC.
--    Returns macro geometry + creator/revision/verification state and the
--    distinct safety geometry. Does not expose parking geometry or write paths.
-- ---------------------------------------------------------------------------
create or replace function public.venue_mesh_get_fence_governance(p_trip_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path=public,extensions,pg_temp
as $$
declare
  v_tenant uuid;
  v_result jsonb;
begin
  v_tenant:=public.venue_mesh_assert_command_central(p_trip_id);

  select jsonb_build_object(
    'trip_id',p_trip_id,
    'venue_id',fv.id,
    'venue_name',fv.venue_name,
    'macro_fence',jsonb_build_object(
      'geojson',case when fv.macro_geofence_polygon is null then null
        else extensions.ST_AsGeoJSON(fv.macro_geofence_polygon::geometry)::jsonb end,
      'created_by',fv.macro_fence_created_by,
      'created_at',fv.macro_fence_created_at,
      'revision',fv.macro_fence_revision,
      'status',fv.macro_fence_status,
      'verification_status',fv.macro_fence_verification_status,
      'verified_by',fv.macro_fence_verified_by,
      'verified_at',fv.macro_fence_verified_at
    ),
    'venue_safety_fence',jsonb_build_object(
      'geojson',case when fv.venue_safety_geofence is null then null
        else extensions.ST_AsGeoJSON(fv.venue_safety_geofence::geometry)::jsonb end,
      'created_by',fv.safety_fence_created_by,
      'created_at',fv.safety_fence_created_at,
      'revision',fv.safety_fence_revision,
      'status',fv.safety_fence_status
    ),
    'macro_revisions',coalesce((
      select jsonb_agg(jsonb_build_object(
        'revision',r.revision,'authored_by',r.authored_by,
        'authored_at',r.authored_at,'verification_status',r.verification_status,
        'geometry',r.geometry_geojson
      ) order by r.revision desc)
      from public.venue_mesh_fence_revisions r
      where r.trip_id=p_trip_id and r.tenant_id=v_tenant
        and r.fence_kind='COMMAND_MACRO'
    ),'[]'::jsonb),
    'verification_events',coalesce((
      select jsonb_agg(jsonb_build_object(
        'revision',e.revision,'decision',e.decision,'actor_id',e.actor_id,
        'notes',e.notes,'created_at',e.created_at
      ) order by e.created_at desc)
      from public.venue_mesh_fence_verification_events e
      where e.trip_id=p_trip_id and e.tenant_id=v_tenant
        and e.fence_kind='COMMAND_MACRO'
    ),'[]'::jsonb)
  )
  into v_result
  from public.trips t
  join public.field_trip_venues fv on fv.id=t.venue_id
  where t.id=p_trip_id and t.tenant_id=v_tenant
    and fv.tenant_id=v_tenant;

  if v_result is null then raise exception 'TRIP_VENUE_NOT_CONFIGURED'; end if;
  return v_result;
end;
$$;

revoke all on function public.venue_mesh_get_fence_governance(uuid) from public,anon;
grant execute on function public.venue_mesh_get_fence_governance(uuid) to authenticated;

-- ---------------------------------------------------------------------------
-- 2) One-call Central initiation: create the trip and ensure both the
--    operational transit trip and Venue Mesh session exist.
--    Venue is mandatory for field-trip Venue Mesh readiness.
-- ---------------------------------------------------------------------------
create or replace function public.central_initialize_field_trip(
  p_venue_indicator text,
  p_trip_date date,
  p_school_id uuid,
  p_destination text,
  p_lead_satellite_id uuid,
  p_venue_id uuid,
  p_trip_type text default 'Field_Trip'
)
returns jsonb
language plpgsql
security definer
set search_path=public,pg_temp
as $$
declare
  v_trip public.trips%rowtype;
  v_mesh_session uuid;
  v_transit_session uuid;
  v_tenant uuid;
begin
  if auth.uid() is null or public.get_my_role() is distinct from 'Central' then
    raise exception 'CENTRAL_AUTHORITY_REQUIRED' using errcode='42501';
  end if;
  v_tenant:=public.jwt_tenant_id();
  if not exists (
    select 1 from public.staff_profiles sp
    join public.schools sc on sc.id=p_school_id
    where sp.id=auth.uid() and sp.is_active is true and sp.archived_at is null
      and sp.district_id=sc.district_id
      and (sp.tenant_id=v_tenant or sp.tenant_id is null)
      and (sp.role='Central' or sp.roles @> array['Central']::text[])
      and sc.tenant_id=v_tenant
  ) then raise exception 'ACTIVE_CENTRAL_SCHOOL_AUTHORITY_REQUIRED' using errcode='42501'; end if;

  if p_venue_id is null then raise exception 'FIELD_TRIP_VENUE_REQUIRED'; end if;
  if not exists (
    select 1 from public.field_trip_venues fv
    where fv.id=p_venue_id and fv.tenant_id=v_tenant
  ) then raise exception 'VENUE_NOT_IN_TENANT' using errcode='42501'; end if;

  -- Reuse the existing, established trip-code, school, lead and trip-type checks.
  v_trip:=public.central_create_field_trip(
    p_venue_indicator,p_trip_date,p_school_id,p_destination,
    p_lead_satellite_id,p_venue_id,p_trip_type
  );

  -- Existing creation establishes the transit trip/Lead Satellite roster.
  v_transit_session:=public.ensure_field_trip_session(v_trip.id);
  -- Ensure tenant/capability authorization, but do NOT call
  -- ensure_venue_mesh_session(): that existing helper changes status to ACTIVE.
  -- Initiation creates/retains PLANNED; operational heartbeat/arrival activates.
  perform public.venue_mesh_assert_trip_tenant(v_trip.id);
  insert into public.venue_mesh_sessions
    (tenant_id,trip_id,venue_id,status,created_by)
  values
    (v_tenant,v_trip.id,p_venue_id,'PLANNED',auth.uid())
  on conflict (trip_id) do update
    set venue_id=excluded.venue_id,
        tenant_id=excluded.tenant_id,
        updated_at=clock_timestamp()
  returning id into v_mesh_session;

  return jsonb_build_object(
    'trip_id',v_trip.id,
    'trip_code',v_trip.trip_code,
    'trip_status',v_trip.status,
    'trip_date',v_trip.trip_date,
    'venue_id',v_trip.venue_id,
    'transit_trip_id',v_transit_session,
    'venue_mesh_session_id',v_mesh_session,
    'next_step','ASSIGN_CLASSES_AND_STUDENTS'
  );
end;
$$;

revoke all on function public.central_initialize_field_trip(text,date,uuid,text,uuid,uuid,text) from public,anon;
grant execute on function public.central_initialize_field_trip(text,date,uuid,text,uuid,uuid,text) to authenticated;

-- ---------------------------------------------------------------------------
-- 3) Batch class/student roster creation.
--    p_classes is an array of objects:
--    [{"teacher_id":"uuid","class_label":"Grade 5A",
--      "student_ids":["uuid",...],"chaperone_capacity":4}]
--    Delegates each class to the existing central_assign_field_trip_class,
--    retaining its school/tenant/student validation and invitation triggers.
--    Parent consent remains separate; only Point permission creates trip_manifest.
-- ---------------------------------------------------------------------------
create or replace function public.central_assign_field_trip_roster(
  p_trip_id uuid,
  p_classes jsonb
)
returns jsonb
language plpgsql
security definer
set search_path=public,pg_temp
as $$
declare
  v_trip public.trips%rowtype;
  v_class jsonb;
  v_teacher uuid;
  v_label text;
  v_students uuid[];
  v_capacity integer;
  v_assignment uuid;
  v_assignments jsonb:='[]'::jsonb;
  v_seen uuid[]:='{}'::uuid[];
  v_student uuid;
  v_count integer:=0;
begin
  if auth.uid() is null or public.get_my_role() is distinct from 'Central' then
    raise exception 'CENTRAL_AUTHORITY_REQUIRED' using errcode='42501';
  end if;
  select * into v_trip from public.trips
  where id=p_trip_id and tenant_id=public.jwt_tenant_id()
  for update;
  if not found then raise exception 'TRIP_NOT_FOUND'; end if;
  if v_trip.trip_type not in ('Field_Trip','Athletics','Special_Event') then
    raise exception 'NOT_FIELD_TRIP';
  end if;
  perform public.venue_mesh_assert_command_central(p_trip_id);
  if jsonb_typeof(p_classes)<>'array' or jsonb_array_length(p_classes)=0 then
    raise exception 'NONEMPTY_CLASS_ARRAY_REQUIRED';
  end if;

  for v_class in select value from jsonb_array_elements(p_classes)
  loop
    if jsonb_typeof(v_class)<>'object'
       or jsonb_typeof(v_class->'student_ids')<>'array'
       or jsonb_array_length(v_class->'student_ids')=0 then
      raise exception 'INVALID_CLASS_ROSTER_SHAPE';
    end if;

    v_teacher:=(v_class->>'teacher_id')::uuid;
    v_label:=nullif(trim(v_class->>'class_label'),'');
    v_capacity:=case when v_class ? 'chaperone_capacity'
      then (v_class->>'chaperone_capacity')::integer else null end;
    if v_teacher is null or v_label is null then
      raise exception 'TEACHER_AND_CLASS_LABEL_REQUIRED';
    end if;

    select array_agg(x::uuid) into v_students
    from jsonb_array_elements_text(v_class->'student_ids') x;
    if cardinality(v_students)<>(
      select count(distinct x) from unnest(v_students) x
    ) then raise exception 'DUPLICATE_STUDENT_IN_CLASS'; end if;

    foreach v_student in array v_students loop
      if v_student=any(v_seen) then
        raise exception 'STUDENT_ASSIGNED_TO_MULTIPLE_CLASSES';
      end if;
      v_seen:=array_append(v_seen,v_student);
    end loop;

    v_assignment:=public.central_assign_field_trip_class(
      p_trip_id,v_teacher,v_label,v_students,v_capacity
    );
    v_assignments:=v_assignments||jsonb_build_array(jsonb_build_object(
      'teacher_assignment_id',v_assignment,
      'teacher_id',v_teacher,
      'class_label',v_label,
      'invited_student_count',cardinality(v_students)
    ));
    v_count:=v_count+cardinality(v_students);
  end loop;

  return jsonb_build_object(
    'trip_id',p_trip_id,
    'class_assignments',v_assignments,
    'invited_student_count',v_count,
    'manifest_policy','PARENT_PERMISSION_REQUIRED',
    'next_step','REVIEW_CHAPERONE_APPLICATIONS_AND_BUILD_GROUPS'
  );
end;
$$;

revoke all on function public.central_assign_field_trip_roster(uuid,jsonb) from public,anon;
grant execute on function public.central_assign_field_trip_roster(uuid,jsonb) to authenticated;

-- ---------------------------------------------------------------------------
-- 4) Central creates a Node/Satellite chaperone group only after the parent
--    has verified-Node status and an APPROVED application for this trip.
--    Satellite must already be on the trip's transit_satellite_roster.
-- ---------------------------------------------------------------------------
create or replace function public.central_create_trip_chaperone_group(
  p_trip_id uuid,
  p_node_id uuid,
  p_satellite_id uuid
)
returns uuid
language plpgsql
security definer
set search_path=public,pg_temp
as $$
declare
  v_tenant uuid;
  v_district uuid;
  v_group uuid;
begin
  if auth.uid() is null or public.get_my_role() is distinct from 'Central' then
    raise exception 'CENTRAL_AUTHORITY_REQUIRED' using errcode='42501';
  end if;
  select t.tenant_id,t.district_id into v_tenant,v_district
  from public.trips t where t.id=p_trip_id and t.tenant_id=public.jwt_tenant_id()
  for update;
  if not found then raise exception 'TRIP_NOT_FOUND'; end if;
  perform public.venue_mesh_assert_command_central(p_trip_id);

  if not exists (
    select 1
    from public.guardian_profiles gp
    join public.parents pa on pa.id=gp.id
    where gp.id=p_node_id
      and (gp.tenant_id=v_tenant or gp.tenant_id is null)
      and pa.is_verified_node is true
      and pa.archived_at is null
  ) then raise exception 'VERIFIED_NODE_REQUIRED' using errcode='42501'; end if;

  if not exists (
    select 1 from public.field_trip_chaperone_applications a
    where a.trip_id=p_trip_id and a.tenant_id=v_tenant
      and a.parent_id=p_node_id and a.application_status='APPROVED'
  ) then raise exception 'APPROVED_TRIP_CHAPERONE_APPLICATION_REQUIRED'; end if;

  if not exists (
    select 1 from public.transit_satellite_roster r
    join public.staff_profiles sp on sp.id=r.staff_id
    where r.trip_id=p_trip_id and r.tenant_id=v_tenant
      and r.staff_id=p_satellite_id
      and sp.is_active is true and sp.archived_at is null
      and sp.district_id=v_district
  ) then raise exception 'ASSIGNED_TRIP_SATELLITE_REQUIRED'; end if;

  -- One Node can only own one group on this trip; retries return/update it.
  select g.id into v_group from public.trip_chaperone_groups g
  where g.trip_id=p_trip_id and g.node_id=p_node_id
  order by g.created_at limit 1 for update;

  if v_group is null then
    insert into public.trip_chaperone_groups
      (trip_id,node_id,satellite_id,tenant_id)
    values
      (p_trip_id,p_node_id,p_satellite_id,v_tenant)
    returning id into v_group;
  else
    update public.trip_chaperone_groups
    set satellite_id=p_satellite_id
    where id=v_group;
  end if;

  return v_group;
end;
$$;

revoke all on function public.central_create_trip_chaperone_group(uuid,uuid,uuid) from public,anon;
grant execute on function public.central_create_trip_chaperone_group(uuid,uuid,uuid) to authenticated;

-- Command links the approved group to buses only after the normal bus-trip
-- handshake exists. This keeps fleet assignment authority with Command.
create or replace function public.command_assign_trip_group_buses(
  p_trip_id uuid,
  p_group_id uuid,
  p_outbound_bus_id uuid,
  p_return_bus_id uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path=public,pg_temp
as $$
declare
  v_tenant uuid;
  v_district uuid;
begin
  if auth.uid() is null or public.get_my_role() is distinct from 'Command' then
    raise exception 'COMMAND_AUTHORITY_REQUIRED' using errcode='42501';
  end if;
  select t.tenant_id,t.district_id into v_tenant,v_district
  from public.trips t where t.id=p_trip_id and t.tenant_id=public.jwt_tenant_id()
  for update;
  if not found then raise exception 'TRIP_NOT_FOUND'; end if;
  perform public.venue_mesh_assert_command_central(p_trip_id);
  if not exists (
    select 1 from public.staff_profiles sp
    where sp.id=auth.uid() and sp.is_active is true and sp.archived_at is null
      and sp.district_id=v_district
      and (sp.tenant_id=v_tenant or sp.tenant_id is null)
      and (sp.role='Command' or sp.roles @> array['Command']::text[])
  ) then raise exception 'ACTIVE_COMMAND_STAFF_REQUIRED' using errcode='42501'; end if;

  if not exists (
    select 1 from public.trip_chaperone_groups g
    where g.id=p_group_id and g.trip_id=p_trip_id and g.tenant_id=v_tenant
  ) then raise exception 'TRIP_CHAPERONE_GROUP_NOT_FOUND'; end if;

  if not exists (
    select 1 from public.bus_trip_handshakes h
    where h.trip_id=p_trip_id and h.bus_id=p_outbound_bus_id
      and h.tenant_id=v_tenant
  ) then raise exception 'OUTBOUND_BUS_HANDSHAKE_REQUIRED'; end if;

  if p_return_bus_id is not null and not exists (
    select 1 from public.bus_trip_handshakes h
    where h.trip_id=p_trip_id and h.bus_id=p_return_bus_id
      and h.tenant_id=v_tenant
  ) then raise exception 'RETURN_BUS_HANDSHAKE_REQUIRED'; end if;

  update public.trip_chaperone_groups
  set outbound_bus_id=p_outbound_bus_id,
      return_bus_id=p_return_bus_id
  where id=p_group_id and trip_id=p_trip_id and tenant_id=v_tenant;

  return jsonb_build_object(
    'trip_id',p_trip_id,'group_id',p_group_id,
    'outbound_bus_id',p_outbound_bus_id,
    'return_bus_id',p_return_bus_id
  );
end;
$$;

revoke all on function public.command_assign_trip_group_buses(uuid,uuid,uuid,uuid) from public,anon;
grant execute on function public.command_assign_trip_group_buses(uuid,uuid,uuid,uuid) to authenticated;

-- ---------------------------------------------------------------------------
-- 5) Assign only permissioned manifest students to a trip's Node/Satellite
--    group. Invited-but-not-consented students are not yet on trip_manifest.
-- ---------------------------------------------------------------------------
create or replace function public.central_assign_trip_manifest_group(
  p_trip_id uuid,
  p_group_id uuid,
  p_student_ids uuid[]
)
returns jsonb
language plpgsql
security definer
set search_path=public,pg_temp
as $$
declare
  v_tenant uuid;
  v_count integer;
begin
  if auth.uid() is null or public.get_my_role() is distinct from 'Central' then
    raise exception 'CENTRAL_AUTHORITY_REQUIRED' using errcode='42501';
  end if;
  select t.tenant_id into v_tenant
  from public.trips t where t.id=p_trip_id and t.tenant_id=public.jwt_tenant_id()
  for update;
  if not found then raise exception 'TRIP_NOT_FOUND'; end if;
  perform public.venue_mesh_assert_command_central(p_trip_id);

  if p_student_ids is null or cardinality(p_student_ids)=0
     or array_position(p_student_ids,null) is not null then
    raise exception 'NONEMPTY_STUDENT_SET_REQUIRED';
  end if;
  if cardinality(p_student_ids)<>(select count(distinct x) from unnest(p_student_ids) x) then
    raise exception 'DUPLICATE_STUDENT_IDS';
  end if;
  if not exists (
    select 1 from public.trip_chaperone_groups g
    where g.id=p_group_id and g.trip_id=p_trip_id and g.tenant_id=v_tenant
      and g.node_id is not null and g.satellite_id is not null
  ) then raise exception 'TRIP_CHAPERONE_GROUP_NOT_READY'; end if;

  perform 1 from public.trip_manifest m
  join public.field_trip_permissions fp
    on fp.trip_id=m.trip_id and fp.student_id=m.student_id
   and fp.tenant_id=v_tenant and fp.permission_status='RECEIVED'
  where m.trip_id=p_trip_id and m.student_id=any(p_student_ids)
  for update of m;
  get diagnostics v_count=row_count;
  if v_count<>cardinality(p_student_ids) then
    raise exception 'ALL_STUDENTS_MUST_HAVE_PARENT_PERMISSION_AND_MANIFEST_ROWS';
  end if;

  update public.trip_manifest
  set assigned_group_id=p_group_id,
      group_assigned_by=auth.uid(),
      group_assigned_at=clock_timestamp(),
      updated_at=clock_timestamp()
  where trip_id=p_trip_id and student_id=any(p_student_ids);
  get diagnostics v_count=row_count;
  if v_count<>cardinality(p_student_ids) then
    raise exception 'MANIFEST_GROUP_ASSIGNMENT_COUNT_MISMATCH';
  end if;

  return jsonb_build_object(
    'trip_id',p_trip_id,
    'group_id',p_group_id,
    'assigned_student_count',v_count,
    'assigned_by',auth.uid()
  );
end;
$$;

revoke all on function public.central_assign_trip_manifest_group(uuid,uuid,uuid[]) from public,anon;
grant execute on function public.central_assign_trip_manifest_group(uuid,uuid,uuid[]) to authenticated;

commit;

-- RELEASE GATES:
-- * Replay base fence draft + this addendum on a disposable clone.
-- * Validate that VENUE_MESH capability is granted to Central for the init RPC.
-- * Validate guardian_profiles/parents tenant semantics and approved Node clearance.
-- * Test concurrent retries for group creation and manifest assignment.
-- * Test parent permission flow creates trip_manifest and invitation status remains
--   INVITED until the guardian submits; no invitation alone creates a manifest row.
-- * Inventory all existing direct field_trip_venues writers before revoking DML.
-- * Keep production unchanged until app call sites adopt these RPCs and all tests pass.
