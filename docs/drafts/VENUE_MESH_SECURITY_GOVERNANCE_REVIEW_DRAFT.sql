-- REVIEW DRAFT ONLY — DO NOT APPLY TO PRODUCTION
-- Project: aprspmeofvyaftsbnrry (Orbit Systems Production)
-- Purpose: Venue Mesh authorization hardening + distinct Command/Central fence governance.
-- This file is a review artifact, not a timestamped Supabase migration. Generate the
-- actual migration with the Supabase CLI after this SQL is reviewed and tested locally.
--
-- Preconditions still requiring test-fixture validation:
-- 1) Verify all active staff rows have tenant_id (or district_id fallback) consistent
--    with trips.tenant_id and trips.district_id.
-- 2) Confirm PostGIS geography casts/operators on production's extensions schema.
-- 3) Confirm existing app callers use these exact RPC signatures and handle new errors.
-- 4) Exercise every allow/deny case with synthetic identities before deployment.

begin;

-- ---------------------------------------------------------------------------
-- A. Preserve the existing parking fence and macro fence. Add a THIRD,
--    separate on-site safety zone, plus explicit governance metadata.
-- ---------------------------------------------------------------------------
alter table public.field_trip_venues
  add column if not exists venue_safety_geofence_polygon extensions.geography,
  add column if not exists macro_geofence_revision integer not null default 0,
  add column if not exists macro_geofence_authored_by uuid,
  add column if not exists macro_geofence_authored_at timestamptz,
  add column if not exists macro_geofence_verification_status text not null default 'NOT_SUBMITTED',
  add column if not exists macro_geofence_verified_by uuid,
  add column if not exists macro_geofence_verified_at timestamptz,
  add column if not exists venue_safety_geofence_revision integer not null default 0,
  add column if not exists venue_safety_geofence_authored_by uuid,
  add column if not exists venue_safety_geofence_authored_at timestamptz,
  add column if not exists venue_safety_geofence_status text not null default 'NOT_CONFIGURED';

alter table public.field_trip_venues
  add constraint field_trip_venues_macro_verification_status_check
  check (macro_geofence_verification_status in
    ('NOT_SUBMITTED','PENDING_VERIFICATION','VERIFIED','REJECTED')) not valid;

alter table public.field_trip_venues
  add constraint field_trip_venues_safety_status_check
  check (venue_safety_geofence_status in
    ('NOT_CONFIGURED','PENDING_REVIEW','ACTIVE','REJECTED')) not valid;

-- Append-only history of geometry revisions. Existing venue_mesh_audit_events
-- remains the event ledger; this table preserves the actual geometry snapshot.
create table if not exists public.venue_mesh_fence_revisions (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null,
  venue_id uuid not null references public.field_trip_venues(id) on delete cascade,
  trip_id uuid not null references public.trips(id) on delete cascade,
  fence_type text not null check (fence_type in ('MACRO','VENUE_SAFETY')),
  revision integer not null check (revision > 0),
  action text not null check (action in ('CREATED','REVISED','VERIFIED','REJECTED')),
  polygon extensions.geography not null,
  actor_id uuid not null,
  created_at timestamptz not null default clock_timestamp(),
  metadata jsonb not null default '{}'::jsonb,
  unique (venue_id, fence_type, revision, action)
);

alter table public.venue_mesh_fence_revisions enable row level security;
drop policy if exists venue_mesh_fence_revisions_tenant_read
  on public.venue_mesh_fence_revisions;
create policy venue_mesh_fence_revisions_tenant_read
  on public.venue_mesh_fence_revisions
  for select to authenticated
  using (tenant_id = public.jwt_tenant_id());

revoke all on public.venue_mesh_fence_revisions from anon, authenticated;
grant select on public.venue_mesh_fence_revisions to authenticated;

create or replace function public.deny_venue_mesh_fence_revision_mutation()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
begin
  raise exception 'VENUE_MESH_FENCE_HISTORY_IMMUTABLE';
end;
$$;

drop trigger if exists trg_deny_venue_mesh_fence_revision_mutation
  on public.venue_mesh_fence_revisions;
