-- DRAFT ONLY — reviewed production schema snapshot 2026-12-04.
-- Target: Orbit Systems Production (aprspmeofvyaftsbnrry).
-- This file is intentionally stored outside supabase/migrations until it has been
-- replayed against a disposable clone and the RPC regression suite passes.
-- DO NOT execute directly in production.
--
-- Scope:
--   1) Restrict transport-fence recording to active same-district Command/Central.
--   2) Make emergency adoption all-or-nothing for the exact requested student set.
--   3) Add a separately governed Central venue safety geofence and Command macro
--      fence authorship / Central verification. Parking geometry remains untouched.
--
-- Important unresolved integration gate:
--   Existing application clients currently call the transport RPC. Confirm client
--   payload compatibility before merging. Existing direct field_trip_venues DML
--   grants also need a coordinated RLS/grant review before any production rollout.

begin;

-- ---------------------------------------------------------------------------
-- 1. Centralized, database-derived staff authorization.
-- ---------------------------------------------------------------------------
create or replace function public.venue_mesh_assert_command_central(p_trip_id uuid)
returns uuid
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
declare
  v_tenant uuid;
  v_district uuid;
  v_role text;
  v_roles text[];
begin
  if auth.uid() is null then
    raise exception 'AUTH_REQUIRED' using errcode = '42501';
  end if;

  select t.tenant_id, t.district_id
    into v_tenant, v_district
  from public.trips t
  where t.id = p_trip_id;

  if not found or v_tenant is null then
    raise exception 'TRIP_NOT_FOUND';
  end if;

  if public.jwt_tenant_id() is distinct from v_tenant then
    raise exception 'TENANT_MISMATCH' using errcode = '42501';
  end if;

  perform public.orbit_require_capability('VENUE_MESH');

  select sp.role, sp.roles
    into v_role, v_roles
  from public.staff_profiles sp
  where sp.id = auth.uid()
    and sp.is_active is true
    and sp.archived_at is null
    and sp.district_id = v_district
    and (sp.tenant_id = v_tenant or sp.tenant_id is null);

  if not found then
    raise exception 'ACTIVE_DISTRICT_STAFF_REQUIRED' using errcode = '42501';
  end if;

  if coalesce(v_role, '') not in ('Command', 'Central')
     and not (coalesce(v_roles, '{}'::text[]) && array['Command','Central']::text[]) then
    raise exception 'COMMAND_OR_CENTRAL_REQUIRED' using errcode = '42501';
  end if;

  return v_tenant;
end;
$$;

revoke all on function public.venue_mesh_assert_command_central(uuid) from public, anon;
grant execute on function public.venue_mesh_assert_command_central(uuid) to authenticated;

