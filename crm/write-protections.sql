begin;

-- Apply after the existing CRM scripts. All API-facing operations retain explicit role checks.
create table if not exists public.crm_archive_audit (
  id bigint generated always as identity primary key,
  admission_id uuid not null references public.admissions(id),
  archived boolean not null,
  reason text not null check (length(btrim(reason)) between 1 and 500),
  actor_user_id uuid not null,
  occurred_at timestamptz not null default clock_timestamp()
);
alter table public.crm_archive_audit enable row level security;
revoke all on public.crm_archive_audit from public, anon, authenticated;
grant select on public.crm_archive_audit to authenticated;
drop policy if exists crm_archive_admin_read on public.crm_archive_audit;
create policy crm_archive_admin_read on public.crm_archive_audit for select to authenticated
  using ((select public.crm_role()) = 'admin');

create or replace function public.crm_guard_archive_v1()
returns trigger language plpgsql security invoker set search_path='' as $$
begin
  if tg_op = 'DELETE' then
    raise exception 'Permanent enquiry deletion is disabled' using errcode='42501';
  end if;
  if tg_op = 'INSERT' then
    if new.archived_at is not null or new.archived_by is not null or new.archive_reason is not null then
      raise exception 'Archive requires the CRM archive action' using errcode='42501';
    end if;
    return new;
  end if;
  if (new.archived_at, new.archived_by, new.archive_reason) is distinct from
     (old.archived_at, old.archived_by, old.archive_reason) then
    if auth.uid() is null or public.crm_role() is distinct from 'admin' or current_user <>
       (select pg_get_userbyid(proowner) from pg_catalog.pg_proc
        where oid = 'public.crm_set_archive_v1(uuid,boolean,text)'::regprocedure) then
      raise exception 'Archive requires the CRM archive action' using errcode='42501';
    end if;
    if (to_jsonb(new) - array['archived_at','archived_by','archive_reason','updated_at'])
       is distinct from (to_jsonb(old) - array['archived_at','archived_by','archive_reason','updated_at']) then
      raise exception 'Archive must preserve enquiry state' using errcode='22023';
    end if;
  elsif old.archived_at is not null and new is distinct from old then
    raise exception 'Restore enquiry before editing' using errcode='42501';
  end if;
  return new;
end;
$$;

create or replace function public.crm_set_archive_v1(p_id uuid,p_archive boolean,p_reason text)
returns void language plpgsql security definer set search_path='' as $$
declare
  actor uuid := auth.uid();
  lead public.admissions%rowtype;
  reason_text text := btrim(coalesce(p_reason,''));
begin
  if actor is null or public.crm_role() is distinct from 'admin' then
    raise exception 'Admin required' using errcode='42501';
  end if;
  if p_archive is null or length(reason_text) not between 1 and 500 then
    raise exception 'Reason required (1-500 characters)' using errcode='22023';
  end if;
  select * into lead from public.admissions where id=p_id for update;
  if not found then raise exception 'Enquiry unavailable' using errcode='22023'; end if;
  if (lead.archived_at is not null) = p_archive then return; end if;
  if p_archive and lead.status='approved' then
    raise exception 'Admitted enquiries cannot be archived' using errcode='22023';
  end if;
  update public.admissions set
    archived_at=case when p_archive then clock_timestamp() end,
    archived_by=case when p_archive then actor end,
    archive_reason=case when p_archive then reason_text end
  where id=p_id;
  insert into public.crm_archive_audit(admission_id, archived, reason, actor_user_id)
    values(p_id,p_archive,reason_text,actor);
end;
$$;
revoke all on function public.crm_set_archive_v1(uuid,boolean,text) from public,anon;
grant execute on function public.crm_set_archive_v1(uuid,boolean,text) to authenticated;

create or replace function public.crm_guard_archived_activity()
returns trigger language plpgsql security definer set search_path='' as $$
declare
  lead_id uuid;
begin
  -- Serialize against archive and cover both sides of an activity move.
  for lead_id in
    select distinct id from unnest(array[
      case when tg_op <> 'INSERT' then old.admission_id end,
      case when tg_op <> 'DELETE' then new.admission_id end
    ]) as ids(id) where id is not null order by id
  loop
    perform 1 from public.admissions where id=lead_id for update;
    if exists(select 1 from public.admissions where id=lead_id and archived_at is not null) then
      raise exception 'Restore enquiry before changing activity' using errcode='42501';
    end if;
  end loop;
  if tg_op='DELETE' then return old; end if;
  return new;
end;
$$;
revoke all on function public.crm_guard_archived_activity() from public,anon,authenticated;
drop trigger if exists trg_crm_guard_archived_activity on public.admission_activities;
create trigger trg_crm_guard_archived_activity before insert or update or delete
  on public.admission_activities for each row execute function public.crm_guard_archived_activity();

create or replace function public.crm_normalize_phone(p_phone text)
returns text language sql immutable set search_path='' as $$
  select case length(digits)
    when 10 then digits
    when 12 then case when left(digits,2)='91' then right(digits,10) end
    when 11 then case when left(digits,1)='0' then right(digits,10) end
  end
  from (select regexp_replace(coalesce(p_phone,''),'[^0-9]','','g') as digits) normalized;
$$;

create index if not exists crm_admissions_phone_normalized
  on public.admissions(public.crm_normalize_phone(phone));

create or replace function public.crm_guard_duplicate_enquiry()
returns trigger language plpgsql security definer set search_path='' as $$
declare
  mobile text := public.crm_normalize_phone(new.phone);
  student text := lower(regexp_replace(btrim(coalesce(new.student_name,'')),'\s+',' ','g'));
begin
  if tg_op='UPDATE' and (new.student_name,new.phone) is not distinct from (old.student_name,old.phone) then return new; end if;
  if mobile is null or student='' then return new; end if;
  perform pg_advisory_xact_lock(hashtextextended('crm-mobile:' || mobile,0));
  if exists (
    select 1 from public.admissions a where public.crm_normalize_phone(a.phone)=mobile
      and lower(regexp_replace(btrim(coalesce(a.student_name,'')),'\s+',' ','g'))=student
      and a.id is distinct from new.id
  ) then
    raise exception 'This mobile and student name already match an enquiry' using errcode='23505';
  end if;
  return new;
end;
$$;
revoke all on function public.crm_guard_duplicate_enquiry() from public,anon,authenticated;
drop trigger if exists trg_crm_guard_duplicate_enquiry on public.admissions;
create trigger trg_crm_guard_duplicate_enquiry before insert or update of phone, student_name
  on public.admissions for each row execute function public.crm_guard_duplicate_enquiry();

create or replace function public.crm_phone_in_use(p_phone text)
returns boolean language plpgsql stable security definer set search_path='' as $$
declare mobile text := public.crm_normalize_phone(p_phone);
begin
  if auth.uid() is null or public.crm_role() not in ('admin','lead','counsellor')
     or public.crm_role() is null then
    raise exception 'CRM access required' using errcode='42501';
  end if;
  if mobile is null then raise exception 'Enter a valid Indian mobile number' using errcode='22023'; end if;
  return exists(select 1 from public.admissions where public.crm_normalize_phone(phone)=mobile);
end;
$$;
revoke all on function public.crm_phone_in_use(text) from public,anon;
grant execute on function public.crm_phone_in_use(text) to authenticated;
commit;