create trigger trg_deny_venue_mesh_fence_revision_mutation
before update or delete on public.venue_mesh_fence_revisions
for each row execute function public.deny_venue_mesh_fence_revision_mutation();

-- IMPORTANT DEPLOYMENT GATE: before applying these REVOKEs, search every
-- web/mobile/server caller for direct INSERT/UPDATE/DELETE on field_trip_venues.
-- Migrate each legitimate write to a role-scoped RPC first. This repo-wide
-- writer audit has NOT yet been completed; therefore this section is not approved
-- for deployment in its current form.
-- Authenticated users keep tenant-scoped SELECT only. All writes go through
-- narrowly authorized SECURITY DEFINER RPCs below.
revoke insert, update, delete, truncate on public.field_trip_venues
  from anon, authenticated;

-- ---------------------------------------------------------------------------
-- B. Command/Central transport-fence event authorization.
--    The bus/tenant/phase/geofence transition behavior is preserved.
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
as $function$
declare
  v_tenant uuid;
  v_district uuid;
  v_session uuid;
  v_parking extensions.geography;
  v_point extensions.geography;
  v_inside boolean;
  v_previous_inside boolean;
  v_event text;
begin
  v_tenant := public.venue_mesh_assert_trip_tenant(p_trip_id);

  select t.district_id into v_district
  from public.trips t where t.id = p_trip_id;

  if auth.uid() is null or not exists (
    select 1
    from public.staff_profiles sp
    where sp.id = auth.uid()
      and sp.is_active is true
      and sp.archived_at is null
      and coalesce(sp.tenant_id, sp.district_id) = v_tenant
      and sp.district_id = v_district
      and (sp.role in ('Command','Central')
           or sp.roles && array['Command','Central']::text[])
  ) then
    raise exception 'COMMAND_OR_CENTRAL_STAFF_REQUIRED'
      using errcode = '42501';
  end if;

  v_session := public.ensure_venue_mesh_session(p_trip_id);

  if upper(p_phase) not in ('ARRIVAL','DEPARTURE') then
    raise exception 'INVALID_TRANSPORT_FENCE_PHASE';
  end if;

  if p_latitude is null or p_longitude is null
     or p_latitude not between -90 and 90
     or p_longitude not between -180 and 180 then
    raise exception 'INVALID_TRANSPORT_COORDINATES';
  end if;

  if not exists (
    select 1 from public.buses b
    where b.id = p_bus_id and b.district_id = v_tenant
  ) then
    raise exception 'BUS_NOT_IN_TENANT';
  end if;

  select fv.parking_area_polygon into v_parking
  from public.venue_mesh_sessions s
  join public.field_trip_venues fv on fv.id = s.venue_id
  where s.id = v_session;

  if v_parking is null then
    raise exception 'ARRIVAL_DEPARTURE_GEOFENCE_NOT_CONFIGURED';
  end if;

  v_point := extensions.ST_SetSRID(
    extensions.ST_MakePoint(p_longitude, p_latitude), 4326
  )::extensions.geography;
  v_inside := extensions.ST_Covers(v_parking::geometry, v_point::geometry);

  select case
    when event_type in ('ARRIVAL_FENCE_ENTER','DEPARTURE_FENCE_ENTER') then true
    else false
  end into v_previous_inside
  from public.venue_mesh_transport_fence_events
  where session_id = v_session
    and bus_id = p_bus_id
    and event_type like upper(p_phase) || '_FENCE_%'
  order by recorded_at desc
  limit 1;

  if v_previous_inside is null then v_previous_inside := false; end if;

  if v_inside is distinct from v_previous_inside then
    v_event := upper(p_phase) || '_FENCE_' ||
      case when v_inside then 'ENTER' else 'EXIT' end;

    insert into public.venue_mesh_transport_fence_events
      (tenant_id,session_id,trip_id,bus_id,event_type,location,recorded_by,metadata)
    values
      (v_tenant,v_session,p_trip_id,p_bus_id,v_event,v_point,auth.uid(),
       coalesce(p_metadata,'{}'::jsonb));

    if v_event = 'ARRIVAL_FENCE_ENTER' then
      update public.venue_mesh_sessions
      set status='ARRIVAL', arrival_fence_entered_at=clock_timestamp(),
          updated_at=clock_timestamp()
      where id=v_session;
    elsif v_event = 'DEPARTURE_FENCE_EXIT' then
      update public.venue_mesh_sessions
      set status='DEPARTURE', updated_at=clock_timestamp()
      where id=v_session;
    end if;

    insert into public.venue_mesh_audit_events
      (tenant_id,session_id,trip_id,event_type,actor_id,event_data)
    values
      (v_tenant,v_session,p_trip_id,v_event,auth.uid(),
       jsonb_build_object('bus_id',p_bus_id,
                          'latitude',p_latitude,
                          'longitude',p_longitude));
  end if;

  return jsonb_build_object(
    'inside_arrival_departure_fence',v_inside,
    'transition_event',v_event,
    'phase',upper(p_phase)
  );
