begin;
alter table public.admissions
  add column if not exists tehsil text,
  add column if not exists alternate_mobile text,
  add column if not exists village_city text;

create table if not exists public.crm_admission_changes (
  id bigint generated always as identity primary key,
  admission_id uuid not null references public.admissions(id),
  kind text not null check (kind in ('stage','assignment')),
  previous_value text,
  new_value text,
  actor_user_id uuid,
  occurred_at timestamptz not null default clock_timestamp()
);
create index if not exists crm_admission_change_order
  on public.crm_admission_changes(admission_id,occurred_at desc,id desc);
alter table public.crm_admission_changes enable row level security;
revoke all on public.crm_admission_changes from public,anon,authenticated;
grant select on public.crm_admission_changes to authenticated;
drop policy if exists crm_admission_changes_read on public.crm_admission_changes;
create policy crm_admission_changes_read on public.crm_admission_changes for select to authenticated using (
  exists(select 1 from public.admissions a where a.id=admission_id
    and ((select public.crm_role()) in ('admin','lead')
      or ((select public.crm_role())='counsellor' and a.assigned_to=(select public.crm_staff_id()))))
);

create or replace function public.crm_guard_admission_roles()
returns trigger language plpgsql security invoker set search_path='' as $$
declare
  role_name text := public.crm_role();
  staff uuid := public.crm_staff_id();
begin
  if role_name='counsellor' then
    if tg_op='INSERT' then
      if new.status='approved' then raise exception 'Admission approval requires management' using errcode='42501'; end if;
      if new.assigned_to is not null and new.assigned_to is distinct from staff then
        raise exception 'Assignment requires management' using errcode='42501';
      end if;
    else
      if new.status is distinct from old.status and 'approved' in (new.status,old.status) then
        raise exception 'Admission approval requires management' using errcode='42501';
      end if;
      if new.assigned_to is distinct from old.assigned_to and
         (staff is null or old.assigned_to is not null or new.assigned_to is distinct from staff
          or old.status not in ('new','contacted','processing') or old.archived_at is not null) then
        raise exception 'Reassignment requires management' using errcode='42501';
      end if;
    end if;
  end if;
  if new.status='rejected' and (tg_op='INSERT' or new.status is distinct from old.status)
     and nullif(btrim(coalesce(new.lost_reason,'')),'') is null then
    raise exception 'Lost reason required' using errcode='22023';
  end if;
  return new;
end;
$$;
drop trigger if exists trg_crm_guard_admission_roles on public.admissions;
create trigger trg_crm_guard_admission_roles before insert or update on public.admissions
  for each row execute function public.crm_guard_admission_roles();

create or replace function public.crm_audit_admission_changes()
returns trigger language plpgsql security definer set search_path='' as $$
begin
  if new.status is distinct from old.status then
    insert into public.crm_admission_changes(admission_id,kind,previous_value,new_value,actor_user_id)
      values(new.id,'stage',old.status::text,new.status::text,auth.uid());
  end if;
  if new.assigned_to is distinct from old.assigned_to then
    insert into public.crm_admission_changes(admission_id,kind,previous_value,new_value,actor_user_id)
      values(new.id,'assignment',old.assigned_to::text,new.assigned_to::text,auth.uid());
  end if;
  return new;
end;
$$;
revoke all on function public.crm_audit_admission_changes() from public,anon,authenticated;
drop trigger if exists trg_crm_audit_admission_changes on public.admissions;
create trigger trg_crm_audit_admission_changes after update of status,assigned_to on public.admissions
  for each row execute function public.crm_audit_admission_changes();
commit;
