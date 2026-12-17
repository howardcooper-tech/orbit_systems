-- Staging-only synthetic tenant reference fixtures for Orbit intake E2E.
-- DUVAL-SIM maps to the existing Duval DEV district.
-- STJOHNS-SIM receives an isolated synthetic district/tenant.
-- No Auth users, staff profiles, student records, family bindings, or entitlements are created.

begin;

-- Isolated synthetic St. Johns district. In this schema the district row carries
-- the tenant identifier; keep tenant_id equal to district id.
insert into public.districts (id, name, state_code, tenant_id)
values (
  '9a7c5d31-5b20-4c8e-9f13-6d2a8b4e7101'::uuid,
  'St. Johns County Synthetic Test District',
  'FL',
  '9a7c5d31-5b20-4c8e-9f13-6d2a8b4e7101'::uuid
)
on conflict (id) do nothing;

-- Match the uploaded sample's school codes while preserving the existing DEV-001
-- and SCH-101 records. School names are explicitly synthetic test fixtures.
insert into public.schools (district_id, school_name, school_code, tenant_id)
select d.id, 'Duval Central Synthetic Test School', 'SCH-CEN-01', d.tenant_id
from public.districts d
where d.id = '11111111-1111-1111-1111-111111111111'::uuid
on conflict (school_code, district_id) do nothing;

insert into public.schools (district_id, school_name, school_code, tenant_id)
select d.id, 'St. Johns Synthetic Test School', 'SCH-STJ-01', d.tenant_id
from public.districts d
where d.id = '9a7c5d31-5b20-4c8e-9f13-6d2a8b4e7101'::uuid
on conflict (school_code, district_id) do nothing;

-- Contractor reference rows used by DUVAL-SIM HR intake. These are synthetic
-- test carriers and are not real-world vendor records.
insert into public.contractors (district_id, company_name, carrier_code, tenant_id, is_active)
select d.id, 'Synthetic Contractor Alpha', 'CON-ALPHA-01', d.tenant_id, true
from public.districts d
where d.id = '11111111-1111-1111-1111-111111111111'::uuid
on conflict (carrier_code, district_id) do nothing;

insert into public.contractors (district_id, company_name, carrier_code, tenant_id, is_active)
select d.id, 'Synthetic Contractor Beta', 'CON-BETA-02', d.tenant_id, true
from public.districts d
where d.id = '11111111-1111-1111-1111-111111111111'::uuid
on conflict (carrier_code, district_id) do nothing;

commit;