end;
$function$;

-- ---------------------------------------------------------------------------
-- C. Emergency adoption: validate the complete set and receiver before
--    writing ANY rows. Every selected row must be owned by failed actor.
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
as $function$
declare
  v_tenant uuid;
  v_session uuid;
  v_id uuid;
  v_role text;
  v_h text;
  v_receiver_h text;
  v_count integer;
begin
  v_tenant := public.venue_mesh_assert_trip_tenant(p_trip_id);
  v_session := public.ensure_venue_mesh_session(p_trip_id);

  if p_failed_actor_id is null or p_receiving_actor_id is null
     or p_student_ids is null or cardinality(p_student_ids) = 0
     or array_position(p_student_ids, null) is not null then
    raise exception 'INVALID_EMERGENCY_ADOPTION_INPUT';
  end if;

  if cardinality(p_student_ids) <>
     (select count(distinct x) from unnest(p_student_ids) x) then
    raise exception 'DUPLICATE_STUDENT_IDS';
  end if;

  v_h := public.transit_hierarchy_for(p_trip_id, auth.uid());
  if auth.uid() <> p_receiving_actor_id
     and coalesce(v_h,'') not in ('primary_lead','co_lead','basic')
     and coalesce(public.get_my_role(),'') not in ('Central','Command','Superintendent') then
    raise exception 'ADOPTION_AUTHORITY_REQUIRED' using errcode='42501';
  end if;

  v_receiver_h := public.transit_hierarchy_for(p_trip_id,p_receiving_actor_id);

  -- Receiver must be a currently assigned Node, active Co-Node, or an
  -- assigned Satellite/Lead Satellite on this exact trip/session.
  if not (
    exists (select 1 from public.trip_chaperone_groups g
            where g.trip_id=p_trip_id and g.node_id=p_receiving_actor_id)
    or exists (select 1 from public.venue_mesh_co_nodes c
               where c.session_id=v_session
                 and c.secondary_node_id=p_receiving_actor_id
                 and c.status in ('ACTIVE','FAILED_OVER'))
    or coalesce(v_receiver_h,'') in ('primary_lead','co_lead','basic')
  ) then
    raise exception 'RECEIVING_ACTOR_NOT_IN_MESH' using errcode='42501';
  end if;

  v_role := case
    when v_receiver_h='primary_lead' then 'LEAD_SATELLITE'
    when v_receiver_h in ('co_lead','basic') then 'SATELLITE'
    else 'NODE'
  end;

  -- Lock and count the complete requested set. No partial handoff is allowed.
  perform 1
  from public.venue_mesh_accountability a
  where a.session_id=v_session
    and a.trip_id=p_trip_id
    and a.student_id=any(p_student_ids)
    and a.owner_actor_id=p_failed_actor_id
    and a.ownership_state='ACTIVE'
  for update;

  get diagnostics v_count = row_count;
  if v_count <> cardinality(p_student_ids) then
    raise exception 'ADOPTION_SET_NOT_EXCLUSIVELY_OWNED_BY_FAILED_ACTOR';
  end if;

  insert into public.venue_mesh_adoptions
    (tenant_id,session_id,trip_id,adoption_type,
     failed_or_releasing_actor_id,receiving_actor_id,receiving_role,
     student_ids,status,metadata)
  values
    (v_tenant,v_session,p_trip_id,'EMERGENCY',
     p_failed_actor_id,p_receiving_actor_id,v_role,
     p_student_ids,'PENDING',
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
    raise exception 'ADOPTION_SET_CHANGED_DURING_TRANSFER';
  end if;

  insert into public.venue_mesh_audit_events
    (tenant_id,session_id,trip_id,event_type,actor_id,source_record_id,event_data)
  values
    (v_tenant,v_session,p_trip_id,'EMERGENCY_ADOPTION_STARTED',
     auth.uid(),v_id,
     jsonb_build_object('failed_actor',p_failed_actor_id,
                        'receiving_actor',p_receiving_actor_id,
                        'students',p_student_ids));

  return v_id;
end;
$function$;

-- ---------------------------------------------------------------------------
-- D. Emergency adoption confirmation: require the full set still be pending
--    under the failed actor before ownership changes; row-count mismatch aborts.
--    Keep physical receiver confirmation and independent Satellite authority.
-- ---------------------------------------------------------------------------
create or replace function public.venue_mesh_confirm_emergency_adoption(
  p_adoption_id uuid,
  p_physical_confirmation boolean default true
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $function$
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
    return jsonb_build_object(
      'status','PHYSICALLY_CONFIRMED',
      'requires_authority_confirmation',true
    );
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
  from public.venue_mesh_accountability m
  where m.session_id=a.session_id
    and m.trip_id=a.trip_id
    and m.student_id=any(a.student_ids)
    and m.owner_actor_id=a.failed_or_releasing_actor_id
    and m.ownership_state='PENDING_TRANSFER'
    and m.source='EMERGENCY_ADOPTION'
  for update;

  get diagnostics v_count = row_count;
  if v_count <> cardinality(a.student_ids) then
    raise exception 'ADOPTION_PENDING_SET_INTEGRITY_FAILURE';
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
    and ownership_state='PENDING_TRANSFER'
    and source='EMERGENCY_ADOPTION';

  get diagnostics v_count = row_count;
  if v_count <> cardinality(a.student_ids) then
    raise exception 'ADOPTION_COMPLETION_SET_INTEGRITY_FAILURE';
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
    (a.tenant_id,a.session_id,a.trip_id,'EMERGENCY_ADOPTION_COMPLETED',
     auth.uid(),a.id,
     jsonb_build_object('receiving_actor',a.receiving_actor_id,
                        'students',a.student_ids));

  return jsonb_build_object(
    'status','COMPLETED',
    'receiving_actor_id',a.receiving_actor_id,
    'student_ids',a.student_ids
  );
end;
$function$;

-- ---------------------------------------------------------------------------
-- E. RPC grants: preserve authenticated access only; never expose to anon.
--    Exact signatures matter for overloaded Postgres functions.
-- ---------------------------------------------------------------------------
revoke all on function public.venue_mesh_record_transport_position(
  uuid,uuid,double precision,double precision,text,jsonb
) from public, anon;
grant execute on function public.venue_mesh_record_transport_position(
  uuid,uuid,double precision,double precision,text,jsonb
) to authenticated;

revoke all on function public.venue_mesh_begin_emergency_adoption(
  uuid,uuid,uuid,uuid[]
) from public, anon;
grant execute on function public.venue_mesh_begin_emergency_adoption(
  uuid,uuid,uuid,uuid[]
) to authenticated;

revoke all on function public.venue_mesh_confirm_emergency_adoption(
  uuid,boolean
) from public, anon;
grant execute on function public.venue_mesh_confirm_emergency_adoption(
  uuid,boolean
) to authenticated;

-- NOTE: The dedicated Command macro-create/revise RPC, Central macro-verify
-- RPC, and Central venue-safety-zone create/revise RPC are intentionally not
-- included in this draft yet. Before authoring them, confirm the UI contract
-- for polygon input (GeoJSON vs WKT) and whether a safety zone outside the macro
-- should be rejected outright or stored as PENDING_REVIEW and kept inactive.
-- No client should write either geometry column directly.

-- This is a review draft. Rollback transaction prevents accidental application
-- if someone pastes the file into a SQL console without removing this guard.
rollback;