-- ---------------------------------------------------------------------------
-- 2. Transport fence event RPC: Command and Central only.
--    Uses the existing parking_area_polygon; no geometry is changed here.
-- ---------------------------------------------------------------------------
create or replace function public.venue_mesh_record_transport_position(
  p_trip_id uuid,
  p_bus_id uuid,
  p_latitude double precision,
  p_longitude double precision,
  p_phase text default 'ARRIVAL',
  p_metadata jsonb default '{}'::jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions, pg_temp
as $$
declare
  v_tenant uuid;
  v_session uuid;
  v_parking geography;
  v_point geography;
  v_inside boolean;
  v_previous_inside boolean;
  v_event text;
begin
  v_tenant := public.venue_mesh_assert_command_central(p_trip_id);
  v_session := public.ensure_venue_mesh_session(p_trip_id);

  if upper(p_phase) not in ('ARRIVAL','DEPARTURE') then
    raise exception 'INVALID_TRANSPORT_FENCE_PHASE';
  end if;
  if p_latitude is null or p_longitude is null
     or p_latitude not between -90 and 90
     or p_longitude not between -180 and 180 then
    raise exception 'INVALID_COORDINATES';
  end if;
  if not exists (
    select 1 from public.buses b
    where b.id = p_bus_id and b.district_id = v_tenant
  ) then
    raise exception 'BUS_NOT_IN_TENANT';
  end if;

  select fv.parking_area_polygon
    into v_parking
  from public.venue_mesh_sessions s
  join public.field_trip_venues fv on fv.id = s.venue_id
  where s.id = v_session and s.tenant_id = v_tenant;

  if v_parking is null then
    raise exception 'ARRIVAL_DEPARTURE_GEOFENCE_NOT_CONFIGURED';
  end if;

  v_point := st_setsrid(st_makepoint(p_longitude,p_latitude),4326)::geography;
  v_inside := st_covers(v_parking::geometry,v_point::geometry);

  select case
           when event_type in ('ARRIVAL_FENCE_ENTER','DEPARTURE_FENCE_ENTER') then true
           else false
         end
    into v_previous_inside
  from public.venue_mesh_transport_fence_events
  where session_id = v_session
    and bus_id = p_bus_id
    and event_type like upper(p_phase)||'_FENCE_%'
  order by recorded_at desc
  limit 1;

  if v_previous_inside is null then v_previous_inside := false; end if;

  if v_inside is distinct from v_previous_inside then
    v_event := upper(p_phase)||'_FENCE_'||case when v_inside then 'ENTER' else 'EXIT' end;

    insert into public.venue_mesh_transport_fence_events
      (tenant_id,session_id,trip_id,bus_id,event_type,location,recorded_by,metadata)
    values
      (v_tenant,v_session,p_trip_id,p_bus_id,v_event,v_point,auth.uid(),coalesce(p_metadata,'{}'::jsonb));

    if v_event = 'ARRIVAL_FENCE_ENTER' then
      update public.venue_mesh_sessions
      set status='ARRIVAL',arrival_fence_entered_at=clock_timestamp(),updated_at=clock_timestamp()
      where id=v_session;
    elsif v_event = 'DEPARTURE_FENCE_EXIT' then
      update public.venue_mesh_sessions
      set status='DEPARTURE',updated_at=clock_timestamp()
      where id=v_session;
    end if;

    insert into public.venue_mesh_audit_events
      (tenant_id,session_id,trip_id,event_type,actor_id,event_data)
    values
      (v_tenant,v_session,p_trip_id,v_event,auth.uid(),
       jsonb_build_object('bus_id',p_bus_id,'latitude',p_latitude,'longitude',p_longitude));
  end if;

  return jsonb_build_object(
    'inside_arrival_departure_fence',v_inside,
    'transition_event',v_event,
    'phase',upper(p_phase)
  );
end;
$$;

revoke all on function public.venue_mesh_record_transport_position(uuid,uuid,double precision,double precision,text,jsonb) from public, anon;
grant execute on function public.venue_mesh_record_transport_position(uuid,uuid,double precision,double precision,text,jsonb) to authenticated;

-- ---------------------------------------------------------------------------
-- 3. Emergency adoption: validate every row before inserting or mutating.
--    Receiver must be a rostered Node, active Co-Node, or trip Satellite.
-- ---------------------------------------------------------------------------
create or replace function public.venue_mesh_begin_emergency_adoption(
  p_trip_id uuid,
  p_failed_actor_id uuid,
  p_receiving_actor_id uuid,
  p_student_ids uuid[]
)
returns uuid
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_tenant uuid;
  v_session uuid;
  v_id uuid;
  v_role text;
  v_h text;
  v_count integer;
  v_distinct_count integer;
begin
  v_tenant := public.venue_mesh_assert_trip_tenant(p_trip_id);

  if p_failed_actor_id is null or p_receiving_actor_id is null
     or p_student_ids is null or cardinality(p_student_ids)=0
     or array_position(p_student_ids,null) is not null then
    raise exception 'INVALID_ADOPTION_INPUT';
  end if;

  select count(*),count(distinct x)
    into v_count,v_distinct_count
  from unnest(p_student_ids) as u(x);
  if v_count <> v_distinct_count then
    raise exception 'DUPLICATE_STUDENT_IDS';
  end if;

  select s.id into v_session
  from public.venue_mesh_sessions s
  where s.trip_id=p_trip_id and s.tenant_id=v_tenant
  for update;
  if v_session is null then raise exception 'VENUE_MESH_SESSION_NOT_FOUND'; end if;

  -- Lock all matching accountability rows and require exact ownership/state.
  perform 1
  from public.venue_mesh_accountability a
  where a.session_id=v_session
    and a.trip_id=p_trip_id
    and a.student_id=any(p_student_ids)
  for update;

  select count(*) into v_count
  from public.venue_mesh_accountability a
  where a.session_id=v_session
    and a.trip_id=p_trip_id
    and a.student_id=any(p_student_ids)
    and a.owner_actor_id=p_failed_actor_id
    and a.ownership_state='ACTIVE';

  if v_count <> cardinality(p_student_ids) then
    raise exception 'ADOPTION_SET_NOT_EXACTLY_OWNED_BY_FAILED_ACTOR';
  end if;

  -- Only actual receiving actors can self-initiate; otherwise caller must
  -- be current trip hierarchy authority or Command/Central/Superintendent.
  v_h := public.transit_hierarchy_for(p_trip_id,auth.uid());
  if auth.uid() <> p_receiving_actor_id
     and coalesce(v_h,'') not in ('primary_lead','co_lead','basic')
     and coalesce(public.get_my_role(),'') not in ('Central','Command','Superintendent') then
    raise exception 'ADOPTION_AUTHORITY_REQUIRED' using errcode='42501';
  end if;

  -- Validate receiving actor against this trip's active mesh assignments.
  if not (
    exists (
      select 1 from public.trip_chaperone_groups g
      where g.trip_id=p_trip_id and g.node_id=p_receiving_actor_id
    )
    or exists (
      select 1 from public.venue_mesh_co_nodes c
      where c.session_id=v_session
        and p_receiving_actor_id in (c.primary_node_id,c.secondary_node_id)
        and c.status in ('ACTIVE','FAILED_OVER')
    )
    or exists (
      select 1 from public.transit_satellite_roster r
      join public.staff_profiles sp on sp.id=r.staff_id
      where r.trip_id=p_trip_id
        and r.tenant_id=v_tenant
        and r.staff_id=p_receiving_actor_id
        and r.hierarchy_role in ('primary_lead','co_lead','basic')
        and sp.is_active is true and sp.archived_at is null
        and sp.district_id=(select district_id from public.trips where id=p_trip_id)
    )
  ) then
    raise exception 'RECEIVING_ACTOR_NOT_IN_ACTIVE_TRIP_MESH' using errcode='42501';
  end if;

  if auth.uid()=p_receiving_actor_id
     and not (
       exists (select 1 from public.trip_chaperone_groups g
               where g.trip_id=p_trip_id and g.node_id=auth.uid())
       or exists (select 1 from public.venue_mesh_co_nodes c
                  where c.session_id=v_session
                    and auth.uid() in (c.primary_node_id,c.secondary_node_id)
                    and c.status in ('ACTIVE','FAILED_OVER'))
       or coalesce(v_h,'') in ('primary_lead','co_lead','basic')
     ) then
    raise exception 'RECEIVING_ACTOR_NOT_IN_MESH' using errcode='42501';
  end if;

  v_role := case
    when public.transit_hierarchy_for(p_trip_id,p_receiving_actor_id)='primary_lead' then 'LEAD_SATELLITE'
    when public.transit_hierarchy_for(p_trip_id,p_receiving_actor_id) in ('co_lead','basic') then 'SATELLITE'
    when exists (select 1 from public.venue_mesh_co_nodes c
                 where c.session_id=v_session and c.secondary_node_id=p_receiving_actor_id
                   and c.status in ('ACTIVE','FAILED_OVER')) then 'NODE'
    else 'NODE'
  end;

  insert into public.venue_mesh_adoptions
    (tenant_id,session_id,trip_id,adoption_type,failed_or_releasing_actor_id,
     receiving_actor_id,receiving_role,student_ids,status,metadata)
  values
    (v_tenant,v_session,p_trip_id,'EMERGENCY',p_failed_actor_id,
     p_receiving_actor_id,v_role,p_student_ids,'PENDING',
     jsonb_build_object('initiated_by',auth.uid()))
  returning id into v_id;

  update public.venue_mesh_accountability
  set ownership_state='PENDING_TRANSFER',
      source='EMERGENCY_ADOPTION',
      updated_at=clock_timestamp()
  where session_id=v_session
    and trip_id=p_trip_id
    and student_id=any(p_student_ids)
    and owner_actor_id=p_failed_actor_id
    and ownership_state='ACTIVE';

  get diagnostics v_count = row_count;
  if v_count <> cardinality(p_student_ids) then
    raise exception 'ADOPTION_UPDATE_COUNT_MISMATCH';
  end if;

  insert into public.venue_mesh_audit_events
    (tenant_id,session_id,trip_id,event_type,actor_id,source_record_id,event_data)
  values
    (v_tenant,v_session,p_trip_id,'EMERGENCY_ADOPTION_STARTED',auth.uid(),v_id,
     jsonb_build_object('failed_actor',p_failed_actor_id,
                        'receiving_actor',p_receiving_actor_id,
                        'students',p_student_ids));

  return v_id;
end;
$$;

revoke all on function public.venue_mesh_begin_emergency_adoption(uuid,uuid,uuid,uuid[]) from public, anon;
grant execute on function public.venue_mesh_begin_emergency_adoption(uuid,uuid,uuid,uuid[]) to authenticated;

-- ---------------------------------------------------------------------------
-- 4. Emergency adoption completion: require every exact row still pending
--    under the failed actor. Preserve physical confirmation + hierarchy
--    authority as two distinct confirmations.
-- ---------------------------------------------------------------------------
create or replace function public.venue_mesh_confirm_emergency_adoption(
  p_adoption_id uuid,
  p_physical_confirmation boolean default true
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  a public.venue_mesh_adoptions%rowtype;
  v_h text;
  v_count integer;
begin
  select * into a
  from public.venue_mesh_adoptions
  where id=p_adoption_id
  for update;
  if not found then raise exception 'ADOPTION_NOT_FOUND'; end if;

  perform public.venue_mesh_assert_trip_tenant(a.trip_id);
  v_h := public.transit_hierarchy_for(a.trip_id,auth.uid());

  if auth.uid()=a.receiving_actor_id
     and a.status='PENDING'
     and p_physical_confirmation is true then
    update public.venue_mesh_adoptions
    set status='PHYSICALLY_CONFIRMED',
        physical_confirmed_by=auth.uid(),
        physical_confirmed_at=clock_timestamp()
    where id=a.id;
    return jsonb_build_object('status','PHYSICALLY_CONFIRMED',
                              'requires_authority_confirmation',true);
  end if;

  if coalesce(v_h,'') not in ('primary_lead','co_lead','basic') then
    raise exception 'SATELLITE_CONFIRMATION_REQUIRED' using errcode='42501';
  end if;
  if a.status not in ('PENDING','PHYSICALLY_CONFIRMED') then
    raise exception 'ADOPTION_NOT_CONFIRMABLE';
  end if;
  if a.receiving_role='NODE' and a.physical_confirmed_at is null then
    raise exception 'RECEIVING_NODE_PHYSICAL_CONFIRMATION_REQUIRED';
  end if;

  perform 1
  from public.venue_mesh_accountability x
  where x.session_id=a.session_id
    and x.trip_id=a.trip_id
    and x.student_id=any(a.student_ids)
  for update;

  select count(*) into v_count
  from public.venue_mesh_accountability x
  where x.session_id=a.session_id
    and x.trip_id=a.trip_id
    and x.student_id=any(a.student_ids)
    and x.owner_actor_id=a.failed_or_releasing_actor_id
    and x.ownership_state='PENDING_TRANSFER';

  if v_count <> cardinality(a.student_ids) then
    raise exception 'ADOPTION_ACCOUNTABILITY_SET_MISMATCH';
  end if;

  update public.venue_mesh_accountability
  set owner_actor_id=a.receiving_actor_id,
      owner_role=a.receiving_role,
      ownership_state='ACTIVE',
      source='EMERGENCY_ADOPTION',
      confirmed_by=auth.uid(),
      effective_at=clock_timestamp(),
      updated_at=clock_timestamp()
  where session_id=a.session_id
    and trip_id=a.trip_id
    and student_id=any(a.student_ids)
    and owner_actor_id=a.failed_or_releasing_actor_id
    and ownership_state='PENDING_TRANSFER';

  get diagnostics v_count = row_count;
  if v_count <> cardinality(a.student_ids) then
    raise exception 'ADOPTION_COMPLETION_COUNT_MISMATCH';
  end if;

  update public.venue_mesh_adoptions
  set status='COMPLETED',
      authority_confirmed_by=auth.uid(),
      authority_confirmed_at=clock_timestamp(),
      completed_at=clock_timestamp()
  where id=a.id;

  insert into public.venue_mesh_audit_events
    (tenant_id,session_id,trip_id,event_type,actor_id,source_record_id,event_data)
  values
    (a.tenant_id,a.session_id,a.trip_id,'EMERGENCY_ADOPTION_COMPLETED',auth.uid(),a.id,
     jsonb_build_object('receiving_actor',a.receiving_actor_id,'students',a.student_ids));

  return jsonb_build_object('status','COMPLETED',
                            'receiving_actor_id',a.receiving_actor_id,
                            'student_ids',a.student_ids);
end;
$$;

revoke all on function public.venue_mesh_confirm_emergency_adoption(uuid,boolean) from public, anon;
grant execute on function public.venue_mesh_confirm_emergency_adoption(uuid,boolean) to authenticated;

-- ---------------------------------------------------------------------------
-- 5. Three distinct geofence responsibilities:
--      macro_geofence_polygon       = Command-authored macro perimeter
--      venue_safety_geofence        = Central-authored participant safety zone
--      parking_area_polygon         = existing bus arrival/departure fence
--    No backfill or reinterpretation of existing polygons is performed.
-- ---------------------------------------------------------------------------
alter table public.field_trip_venues
  add column if not exists venue_safety_geofence extensions.geography(Polygon,4326),
  add column if not exists macro_fence_created_by uuid references auth.users(id),
  add column if not exists macro_fence_created_at timestamptz,
  add column if not exists macro_fence_revision integer not null default 0,
  add column if not exists macro_fence_status text not null default 'NOT_CONFIGURED',
  add column if not exists macro_fence_verified_by uuid references auth.users(id),
  add column if not exists macro_fence_verified_at timestamptz,
  add column if not exists macro_fence_verification_status text not null default 'UNVERIFIED',
  add column if not exists safety_fence_created_by uuid references auth.users(id),
  add column if not exists safety_fence_created_at timestamptz,
  add column if not exists safety_fence_revision integer not null default 0,
  add column if not exists safety_fence_status text not null default 'NOT_CONFIGURED';

alter table public.field_trip_venues
  add constraint field_trip_venues_macro_fence_status_chk
    check (macro_fence_status in ('NOT_CONFIGURED','DRAFT','ACTIVE','RETIRED')),
  add constraint field_trip_venues_macro_fence_verification_chk
    check (macro_fence_verification_status in ('UNVERIFIED','VERIFIED','REJECTED')),
  add constraint field_trip_venues_safety_fence_status_chk
    check (safety_fence_status in ('NOT_CONFIGURED','DRAFT','ACTIVE','RETIRED'));

create table if not exists public.venue_mesh_fence_revisions (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null,
  trip_id uuid not null references public.trips(id) on delete cascade,
  venue_id uuid not null references public.field_trip_venues(id) on delete cascade,
  fence_kind text not null check (fence_kind in ('COMMAND_MACRO','CENTRAL_SAFETY')),
  revision integer not null,
  geometry_geojson jsonb not null,
  authored_by uuid not null references auth.users(id),
  authored_at timestamptz not null default clock_timestamp(),
  verification_status text not null default 'UNVERIFIED'
    check (verification_status in ('UNVERIFIED','VERIFIED','REJECTED','REVIEW_REQUIRED')),
  verified_by uuid references auth.users(id),
  verified_at timestamptz,
  verification_notes text,
  unique (venue_id,fence_kind,revision)
);

alter table public.venue_mesh_fence_revisions enable row level security;
create policy venue_mesh_fence_revisions_tenant_read
  on public.venue_mesh_fence_revisions
  for select to authenticated
  using (
    tenant_id=public.jwt_tenant_id()
    and exists (
      select 1
      from public.trips t
      join public.staff_profiles sp on sp.id=auth.uid()
      where t.id=venue_mesh_fence_revisions.trip_id
        and t.tenant_id=venue_mesh_fence_revisions.tenant_id
        and sp.is_active is true and sp.archived_at is null
        and sp.district_id=t.district_id
        and (sp.tenant_id=t.tenant_id or sp.tenant_id is null)
        and (
          sp.role in ('Command','Central')
          or sp.roles && array['Command','Central']::text[]
        )
    )
  );
revoke all on public.venue_mesh_fence_revisions from anon, authenticated;
grant select on public.venue_mesh_fence_revisions to authenticated;

create table if not exists public.venue_mesh_fence_verification_events (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null,
  trip_id uuid not null references public.trips(id) on delete cascade,
  venue_id uuid not null references public.field_trip_venues(id) on delete cascade,
  fence_kind text not null check (fence_kind in ('COMMAND_MACRO','CENTRAL_SAFETY')),
  revision integer not null,
  decision text not null check (decision in ('VERIFIED','REJECTED','REVIEW_REQUIRED')),
  actor_id uuid not null references auth.users(id),
  notes text,
  created_at timestamptz not null default clock_timestamp()
);
alter table public.venue_mesh_fence_verification_events enable row level security;
create policy venue_mesh_fence_verification_events_tenant_read
  on public.venue_mesh_fence_verification_events
  for select to authenticated
  using (
    tenant_id=public.jwt_tenant_id()
    and exists (
      select 1
      from public.trips t
      join public.staff_profiles sp on sp.id=auth.uid()
      where t.id=venue_mesh_fence_verification_events.trip_id
        and t.tenant_id=venue_mesh_fence_verification_events.tenant_id
        and sp.is_active is true and sp.archived_at is null
        and sp.district_id=t.district_id
        and (sp.tenant_id=t.tenant_id or sp.tenant_id is null)
        and (
          sp.role in ('Command','Central')
          or sp.roles && array['Command','Central']::text[]
        )
    )
  );
revoke all on public.venue_mesh_fence_verification_events from anon,authenticated;
grant select on public.venue_mesh_fence_verification_events to authenticated;

create or replace function public.venue_mesh_deny_fence_revision_mutation()
returns trigger language plpgsql
set search_path=public,pg_temp
as $$
begin
  raise exception 'FENCE_REVISION_IS_APPEND_ONLY' using errcode='42501';
end;
$$;

drop trigger if exists trg_venue_mesh_fence_revision_immutable
  on public.venue_mesh_fence_revisions;
create trigger trg_venue_mesh_fence_revision_immutable
before update or delete on public.venue_mesh_fence_revisions
for each row execute function public.venue_mesh_deny_fence_revision_mutation();

drop trigger if exists trg_venue_mesh_fence_verification_event_immutable
  on public.venue_mesh_fence_verification_events;
create trigger trg_venue_mesh_fence_verification_event_immutable
before update or delete on public.venue_mesh_fence_verification_events
for each row execute function public.venue_mesh_deny_fence_revision_mutation();

-- Command creates/updates the macro perimeter. Central verification is separate.
create or replace function public.venue_mesh_command_set_macro_fence(
  p_trip_id uuid,
  p_geojson jsonb
)
returns jsonb
language plpgsql
security definer
set search_path=public,extensions,pg_temp
as $$
declare
  v_tenant uuid;
  v_venue_id uuid;
  v_geom geometry;
  v_geog geography;
  v_revision integer;
begin
  v_tenant:=public.venue_mesh_assert_command_central(p_trip_id);
  if not exists (
    select 1 from public.staff_profiles sp
    where sp.id=auth.uid() and sp.is_active and sp.archived_at is null
      and sp.district_id=(select district_id from public.trips where id=p_trip_id)
      and (sp.role='Command' or sp.roles @> array['Command']::text[])
  ) then
    raise exception 'COMMAND_ROLE_REQUIRED' using errcode='42501';
  end if;

  select venue_id into v_venue_id
  from public.venue_mesh_sessions
  where trip_id=p_trip_id and tenant_id=v_tenant
  for update;
  if v_venue_id is null then raise exception 'TRIP_VENUE_SESSION_REQUIRED'; end if;

  if p_geojson is null or jsonb_typeof(p_geojson)<>'object'
     or p_geojson->>'type'<>'Polygon' then
    raise exception 'MACRO_FENCE_GEOJSON_POLYGON_REQUIRED';
  end if;
  v_geom:=st_setsrid(st_geomfromgeojson(p_geojson::text),4326);
  if geometrytype(v_geom)<>'POLYGON' or st_isempty(v_geom) or not st_isvalid(v_geom) then
    raise exception 'MACRO_FENCE_MUST_BE_VALID_POLYGON';
  end if;
  if st_npoints(v_geom)<4
     or st_xmin(st_envelope(v_geom)) < -180
     or st_xmax(st_envelope(v_geom)) > 180
     or st_ymin(st_envelope(v_geom)) < -90
     or st_ymax(st_envelope(v_geom)) > 90
     or st_area(v_geom::geography)>100000000 then
    raise exception 'MACRO_FENCE_OUT_OF_BOUNDS';
  end if;
  v_geog:=v_geom::geography;

  update public.field_trip_venues
  set macro_geofence_polygon=v_geog,
      macro_fence_created_by=auth.uid(),
      macro_fence_created_at=clock_timestamp(),
      macro_fence_revision=macro_fence_revision+1,
      macro_fence_status='DRAFT',
      macro_fence_verification_status='UNVERIFIED',
      macro_fence_verified_by=null,
      macro_fence_verified_at=null
  where id=v_venue_id and tenant_id=v_tenant
  returning macro_fence_revision into v_revision;
  if not found then raise exception 'VENUE_NOT_FOUND'; end if;

  insert into public.venue_mesh_fence_revisions
    (tenant_id,trip_id,venue_id,fence_kind,revision,geometry_geojson,authored_by)
  values (v_tenant,p_trip_id,v_venue_id,'COMMAND_MACRO',v_revision,p_geojson,auth.uid());

  insert into public.venue_mesh_audit_events
    (tenant_id,session_id,trip_id,event_type,actor_id,event_data)
  select v_tenant,s.id,p_trip_id,'COMMAND_MACRO_FENCE_CREATED',auth.uid(),
         jsonb_build_object('venue_id',v_venue_id,'revision',v_revision)
  from public.venue_mesh_sessions s where s.trip_id=p_trip_id;

  return jsonb_build_object('venue_id',v_venue_id,'revision',v_revision,'status','DRAFT');
end;
$$;

-- Central verifies/rejects Command's macro fence; no geometry mutation.
create or replace function public.venue_mesh_central_verify_macro_fence(
  p_trip_id uuid,
  p_decision text,
  p_notes text default null
)
returns jsonb
language plpgsql
security definer
set search_path=public,pg_temp
as $$
declare
  v_tenant uuid;
  v_venue_id uuid;
  v_revision integer;
begin
  v_tenant:=public.venue_mesh_assert_command_central(p_trip_id);
  if not exists (
    select 1 from public.staff_profiles sp
    where sp.id=auth.uid() and sp.is_active and sp.archived_at is null
      and sp.district_id=(select district_id from public.trips where id=p_trip_id)
      and (sp.role='Central' or sp.roles @> array['Central']::text[])
  ) then
    raise exception 'CENTRAL_ROLE_REQUIRED' using errcode='42501';
  end if;
  if p_decision is null or p_decision not in ('VERIFIED','REJECTED') then
    raise exception 'INVALID_VERIFICATION_DECISION';
  end if;
  if p_notes is not null and char_length(p_notes)>2000 then
    raise exception 'VERIFICATION_NOTES_TOO_LONG';
  end if;

  select s.venue_id,fv.macro_fence_revision
    into v_venue_id,v_revision
  from public.venue_mesh_sessions s
  join public.field_trip_venues fv on fv.id=s.venue_id
  where s.trip_id=p_trip_id and s.tenant_id=v_tenant
  for update of fv;
  if v_venue_id is null or v_revision=0 then raise exception 'MACRO_FENCE_NOT_CONFIGURED'; end if;

  update public.field_trip_venues
  set macro_fence_verification_status=p_decision,
      macro_fence_verified_by=auth.uid(),
      macro_fence_verified_at=clock_timestamp(),
      macro_fence_status=case when p_decision='VERIFIED' then 'ACTIVE' else 'DRAFT' end
  where id=v_venue_id and tenant_id=v_tenant;

  insert into public.venue_mesh_fence_verification_events
    (tenant_id,trip_id,venue_id,fence_kind,revision,decision,actor_id,notes)
  values (v_tenant,p_trip_id,v_venue_id,'COMMAND_MACRO',v_revision,p_decision,auth.uid(),p_notes);

  insert into public.venue_mesh_audit_events
    (tenant_id,trip_id,event_type,actor_id,event_data)
  values (v_tenant,p_trip_id,'COMMAND_MACRO_FENCE_'||p_decision,auth.uid(),
          jsonb_build_object('venue_id',v_venue_id,'revision',v_revision,'notes',p_notes));

  return jsonb_build_object('venue_id',v_venue_id,'revision',v_revision,'verification_status',p_decision);
end;
$$;

-- Central creates/updates a distinct inner participant safety zone.
create or replace function public.venue_mesh_central_set_safety_fence(
  p_trip_id uuid,
  p_geojson jsonb
)
returns jsonb
language plpgsql
security definer
set search_path=public,extensions,pg_temp
as $$
declare
  v_tenant uuid;
  v_venue_id uuid;
  v_macro geography;
  v_geom geometry;
  v_geog geography;
  v_revision integer;
  v_verification text;
begin
  v_tenant:=public.venue_mesh_assert_command_central(p_trip_id);
  if not exists (
    select 1 from public.staff_profiles sp
    where sp.id=auth.uid() and sp.is_active and sp.archived_at is null
      and sp.district_id=(select district_id from public.trips where id=p_trip_id)
      and (sp.role='Central' or sp.roles @> array['Central']::text[])
  ) then
    raise exception 'CENTRAL_ROLE_REQUIRED' using errcode='42501';
  end if;

  select s.venue_id,fv.macro_geofence_polygon
    into v_venue_id,v_macro
  from public.venue_mesh_sessions s
  join public.field_trip_venues fv on fv.id=s.venue_id
  where s.trip_id=p_trip_id and s.tenant_id=v_tenant
  for update of fv;
  if v_venue_id is null then raise exception 'TRIP_VENUE_SESSION_REQUIRED'; end if;

  if p_geojson is null or jsonb_typeof(p_geojson)<>'object'
     or p_geojson->>'type'<>'Polygon' then
    raise exception 'SAFETY_FENCE_GEOJSON_POLYGON_REQUIRED';
  end if;
  v_geom:=st_setsrid(st_geomfromgeojson(p_geojson::text),4326);
  if geometrytype(v_geom)<>'POLYGON' or st_isempty(v_geom) or not st_isvalid(v_geom) then
    raise exception 'SAFETY_FENCE_MUST_BE_VALID_POLYGON';
  end if;
  if st_npoints(v_geom)<4
     or st_xmin(st_envelope(v_geom)) < -180
     or st_xmax(st_envelope(v_geom)) > 180
     or st_ymin(st_envelope(v_geom)) < -90
     or st_ymax(st_envelope(v_geom)) > 90
     or st_area(v_geom::geography)>10000000 then
    raise exception 'SAFETY_FENCE_OUT_OF_BOUNDS';
  end if;
  v_geog:=v_geom::geography;
  v_verification:=case
    when v_macro is not null and st_covers(v_macro::geometry,v_geom) then 'UNVERIFIED'
    else 'REVIEW_REQUIRED'
  end;

  update public.field_trip_venues
  set venue_safety_geofence=v_geog,
      safety_fence_created_by=auth.uid(),
      safety_fence_created_at=clock_timestamp(),
      safety_fence_revision=safety_fence_revision+1,
      safety_fence_status=case when v_verification='UNVERIFIED' then 'DRAFT' else 'DRAFT' end
  where id=v_venue_id and tenant_id=v_tenant
  returning safety_fence_revision into v_revision;

  insert into public.venue_mesh_fence_revisions
    (tenant_id,trip_id,venue_id,fence_kind,revision,geometry_geojson,
     authored_by,verification_status)
  values
    (v_tenant,p_trip_id,v_venue_id,'CENTRAL_SAFETY',v_revision,p_geojson,
     auth.uid(),v_verification);

  insert into public.venue_mesh_audit_events
    (tenant_id,session_id,trip_id,event_type,actor_id,event_data)
  select v_tenant,s.id,p_trip_id,'CENTRAL_SAFETY_FENCE_CREATED',auth.uid(),
         jsonb_build_object('venue_id',v_venue_id,'revision',v_revision,
                             'containment_status',v_verification)
  from public.venue_mesh_sessions s where s.trip_id=p_trip_id;

  return jsonb_build_object('venue_id',v_venue_id,'revision',v_revision,
                            'status','DRAFT','containment_status',v_verification);
end;
$$;

revoke all on function public.venue_mesh_command_set_macro_fence(uuid,jsonb) from public,anon;
revoke all on function public.venue_mesh_central_verify_macro_fence(uuid,text,text) from public,anon;
revoke all on function public.venue_mesh_central_set_safety_fence(uuid,jsonb) from public,anon;
grant execute on function public.venue_mesh_command_set_macro_fence(uuid,jsonb) to authenticated;
grant execute on function public.venue_mesh_central_verify_macro_fence(uuid,text,text) to authenticated;
grant execute on function public.venue_mesh_central_set_safety_fence(uuid,jsonb) to authenticated;


-- ---------------------------------------------------------------------------
-- 6. Runtime readers honor Central verification. A Command-authored DRAFT macro
--    fence must not drive boundary alarms or arrival confirmation until Central
--    verifies the current revision.
-- ---------------------------------------------------------------------------
create or replace function public.venue_mesh_record_heartbeat(
  p_trip_id uuid,
  p_latitude double precision,
  p_longitude double precision,
  p_accuracy_meters numeric default null,
  p_battery_percent smallint default null,
  p_location_services_enabled boolean default true,
  p_ble_enabled boolean default true,
  p_device_fingerprint text default null,
  p_metadata jsonb default '{}'::jsonb
)
returns jsonb
language plpgsql
security definer
set search_path=public,extensions,pg_temp
as $$
declare
  v_tenant uuid;
  v_session uuid;
  v_role text;
  v_hierarchy text;
  v_poly geography;
  v_point geography;
  v_boundary text:='UNKNOWN';
  v_interval int;
  v_watch int;
  v_dist numeric;
  v_device uuid;
begin
  v_tenant:=public.venue_mesh_assert_trip_tenant(p_trip_id);
  v_session:=public.ensure_venue_mesh_session(p_trip_id);
  v_hierarchy:=public.transit_hierarchy_for(p_trip_id,auth.uid());
  if v_hierarchy='primary_lead' then v_role:='LEAD_SATELLITE';
  elsif v_hierarchy in ('co_lead','basic') then v_role:='SATELLITE';
  elsif exists(
    select 1 from public.venue_mesh_co_nodes c
    where c.session_id=v_session and c.secondary_node_id=auth.uid()
      and c.status in ('ACTIVE','FAILED_OVER')
  ) then v_role:='CO_NODE';
  elsif exists(
    select 1 from public.trip_chaperone_groups g
    where g.trip_id=p_trip_id and g.node_id=auth.uid()
  ) then v_role:='NODE';
  else raise exception 'VENUE_MESH_ACTOR_NOT_AUTHORIZED' using errcode='42501';
  end if;

  if p_latitude is null or p_longitude is null
     or p_latitude not between -90 and 90
     or p_longitude not between -180 and 180 then
    raise exception 'INVALID_HEARTBEAT_COORDINATES';
  end if;

  v_point:=ST_SetSRID(ST_MakePoint(p_longitude,p_latitude),4326)::geography;
  select
    case when fv.macro_fence_status='ACTIVE'
               and fv.macro_fence_verification_status='VERIFIED'
         then fv.macro_geofence_polygon else null end,
    s.normal_gps_interval_seconds,
    s.boundary_gps_interval_seconds,
    s.boundary_watch_meters
  into v_poly,v_interval,v_dist,v_watch
  from public.venue_mesh_sessions s
  left join public.field_trip_venues fv on fv.id=s.venue_id
  where s.id=v_session and s.tenant_id=v_tenant;

  if v_poly is null then
    v_boundary:='UNKNOWN';
  elsif not ST_Covers(v_poly::geometry,v_point::geometry) then
    v_boundary:='OUTSIDE';
    v_interval:=coalesce(v_dist::int,25);
  else
    select ST_Distance(v_point,ST_Boundary(v_poly::geometry)::geography)
      into v_dist;
    if v_dist<=v_watch then
      v_boundary:='BOUNDARY_WATCH';
      select boundary_gps_interval_seconds into v_interval
      from public.venue_mesh_sessions where id=v_session;
    else
      v_boundary:='INTERIOR';
    end if;
  end if;

  insert into public.venue_mesh_devices(
    tenant_id,session_id,trip_id,actor_id,actor_role,device_fingerprint,state,
    location_services_enabled,ble_enabled,last_location,last_accuracy_meters,
    last_heartbeat_at,heartbeat_interval_seconds,boundary_state,battery_percent,metadata
  )
  values(
    v_tenant,v_session,p_trip_id,auth.uid(),v_role,p_device_fingerprint,
    case when p_location_services_enabled then 'ACTIVE' else 'DEGRADED' end,
    p_location_services_enabled,p_ble_enabled,v_point,p_accuracy_meters,
    clock_timestamp(),v_interval,v_boundary,p_battery_percent,coalesce(p_metadata,'{}'::jsonb)
  )
  on conflict(session_id,actor_id) do update set
    actor_role=excluded.actor_role,
    device_fingerprint=coalesce(excluded.device_fingerprint,venue_mesh_devices.device_fingerprint),
    state=excluded.state,
    location_services_enabled=excluded.location_services_enabled,
    ble_enabled=excluded.ble_enabled,
    last_location=excluded.last_location,
    last_accuracy_meters=excluded.last_accuracy_meters,
    last_heartbeat_at=excluded.last_heartbeat_at,
    heartbeat_interval_seconds=excluded.heartbeat_interval_seconds,
    boundary_state=excluded.boundary_state,
    battery_percent=excluded.battery_percent,
    metadata=venue_mesh_devices.metadata||excluded.metadata,
    updated_at=clock_timestamp()
  returning id into v_device;

  if v_boundary='OUTSIDE' and exists(
    select 1 from public.venue_mesh_accountability a
    where a.session_id=v_session and a.owner_actor_id=auth.uid()
      and a.ownership_state='ACTIVE'
  ) then
    insert into public.venue_mesh_incidents(
      tenant_id,session_id,trip_id,incident_type,actor_id,status,severity,
      created_by,last_known_location,metadata
    )
    select v_tenant,v_session,p_trip_id,'UNAUTHORIZED_EXIT',auth.uid(),
      'OPEN','CRITICAL',auth.uid(),v_point,jsonb_build_object('automatic',true)
    where not exists(
      select 1 from public.venue_mesh_incidents i
      where i.session_id=v_session and i.actor_id=auth.uid()
        and i.incident_type='UNAUTHORIZED_EXIT'
        and i.status not in ('RESOLVED','CANCELLED')
    );
  end if;

  return jsonb_build_object(
    'device_id',v_device,'boundary_state',v_boundary,
    'next_interval_seconds',v_interval,'role',v_role
  );
end;
$$;

create or replace function public.satellite_mark_venue_arrival(
  p_trip_id uuid,
  p_latitude double precision default null,
  p_longitude double precision default null
)
returns timestamptz
language plpgsql
security definer
set search_path=public,extensions,pg_temp
as $$
declare
  v_hierarchy text;
  v_polygon geography;
  v_verification text;
  v_time timestamptz:=clock_timestamp();
begin
  v_hierarchy:=public.transit_hierarchy_for(p_trip_id,auth.uid());
  if coalesce(v_hierarchy,'') not in ('primary_lead','co_lead') then
    raise exception 'AUTHORITY_ERROR: Lead or Co-Lead required' using errcode='42501';
  end if;

  select fv.macro_geofence_polygon,fv.macro_fence_verification_status
    into v_polygon,v_verification
  from public.trips t
  join public.field_trip_venues fv on fv.id=t.venue_id
  where t.id=p_trip_id
    and t.tenant_id=public.jwt_tenant_id();

  if not found or v_polygon is null or v_verification is distinct from 'VERIFIED' then
    raise exception 'CENTRAL_VERIFIED_MACRO_FENCE_REQUIRED';
  end if;
  if p_latitude is null or p_longitude is null
     or p_latitude not between -90 and 90
     or p_longitude not between -180 and 180 then
    raise exception 'VENUE_LOCATION_REQUIRED';
  end if;
  if not ST_Covers(
    v_polygon::geometry,
    ST_SetSRID(ST_MakePoint(p_longitude,p_latitude),4326)
  ) then
    raise exception 'OUTSIDE_VENUE_GEOFENCE';
  end if;

  update public.trips
  set venue_arrived_at=coalesce(venue_arrived_at,v_time),
      venue_arrival_marked_by=coalesce(venue_arrival_marked_by,auth.uid()),
      updated_at=clock_timestamp()
  where id=p_trip_id and tenant_id=public.jwt_tenant_id();
  if not found then raise exception 'TRIP_NOT_FOUND'; end if;
  return v_time;
end;
$$;


commit;

-- REQUIRED BEFORE PROMOTION:
-- * Resolve direct authenticated DML grants/policies on field_trip_venues. Do not
--   revoke existing client writes until every current writer is inventoried.
-- * Add macro polygon shape/area guardrails consistent with actual operating
--   geographies; current 100 km2 / 10 km2 thresholds are conservative draft caps.
-- * Test geofence geometry with valid/invalid GeoJSON and dateline edge cases.
-- * Test every RPC as anon, wrong tenant, inactive staff, archived staff,
--   Command, Central, Superintendent, Node, Satellite and unrelated staff.
-- * Confirm receiving Node IDs are auth user IDs in guardian_profiles and that
--   co-node records are active and tenant-consistent; adjust role mapping if
--   Co-Node is expected to receive ownership as CO_NODE rather than NODE.
-- * Add database integration tests for mixed-owner adoption arrays, duplicate
--   IDs, partial/missing rows, stale transfer state, repeat confirmation,
--   physical confirmation, and authority confirmation.
-- * Check pg advisors and inspect every changed function ACL before rollout.
