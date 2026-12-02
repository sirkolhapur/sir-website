begin;
create table public.crm_management_access (
  staff_id uuid primary key references public.staff_members(id)
);
alter table public.crm_management_access enable row level security;
revoke all on public.crm_management_access from public,anon,authenticated;
grant select,insert,delete on public.crm_management_access to authenticated;
create policy crm_management_admin on public.crm_management_access to authenticated
  using ((select public.crm_role())='admin') with check ((select public.crm_role())='admin');

create or replace function public.crm_reporting_access()
returns boolean language sql stable security definer set search_path='' as $$
  select auth.uid() is not null and public.crm_role() is null and exists(
    select 1 from public.crm_management_access a join public.staff_members m on m.id=a.staff_id
    where m.user_id=auth.uid() and m.is_active
  )
$$;
revoke all on function public.crm_reporting_access() from public,anon;
grant execute on function public.crm_reporting_access() to authenticated;
create policy crm_management_no_admission_insert on public.admissions as restrictive
  for insert to authenticated with check (not (select public.crm_reporting_access()));
create policy crm_management_no_admission_update on public.admissions as restrictive
  for update to authenticated using (not (select public.crm_reporting_access())) with check (not (select public.crm_reporting_access()));
create policy crm_management_no_activity_insert on public.admission_activities as restrictive
  for insert to authenticated with check (not (select public.crm_reporting_access()));
commit;
