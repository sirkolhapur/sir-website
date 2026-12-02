begin;
create table public.crm_assignment_rules (
  id bigint generated always as identity primary key,
  priority integer not null default 100,
  dimension text not null check (dimension in ('school_name','tehsil','course_interest','source')),
  match_value text not null check (length(btrim(match_value)) between 1 and 200),
  staff_id uuid not null references public.staff_members(id),
  enabled boolean not null default true
);
create table public.crm_assignment_leave (
  id bigint generated always as identity primary key,
  staff_id uuid not null references public.staff_members(id),
  starts_at timestamptz not null,
  ends_at timestamptz not null check (ends_at>starts_at)
);
alter table public.crm_assignment_rules enable row level security;
alter table public.crm_assignment_leave enable row level security;
revoke all on public.crm_assignment_rules,public.crm_assignment_leave from public,anon,authenticated;
grant select,insert,update,delete on public.crm_assignment_rules,public.crm_assignment_leave to authenticated;
create policy crm_rules_admin on public.crm_assignment_rules to authenticated
  using ((select public.crm_role())='admin') with check ((select public.crm_role())='admin');
create policy crm_leave_admin on public.crm_assignment_leave to authenticated
  using ((select public.crm_role())='admin') with check ((select public.crm_role())='admin');

create or replace function public.crm_assignment_candidate(p_staff uuid)
returns boolean language sql stable security definer set search_path='' as $$
  select exists (
    select 1 from public.staff_members m join public.staff_designations d on d.id=m.designation_id
    where m.id=p_staff and m.is_active and d.is_active and m.user_id is not null and d.name='Admission Counsellor'
      and not exists (select 1 from public.crm_assignment_leave l where l.staff_id=m.id
        and now()>=l.starts_at and now()<l.ends_at)
  )
$$;
revoke all on function public.crm_assignment_candidate(uuid) from public,anon,authenticated;

create or replace function public.crm_on_admission_insert()
returns trigger language plpgsql security definer set search_path='' as $$
begin
  if new.assigned_to is not null or new.status not in ('new','contacted','processing') then return new; end if;
  if public.crm_role()='counsellor' and public.crm_assignment_candidate(public.crm_staff_id()) then
    new.assigned_to:=public.crm_staff_id();
    return new;
  end if;
  perform pg_advisory_xact_lock(hashtextextended('crm-auto-assignment',0));
  select r.staff_id into new.assigned_to from public.crm_assignment_rules r
    where r.enabled and lower(btrim(case when r.dimension='source'
      then coalesce(nullif(current_setting('sir.crm_reception_source',true),''),new.source::text)
      else to_jsonb(new)->>r.dimension end))=lower(btrim(r.match_value))
      and public.crm_assignment_candidate(r.staff_id)
    order by r.priority,r.id limit 1;
  if new.assigned_to is null then
    select m.id into new.assigned_to from public.staff_members m
    left join public.admissions a on a.assigned_to=m.id and a.archived_at is null
       and a.status in ('new','contacted','processing')
    where public.crm_assignment_candidate(m.id)
    group by m.id order by count(a.id),m.id limit 1;
  end if;
  return new;
end;
$$;
revoke all on function public.crm_on_admission_insert() from public,anon,authenticated;
-- Run after the CRM insert guard but before deriving any post-insert assignment history.
drop trigger if exists trg_crm_admission_insert on public.admissions;
create trigger trg_crm_admission_insert before insert on public.admissions
  for each row execute function public.crm_on_admission_insert();

create or replace function public.crm_bulk_assign(p_staff uuid,p_rows jsonb)
returns uuid[] language plpgsql security definer set search_path='' as $$
declare affected uuid[];
begin
  if auth.uid() is null or coalesce(public.crm_role(),'') not in ('admin','lead') then
    raise exception 'Assignment requires an admin or team lead' using errcode='42501';
  end if;
  if p_staff is null or not public.crm_assignment_candidate(p_staff) then
    raise exception 'Choose an active counsellor who is available' using errcode='22023';
  end if;
  if jsonb_typeof(p_rows) is distinct from 'array' or jsonb_array_length(p_rows) not between 1 and 100 then
    raise exception 'Choose between 1 and 100 enquiries' using errcode='22023';
  end if;
  with requested as (
    select distinct id,assigned_to from jsonb_to_recordset(p_rows) as item(id uuid,assigned_to uuid)
  ), locked as (
    select a.id from public.admissions a join requested r on r.id=a.id
      and a.assigned_to is not distinct from r.assigned_to
    where a.archived_at is null and a.status in ('new','contacted','processing')
    order by a.id for update of a
  ), updated as (
    update public.admissions a set assigned_to=p_staff from locked where a.id=locked.id
      and a.assigned_to is distinct from p_staff returning a.id
  )
  select coalesce(array_agg(id),'{}'::uuid[]) into affected from updated;
  return affected;
end;
$$;
revoke all on function public.crm_bulk_assign(uuid,jsonb) from public,anon;
grant execute on function public.crm_bulk_assign(uuid,jsonb) to authenticated;
commit;
