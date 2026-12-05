-- Venue Mesh authorization/fence post-migration contract tests.
-- Run ONLY against an isolated Supabase development branch after applying the
-- reviewed migration. This file is read-only and contains no fixture data.
-- It intentionally fails while the migration is unapplied or direct table
-- writes remain available.

do $test$
declare
  v_fn regprocedure;
begin
  -- Geometry separation must be explicit; never alias parking or macro fields.
  if not exists (
    select 1 from information_schema.columns
    where table_schema='public' and table_name='field_trip_venues'
      and column_name='venue_safety_geofence'
      and udt_schema='extensions' and udt_name='geography'
  ) then
    raise exception 'FAIL: Central safety geography column missing or wrong type';
  end if;

  foreach v_fn in array array[
    to_regprocedure('public.venue_mesh_assert_command_central(uuid)'),
    to_regprocedure('public.venue_mesh_command_set_macro_fence(uuid,jsonb)'),
    to_regprocedure('public.venue_mesh_central_verify_macro_fence(uuid,text,text)'),
    to_regprocedure('public.venue_mesh_central_set_safety_fence(uuid,jsonb)')
  ] loop
    if v_fn is null then raise exception 'FAIL: required fence RPC missing'; end if;
    if not has_function_privilege('authenticated',v_fn,'EXECUTE') then
      raise exception 'FAIL: authenticated cannot execute required RPC %',v_fn;
    end if;
    if has_function_privilege('anon',v_fn,'EXECUTE') then
      raise exception 'FAIL: anon can execute required RPC %',v_fn;
    end if;
  end loop;

  -- Direct table writes must not bypass the role-checked RPCs.
  if has_table_privilege('authenticated','public.field_trip_venues','UPDATE') then
    raise exception 'FAIL: authenticated still has table-level UPDATE on field_trip_venues';
  end if;
  if has_column_privilege('authenticated','public.field_trip_venues','macro_geofence_polygon','UPDATE')
     or has_column_privilege('authenticated','public.field_trip_venues','parking_area_polygon','UPDATE')
     or has_column_privilege('authenticated','public.field_trip_venues','venue_safety_geofence','UPDATE') then
    raise exception 'FAIL: authenticated can directly update a governed fence geometry';
  end if;

  -- Revisions and verification events must be tenant-readable and append-only.
  if not (select relrowsecurity from pg_class where oid='public.venue_mesh_fence_revisions'::regclass) then
    raise exception 'FAIL: fence revision RLS is disabled';
  end if;
  if not (select relrowsecurity from pg_class where oid='public.venue_mesh_fence_verification_events'::regclass) then
    raise exception 'FAIL: fence verification event RLS is disabled';
  end if;
  if not exists (
    select 1 from pg_trigger
    where tgrelid='public.venue_mesh_fence_revisions'::regclass
      and tgname='trg_venue_mesh_fence_revision_immutable' and not tgisinternal
  ) then raise exception 'FAIL: revision immutability trigger missing'; end if;
  if not exists (
    select 1 from pg_trigger
    where tgrelid='public.venue_mesh_fence_verification_events'::regclass
      and tgname='trg_venue_mesh_fence_verification_event_immutable' and not tgisinternal
  ) then raise exception 'FAIL: verification-event immutability trigger missing'; end if;

  -- Field-trip initiation and roster orchestration RPCs.
  foreach v_fn in array array[
    to_regprocedure('public.venue_mesh_get_fence_governance(uuid)'),
    to_regprocedure('public.central_initialize_field_trip(text,date,uuid,text,uuid,uuid,text)'),
    to_regprocedure('public.central_assign_field_trip_roster(uuid,jsonb)'),
    to_regprocedure('public.central_create_trip_chaperone_group(uuid,uuid,uuid)'),
    to_regprocedure('public.central_assign_trip_manifest_group(uuid,uuid,uuid[])'),
    to_regprocedure('public.command_assign_trip_group_buses(uuid,uuid,uuid,uuid)')
  ] loop
    if v_fn is null then raise exception 'FAIL: field-trip workflow RPC missing'; end if;
    if not has_function_privilege('authenticated',v_fn,'EXECUTE') then
      raise exception 'FAIL: authenticated cannot execute workflow RPC %',v_fn;
    end if;
    if has_function_privilege('anon',v_fn,'EXECUTE') then
      raise exception 'FAIL: anonymous execute privilege remains on workflow RPC %',v_fn;
    end if;
  end loop;

  -- Unverified Command geometry must not drive operational boundary decisions.
  if position(
    'macro_fence_verification_status'
    in pg_get_functiondef('public.venue_mesh_record_heartbeat(uuid,double precision,double precision,numeric,smallint,boolean,boolean,text,jsonb)'::regprocedure)
  )=0 then
    raise exception 'FAIL: heartbeat does not gate boundary geometry on Central verification';
  end if;
  if position(
    'CENTRAL_VERIFIED_MACRO_FENCE_REQUIRED'
    in pg_get_functiondef('public.satellite_mark_venue_arrival(uuid,double precision,double precision)'::regprocedure)
  )=0 then
    raise exception 'FAIL: venue arrival does not require Central-verified macro fence';
  end if;

  -- Parent-consent and roster contracts must remain distinct.
  if not exists (
    select 1 from information_schema.columns
    where table_schema='public' and table_name='trip_manifest'
      and column_name='assigned_group_id'
  ) then raise exception 'FAIL: trip manifest group allocation column missing'; end if;
  if not exists (
    select 1 from information_schema.columns
    where table_schema='public' and table_name='field_trip_permissions'
      and column_name='permission_status'
  ) then raise exception 'FAIL: permission status column missing'; end if;

  -- The adoption RPCs must remain callable only by authenticated users.
  foreach v_fn in array array[
    to_regprocedure('public.venue_mesh_begin_emergency_adoption(uuid,uuid,uuid,uuid[])'),
    to_regprocedure('public.venue_mesh_confirm_emergency_adoption(uuid,boolean)'),
    to_regprocedure('public.venue_mesh_record_transport_position(uuid,uuid,double precision,double precision,text,jsonb)')
  ] loop
    if v_fn is null then raise exception 'FAIL: required Venue Mesh RPC missing'; end if;
    if not has_function_privilege('authenticated',v_fn,'EXECUTE') then
      raise exception 'FAIL: authenticated cannot execute %',v_fn;
    end if;
    if has_function_privilege('anon',v_fn,'EXECUTE') then
      raise exception 'FAIL: anonymous execute privilege remains on %',v_fn;
    end if;
  end loop;
end
$test$;

select 'PASS: Venue Mesh schema and privilege contract' as result;
