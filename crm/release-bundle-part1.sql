-- archive-restore

alter table public.admissions add column if not exists archived_at timestamptz, add column if not exists archived_by uuid, add column if not exists archive_reason text;
create or replace function public.crm_set_archive_v1(p_id uuid,p_archive boolean,p_reason text)
returns void language plpgsql security invoker set search_path='' as $$
declare v_row public.admissions%rowtype;
begin
 if auth.uid() is null or public.crm_role() is distinct from 'admin' then raise exception 'Admin required' using errcode='42501'; end if;
 if p_archive is null or length(btrim(coalesce(p_reason,''))) not between 1 and 500 then raise exception 'Reason required (1-500 characters)' using errcode='22023'; end if;
 select * into v_row from public.admissions where id=p_id for update;
 if not found then raise exception 'Enquiry unavailable'; end if;
 if (v_row.archived_at is not null)=p_archive then return; end if;
 if p_archive and v_row.status='approved' then raise exception 'Admitted enquiries cannot be archived'; end if;
 update public.admissions set archived_at=case when p_archive then now() else null end,
 archived_by=case when p_archive then auth.uid() else null end,
 archive_reason=case when p_archive then btrim(p_reason) else null end where id=p_id;
 if not found then raise exception 'Archive update denied'; end if;
 insert into public.admission_activities(admission_id,actor_user_id,kind,note)
 values(p_id,auth.uid(),'note',case when p_archive then 'Archived: ' else 'Restored: ' end || btrim(p_reason));
end;
$$;
revoke all on function public.crm_set_archive_v1(uuid,boolean,text) from public,anon;
grant execute on function public.crm_set_archive_v1(uuid,boolean,text) to authenticated;
-- Draft only: shared consumers and column-write authorization must be reviewed before deployment.

-- archive-reception-integration

-- Apply after crm/archive-restore.sql. Preserve existing reception authorization.
create or replace function public.sir_reception_list_enquiries()
returns setof public.admissions language plpgsql stable security definer set search_path = ''
as $$
begin
 perform public.sir_reception_require();
 return query select a.* from public.admissions a where a.archived_at is null order by a.created_at desc limit 2000;
end;
$$;
create or replace function public.sir_reception_save_enquiry(p_record jsonb)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare v_id uuid; v_row public.admissions; v_status text; v_phone text; v_source text; v_previous_source text;
begin
 perform public.sir_reception_require();
 v_id:=nullif(p_record->>'id','')::uuid;
 v_status:=coalesce(nullif(p_record->>'status',''),'new');
 if nullif(p_record->>'id','') is null and v_status<>'new' then raise exception 'New enquiry must start as new' using errcode='22023'; end if;
 if v_status not in ('new','contacted','processing') then
   raise exception 'Invalid CRM status' using errcode='22023';
 end if;
 v_phone:=regexp_replace(coalesce(p_record->>'phone',''),'[^0-9+]','','g');
 if p_record is null or jsonb_typeof(p_record)<>'object' then raise exception 'Invalid enquiry payload' using errcode='22023'; end if;
 if length(btrim(coalesce(p_record->>'student_name','')))<2 or v_phone !~ '^\+?[0-9]{10,15}$' then
   raise exception 'Valid student name and phone required' using errcode='22023';
 end if;
 if v_id is null then
   v_source:=coalesce(nullif(p_record->>'source',''),'walk_in');
   if v_source not in ('walk_in','phone','whatsapp','school_event','referral','other') then
      raise exception 'Invalid reception enquiry source' using errcode='22023';
   end if;
   -- Existing BEFORE INSERT guard sanitizes non-CRM actors and applies rate limits.
   -- Update after insert preserves the guard and automatic counsellor assignment.
   v_previous_source:=coalesce(current_setting('sir.crm_reception_source',true),'');
   perform set_config('sir.crm_reception_source',v_source,true);
   insert into public.admissions(student_name,phone,parent_name,course_interest,message,source)
   values(left(btrim(p_record->>'student_name'),120),v_phone,
     nullif(left(btrim(coalesce(p_record->>'parent_name','')),120),''),
     nullif(left(btrim(coalesce(p_record->>'course_interest','')),120),''),
     nullif(left(btrim(coalesce(p_record->>'message','')),2000),''),
     'website') returning * into v_row;
   perform set_config('sir.crm_reception_source',v_previous_source,true);
   update public.admissions set source=v_source,
     next_follow_up_at=nullif(p_record->>'next_follow_up_at','')::timestamptz
   where id=v_row.id returning * into v_row;
 else
   update public.admissions set
     student_name=left(btrim(p_record->>'student_name'),120),
     phone=v_phone,
     parent_name=nullif(left(btrim(coalesce(p_record->>'parent_name','')),120),''),
     course_interest=nullif(left(btrim(coalesce(p_record->>'course_interest','')),120),''),
     message=nullif(left(btrim(coalesce(p_record->>'message','')),2000),''),
     status=v_status::public.admission_status,
     next_follow_up_at=case when v_status in ('new','contacted','processing')
       then nullif(p_record->>'next_follow_up_at','')::timestamptz else null end
   where id=v_id and archived_at is null and status in ('new','contacted','processing') returning * into v_row;
   if not found then raise exception 'Enquiry not found or already finalized' using errcode='22023'; end if;
 end if;
 return to_jsonb(v_row);
end;
$$;
create or replace function public.sir_reception_add_followup(p_enquiry_id uuid,p_record jsonb)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare v_row public.admission_activities; v_outcome text; v_actor_name text; v_current_status public.admission_status;
begin
 perform public.sir_reception_require();
 if p_record is null or jsonb_typeof(p_record)<>'object' then
   raise exception 'Invalid follow-up payload' using errcode='22023';
 end if;
 -- Lock the lead before inserting an activity: a concurrent approval/closure
 -- cannot slip between the status check and the CRM activity trigger.
 select a.status into v_current_status from public.admissions a
 where a.id=p_enquiry_id and a.archived_at is null for update;
 if not found or v_current_status not in ('new','contacted','processing') then
   raise exception 'Enquiry not found or already finalized' using errcode='22023';
 end if;
 v_outcome:=p_record->>'outcome';
 if v_outcome is null or v_outcome not in ('connected','call_back','not_answered','switched_off','wrong_number','not_interested') then
   raise exception 'Invalid call outcome' using errcode='22023';
 end if;
 select m.full_name into v_actor_name from public.staff_members m where m.id=public.sir_reception_require();
 insert into public.admission_activities(admission_id,actor_user_id,actor_name,kind,outcome,note)
 values(p_enquiry_id,(select auth.uid()),v_actor_name,'call',v_outcome,
   nullif(left(btrim(coalesce(p_record->>'note','')),2000),''))
 returning * into v_row;
 if p_record ? 'next_follow_up_at' then
   update public.admissions set next_follow_up_at=
      nullif(p_record->>'next_follow_up_at','')::timestamptz
   where id=p_enquiry_id and archived_at is null and status in ('new','contacted','processing');
 end if;
 return to_jsonb(v_row);
end;
$$;

-- archive-protection

-- Apply after archive-restore.sql and archive-reception-integration.sql.
create or replace function public.crm_guard_archive_v1()
returns trigger language plpgsql security invoker set search_path='' as $$
begin
 if tg_op='DELETE' then
   raise exception 'Permanent enquiry deletion disabled; use archive' using errcode='42501';
 end if;
 if tg_op='INSERT' then
   if new.archived_at is not null or new.archived_by is not null or new.archive_reason is not null then
     raise exception 'New enquiries cannot be archived on insert' using errcode='42501';
   end if;
   return new;
 end if;
 if (new.archived_at,new.archived_by,new.archive_reason) is distinct from (old.archived_at,old.archived_by,old.archive_reason) then
   if auth.uid() is null or public.crm_role() is distinct from 'admin' then
     raise exception 'Admin required for archive changes' using errcode='42501';
   end if;
   if new.archived_at is not null and (new.status='approved' or new.archived_by is distinct from auth.uid() or length(btrim(coalesce(new.archive_reason,''))) not between 1 and 500) then
     raise exception 'Invalid archive metadata' using errcode='22023';
   end if;
   if new.archived_at is null and (new.archived_by is not null or new.archive_reason is not null) then
     raise exception 'Invalid restore metadata' using errcode='22023';
   end if;
   if (new.status,new.assigned_to,new.next_follow_up_at) is distinct from (old.status,old.assigned_to,old.next_follow_up_at) then
     raise exception 'Archive must preserve admission state' using errcode='22023';
   end if;
 end if;
 if old.archived_at is not null and (new.status,new.assigned_to,new.next_follow_up_at,new.last_contacted_at,new.interest) is distinct from (old.status,old.assigned_to,old.next_follow_up_at,old.last_contacted_at,old.interest) then
   raise exception 'Restore enquiry before operational changes' using errcode='42501';
 end if;
 return new;
end;
$$;
drop trigger if exists trg_crm_guard_archive_v1 on public.admissions;
create trigger trg_crm_guard_archive_v1 before insert or update or delete on public.admissions for each row execute function public.crm_guard_archive_v1();
-- Restrict ordinary API deletion; trigger also protects privileged paths.
revoke delete on public.admissions from anon, authenticated;

-- atomic-call-save

alter table public.admission_activities add column if not exists crm_request_id uuid;
create unique index if not exists crm_activity_request_unique on public.admission_activities(actor_user_id, crm_request_id) where crm_request_id is not null;
create or replace function public.crm_save_call_v1(p_admission_id uuid,p_request_id uuid,p_outcome text,p_note text,p_interest text,p_next timestamptz,p_lost boolean)
returns bigint language plpgsql security invoker set search_path = '' as $$
declare v_actor uuid := auth.uid(); v_role text := public.crm_role(); v_staff uuid := public.crm_staff_id(); v_lead public.admissions%rowtype; v_id bigint;
begin
 if v_actor is null or v_role is null or v_role not in ('admin','lead','counsellor') then raise exception 'CRM access required' using errcode='42501'; end if;
 if p_request_id is null or p_outcome is null or p_outcome not in ('connected','call_back','not_answered','switched_off','wrong_number','not_interested') or (p_interest is not null and p_interest not in ('interested','maybe','not_interested')) or length(coalesce(p_note,''))>2000 or p_lost is null then raise exception 'Invalid call details' using errcode='22023'; end if;
 select * into v_lead from public.admissions where id=p_admission_id for update;
 if not found then raise exception 'Lead unavailable' using errcode='42501'; end if;
 select id into v_id from public.admission_activities where actor_user_id=v_actor and crm_request_id=p_request_id and admission_id=p_admission_id and kind='call';
 if found then return v_id; end if;
 if v_lead.archived_at is not null or v_lead.status not in ('new','contacted','processing') then raise exception 'Lead is archived or finalized' using errcode='22023'; end if;
 if v_role='counsellor' and (v_staff is null or (v_lead.assigned_to is not null and v_lead.assigned_to<>v_staff)) then raise exception 'Lead unavailable' using errcode='42501'; end if;
 insert into public.admission_activities(admission_id,actor_user_id,kind,outcome,note,interest,crm_request_id)
 values(p_admission_id,v_actor,'call',p_outcome,nullif(btrim(p_note),''),p_interest,p_request_id) returning id into v_id;
 update public.admissions set
 assigned_to=case when v_role='counsellor' and assigned_to is null then v_staff else assigned_to end,
 interest=coalesce((jsonb_populate_record(null::public.admissions,jsonb_build_object('interest',p_interest))).interest,interest),
 last_contacted_at=case when p_outcome in ('connected','call_back') then clock_timestamp() else last_contacted_at end,
 next_follow_up_at=case when p_lost or p_outcome in ('not_interested','wrong_number') then null else p_next end,
 status=case when p_outcome='wrong_number' then 'closed'::public.admission_status when p_lost or p_outcome='not_interested' then 'rejected'::public.admission_status else status end,
 lost_reason=case when p_outcome='wrong_number' then null when p_lost or p_outcome='not_interested' then 'Not serious / just enquiry' else lost_reason end
 where id=p_admission_id;
 if not found then raise exception 'Follow-up update denied' using errcode='42501'; end if;
 return v_id;
end;
$$;
revoke all on function public.crm_save_call_v1(uuid,uuid,text,text,text,timestamptz,boolean) from public, anon;
grant execute on function public.crm_save_call_v1(uuid,uuid,text,text,text,timestamptz,boolean) to authenticated;

-- duplicate-phone-check

-- Search only rows visible under existing CRM RLS. No cross-counsellor data disclosure.
create or replace function public.crm_find_phone_matches_v1(p_phone text)
returns table(id uuid, student_name text, status text)
language plpgsql stable security invoker set search_path='' as $$
declare v_phone text := right(regexp_replace(coalesce(p_phone,''),'[^0-9]','','g'),10);
begin
 if auth.uid() is null or public.crm_role() is null then raise exception 'CRM access required' using errcode='42501'; end if;
 if length(v_phone)<>10 then raise exception 'Enter a valid mobile number' using errcode='22023'; end if;
 return query select a.id,a.student_name,a.status::text from public.admissions a
 where right(regexp_replace(coalesce(a.phone,''),'[^0-9]','','g'),10)=v_phone
 order by a.created_at desc limit 20;
end;
$$;
revoke all on function public.crm_find_phone_matches_v1(text) from public,anon;
grant execute on function public.crm_find_phone_matches_v1(text) to authenticated;

-- write-protections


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

-- confirmation-and-counts

alter table public.admissions add column if not exists admission_confirmed_at timestamptz;

create or replace function public.crm_set_confirmation_time()
returns trigger language plpgsql security invoker set search_path='' as $$
begin
  if tg_op='INSERT' then
    new.admission_confirmed_at := case when new.status='approved' then clock_timestamp() end;
  elsif old.status is distinct from new.status and new.status='approved' then
    new.admission_confirmed_at := clock_timestamp();
  else
    new.admission_confirmed_at := old.admission_confirmed_at;
  end if;
  return new;
end;
$$;
drop trigger if exists trg_crm_set_confirmation_time on public.admissions;
create trigger trg_crm_set_confirmation_time before insert or update on public.admissions
  for each row execute function public.crm_set_confirmation_time();

create index if not exists crm_active_followups
  on public.admissions(next_follow_up_at,id) where archived_at is null and status in ('new','contacted','processing');
create index if not exists crm_active_stage_created
  on public.admissions(status,created_at desc,id desc) where archived_at is null;
create index if not exists crm_student_activity_order
  on public.admission_activities(admission_id,created_at desc,id desc);

create or replace function public.crm_dashboard_counts_v1()
returns jsonb language plpgsql stable security invoker set search_path='' as $$
declare
  role_name text := public.crm_role();
  staff uuid := public.crm_staff_id();
  day_start timestamptz := date_trunc('day',now() at time zone 'Asia/Kolkata') at time zone 'Asia/Kolkata';
  month_start timestamptz := date_trunc('month',now() at time zone 'Asia/Kolkata') at time zone 'Asia/Kolkata';
  next_month timestamptz := (date_trunc('month',now() at time zone 'Asia/Kolkata') + interval '1 month') at time zone 'Asia/Kolkata';
  totals jsonb;
begin
  if auth.uid() is null or role_name is null or role_name not in ('admin','lead','counsellor') then
    raise exception 'CRM access required' using errcode='42501';
  end if;
  select jsonb_build_object(
    'total',count(*),
    'new',count(*) filter(where status='new'),
    'interested',count(*) filter(where interest::text='interested'),
    'thinking',count(*) filter(where interest::text='maybe'),
    'not_interested',count(*) filter(where interest::text='not_interested'),
    'admitted',count(*) filter(where status='approved'),
    'open', count(*) filter(where status in ('new','contacted','processing')),
    'today', count(*) filter(where status in ('new','contacted','processing') and next_follow_up_at>=day_start and next_follow_up_at<day_start+interval '24 hours'),
    'overdue', count(*) filter(where status in ('new','contacted','processing') and next_follow_up_at<now()),
    'fresh', count(*) filter(where status='new' and last_contacted_at is null),
    'approved_month', count(*) filter(where status='approved' and admission_confirmed_at>=month_start and admission_confirmed_at<next_month),
    'unknown_confirmation_date', count(*) filter(where status='approved' and admission_confirmed_at is null)
  ) into totals from public.admissions
  where archived_at is null and (role_name in ('admin','lead') or assigned_to=staff);
  return totals;
end;
$$;
revoke all on function public.crm_dashboard_counts_v1() from public,anon;
grant execute on function public.crm_dashboard_counts_v1() to authenticated;

-- management-access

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

-- report-summary

create index if not exists crm_activity_report_period on public.admission_activities(created_at desc);
create or replace function public.crm_report_summary(p_start date default null,p_end date default null)
returns jsonb language plpgsql stable security invoker set search_path='' as $$
declare
  role_name text := public.crm_role();
  staff uuid := public.crm_staff_id();
  results jsonb;
begin
  if role_name is null and public.crm_reporting_access() then role_name:='management'; end if;
  if auth.uid() is null or role_name is null or role_name not in ('admin','lead','counsellor','management') then
    raise exception 'CRM access required' using errcode='42501';
  end if;
  if p_start is not null and p_end is not null and p_start>p_end then
    raise exception 'Start date must be on or before end date' using errcode='22023';
  end if;
  with filtered as materialized (
    select * from public.admissions
    where archived_at is null
      and (role_name in ('admin','lead','management') or assigned_to=staff)
      and (p_start is null or created_at >= p_start::timestamp at time zone 'Asia/Kolkata')
      and (p_end is null or created_at < (p_end+1)::timestamp at time zone 'Asia/Kolkata')
  ), grouped as (
    select dimension, label, count(*) as total, count(*) filter(where status='approved') as admitted
    from filtered f cross join lateral (values
      ('stage',f.status::text),('source',to_jsonb(f)->>'source'),
      ('counsellor',f.assigned_to::text),('school',to_jsonb(f)->>'school_name'),
      ('tehsil',to_jsonb(f)->>'tehsil'),('course',to_jsonb(f)->>'course_interest'),
      ('lost_reason',case when f.status='rejected' then coalesce(f.lost_reason,'Unknown') end)
    ) groups(dimension,label)
    where nullif(label,'') is not null
    group by dimension,label
  ), daily_activity as (
    select (e.created_at at time zone 'Asia/Kolkata')::date as day,
      e.actor_user_id, max(nullif(to_jsonb(e)->>'actor_name','')) as employee,
      count(*) as total,
      count(*) filter(where e.kind::text='call') as calls
    from public.admission_activities e
    join public.admissions a on a.id=e.admission_id and a.archived_at is null
    where (role_name in ('admin','lead','management') or (e.actor_user_id=auth.uid() and a.assigned_to=staff))
      and e.created_at >= coalesce(p_start,coalesce(p_end,(now() at time zone 'Asia/Kolkata')::date)-29)::timestamp at time zone 'Asia/Kolkata'
      and (p_end is null or e.created_at < (p_end+1)::timestamp at time zone 'Asia/Kolkata')
    group by 1,e.actor_user_id order by 1 desc,total desc,e.actor_user_id limit 50
  ), ranked as (
    select *, row_number() over(partition by dimension order by total desc,label) as rank,
      count(*) over(partition by dimension) as group_count from grouped
  )
  select jsonb_build_object(
    'total',count(*),
    'contacted',count(*) filter(where last_contacted_at is not null),
    'interested',count(*) filter(where interest::text='interested'),
    'admitted',count(*) filter(where status='approved'),
    'pending',count(*) filter(where status in ('new','contacted','processing') and next_follow_up_at is not null),
    'overdue',count(*) filter(where status in ('new','contacted','processing') and next_follow_up_at<now()),
    'confirmed_in_period', (select count(*) from public.admissions a
      where a.archived_at is null and a.admission_confirmed_at is not null
        and (role_name in ('admin','lead','management') or a.assigned_to=staff)
        and (p_start is null or a.admission_confirmed_at>=p_start::timestamp at time zone 'Asia/Kolkata')
        and (p_end is null or a.admission_confirmed_at<(p_end+1)::timestamp at time zone 'Asia/Kolkata')),
    'followups_completed', (select count(*) from public.crm_followup_tasks t
      join public.admissions a on a.id=t.admission_id and a.archived_at is null
      where t.state='completed' and (role_name in ('admin','lead','management') or t.closed_by=auth.uid())
        and (p_start is null or t.closed_at>=p_start::timestamp at time zone 'Asia/Kolkata')
        and (p_end is null or t.closed_at<(p_end+1)::timestamp at time zone 'Asia/Kolkata')),
    'daily_activity',coalesce((select jsonb_agg(to_jsonb(d) order by day desc,total desc,actor_user_id) from daily_activity d),'[]'::jsonb),
    'groups',coalesce((select jsonb_agg(to_jsonb(r) order by dimension,rank) from ranked r where rank<=50),'[]'::jsonb)
  ) into results from filtered;
  return results;
end;
$$;
revoke all on function public.crm_report_summary(date,date) from public,anon;
grant execute on function public.crm_report_summary(date,date) to authenticated;
create or replace function public.crm_management_report(p_start date default null,p_end date default null)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  if not public.crm_reporting_access() then raise exception 'Management analytics access required' using errcode='42501'; end if;
  return public.crm_report_summary(p_start,p_end);
end;
$$;
revoke all on function public.crm_management_report(date,date) from public,anon;
grant execute on function public.crm_management_report(date,date) to authenticated;

-- followup-tasks

create table if not exists public.crm_followup_tasks (
  id bigint generated always as identity primary key,
  admission_id uuid not null references public.admissions(id),
  scheduled_at timestamptz not null,
  state text not null default 'pending' check (state in ('pending','completed','rescheduled','cancelled')),
  created_at timestamptz not null default clock_timestamp(),
  closed_at timestamptz,
  closed_by uuid
);
create unique index if not exists crm_followup_one_pending
  on public.crm_followup_tasks(admission_id) where state='pending';
create index if not exists crm_followup_due on public.crm_followup_tasks(state,scheduled_at,id);
create index if not exists crm_followup_closed on public.crm_followup_tasks(state,closed_at,id);

alter table public.crm_followup_tasks enable row level security;
revoke all on public.crm_followup_tasks from public,anon,authenticated;
grant select on public.crm_followup_tasks to authenticated;
drop policy if exists crm_followup_read on public.crm_followup_tasks;
create policy crm_followup_read on public.crm_followup_tasks for select to authenticated using (
  exists(select 1 from public.admissions a where a.id=admission_id and a.archived_at is null
    and ((select public.crm_role()) in ('admin','lead') or
      ((select public.crm_role())='counsellor' and a.assigned_to=(select public.crm_staff_id()))))
);

create or replace function public.crm_sync_followup_task()
returns trigger language plpgsql security definer set search_path='' as $$
begin
  if tg_op='UPDATE' and (new.next_follow_up_at,new.status) is not distinct from (old.next_follow_up_at,old.status) then
    return new;
  end if;
  if tg_op='UPDATE' then
    update public.crm_followup_tasks set
      state=case when new.next_follow_up_at is null or new.status not in ('new','contacted','processing')
        then 'cancelled' else 'rescheduled' end,
      closed_at=clock_timestamp(),closed_by=auth.uid()
    where admission_id=new.id and state='pending'
      and (scheduled_at is distinct from new.next_follow_up_at or new.status not in ('new','contacted','processing'));
  end if;
  if new.archived_at is null and new.next_follow_up_at is not null and new.status in ('new','contacted','processing') then
    insert into public.crm_followup_tasks(admission_id,scheduled_at) values(new.id,new.next_follow_up_at)
      on conflict(admission_id) where state='pending' do nothing;
  end if;
  return new;
end;
$$;
revoke all on function public.crm_sync_followup_task() from public,anon,authenticated;
drop trigger if exists trg_crm_sync_followup_task on public.admissions;
create trigger trg_crm_sync_followup_task after insert or update of next_follow_up_at,status on public.admissions
  for each row execute function public.crm_sync_followup_task();

insert into public.crm_followup_tasks(admission_id,scheduled_at)
select id,next_follow_up_at from public.admissions
where next_follow_up_at is not null and status in ('new','contacted','processing')
on conflict(admission_id) where state='pending' do nothing;

create or replace function public.crm_complete_followup(p_id bigint,p_next timestamptz default null)
returns boolean language plpgsql security definer set search_path='' as $$
declare
  actor uuid := auth.uid();
  role_name text := public.crm_role();
  staff uuid := public.crm_staff_id();
  lead public.admissions%rowtype;
  lead_id uuid;
begin
  if actor is null or role_name is null or role_name not in ('admin','lead','counsellor') then
    raise exception 'CRM access required' using errcode='42501';
  end if;
  if p_next is not null and p_next<=now() then
    raise exception 'Choose a future follow-up time' using errcode='22023';
  end if;
  select admission_id into lead_id from public.crm_followup_tasks where id=p_id;
  select * into lead from public.admissions where id=lead_id for update;
  if not found or lead.archived_at is not null or lead.status not in ('new','contacted','processing')
     or (role_name='counsellor' and (staff is null or lead.assigned_to is distinct from staff)) then
    raise exception 'Follow-up unavailable' using errcode='42501';
  end if;
  update public.crm_followup_tasks set state='completed',closed_at=clock_timestamp(),closed_by=actor
    where id=p_id and state='pending';
  if not found then return false; end if;
  update public.admissions set next_follow_up_at=p_next where id=lead_id;
  if p_next is not null then
    insert into public.crm_followup_tasks(admission_id,scheduled_at) values(lead_id,p_next)
      on conflict(admission_id) where state='pending' do nothing;
  end if;
  return true;
end;
$$;
revoke all on function public.crm_complete_followup(bigint,timestamptz) from public,anon;
grant execute on function public.crm_complete_followup(bigint,timestamptz) to authenticated;

-- admission-roles-and-audit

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

-- bulk-import

create table if not exists public.crm_import_rows (
  batch_id uuid not null,
  row_number integer not null check (row_number>0),
  actor_user_id uuid not null,
  admission_id uuid references public.admissions(id),
  created_at timestamptz not null default clock_timestamp(),
  primary key(actor_user_id,batch_id,row_number)
);
alter table public.crm_import_rows enable row level security;
revoke all on public.crm_import_rows from public,anon,authenticated;
grant select on public.crm_import_rows to authenticated;
drop policy if exists crm_import_history_read on public.crm_import_rows;
create policy crm_import_history_read on public.crm_import_rows for select to authenticated using (
  (select public.crm_role())='admin'
  or ((select public.crm_role())='lead' and actor_user_id=(select auth.uid()))
);

create or replace function public.crm_import_leads(p_batch_id uuid,p_rows jsonb)
returns table(row_number integer, result text, detail text)
language plpgsql security definer set search_path='' as $$
declare
  actor uuid := auth.uid();
  entry jsonb;
  student text;
  mobile text;
  source_name text;
  priority_name text;
  new_lead uuid;
  row_no integer;
  existing uuid;
  note_text text;
begin
  if actor is null or coalesce(public.crm_role(),'') not in ('admin','lead') then
    raise exception 'Bulk import requires management' using errcode='42501';
  end if;
  if p_batch_id is null or jsonb_typeof(p_rows) is distinct from 'array'
     or jsonb_array_length(p_rows) not between 1 and 50 then
    raise exception 'Submit between 1 and 50 rows with a batch ID' using errcode='22023';
  end if;
  for entry in select value from jsonb_array_elements(p_rows)
  loop
    row_no := null;
    begin
      row_no := (entry->>'row_number')::integer;
      row_number := row_no;
      if row_no is null or row_no<1 then raise exception 'Invalid row number' using errcode='22023'; end if;
      perform pg_advisory_xact_lock(hashtextextended('crm-import:' || actor::text || ':' || p_batch_id::text || ':' || row_no::text,0));
      select r.admission_id into existing from public.crm_import_rows r
        where r.actor_user_id=actor and r.batch_id=p_batch_id and r.row_number=row_no;
      if found then
        result := 'already_imported'; detail := null; return next; continue;
      end if;
      student := btrim(coalesce(entry->>'student_name',''));
      mobile := public.crm_normalize_phone(entry->>'phone');
      source_name := coalesce(nullif(entry->>'source',''),'other');
      priority_name := coalesce(nullif(entry->>'priority',''),'normal');
      note_text := nullif(btrim(entry->>'note'),'');
      if length(student) not between 1 and 120 or mobile is null then
        raise exception 'Student name and valid mobile required' using errcode='22023';
      end if;
      if source_name not in ('walk_in','phone','whatsapp','school_event','referral','social_ads','other')
         or priority_name not in ('normal','hot','warm','cold') or length(coalesce(note_text,''))>2000
         or length(coalesce(entry->>'parent_name',''))>120 or length(coalesce(entry->>'school_name',''))>200
         or length(coalesce(entry->>'course_interest',''))>120 or length(coalesce(entry->>'email',''))>254
         or length(coalesce(entry->>'student_class',''))>40 or length(coalesce(entry->>'tehsil',''))>100
         or length(coalesce(entry->>'village_city',''))>100
         or (nullif(entry->>'email','') is not null and (entry->>'email') !~ '^[^[:space:]@]+@[^[:space:]@]+[.][^[:space:]@]+$') then
        raise exception 'Invalid source, priority or field length' using errcode='22023';
      end if;
      if coalesce(entry->>'alternate_mobile','')<>'' and public.crm_normalize_phone(entry->>'alternate_mobile') is null then
        raise exception 'Invalid alternate mobile' using errcode='22023';
      end if;
      insert into public.admissions(student_name,phone,parent_name,alternate_mobile,student_class,school_name,tehsil,village_city,
        course_interest,email,source,priority,next_follow_up_at)
      select student,mobile,nullif(entry->>'parent_name',''),public.crm_normalize_phone(entry->>'alternate_mobile'),
        nullif(entry->>'student_class',''),nullif(entry->>'school_name',''),nullif(entry->>'tehsil',''),nullif(entry->>'village_city',''),
        nullif(entry->>'course_interest',''),nullif(entry->>'email',''),fields.source,fields.priority,
        nullif(entry->>'next_follow_up_at','')::timestamptz
      from jsonb_populate_record(null::public.admissions,jsonb_build_object('source',source_name,'priority',priority_name)) fields
      returning id into new_lead;
      if note_text is not null then
        insert into public.admission_activities(admission_id,actor_user_id,kind,note)
          values(new_lead,actor,'note',note_text);
      end if;
      insert into public.crm_import_rows(actor_user_id,batch_id,row_number,admission_id)
        values(actor,p_batch_id,row_no,new_lead);
      result := 'imported'; detail := null;
    exception
      when unique_violation then result := 'duplicate'; detail := 'An enquiry already matches this student and mobile';
      when data_exception or check_violation then result := 'invalid'; detail := 'The row contains invalid or unsupported values';
    end;
    row_number := row_no;
    return next;
  end loop;
end;
$$;
revoke all on function public.crm_import_leads(uuid,jsonb) from public,anon;
grant execute on function public.crm_import_leads(uuid,jsonb) to authenticated;
create or replace function public.crm_import_existing_phones(p_phones text[])
returns text[] language plpgsql stable security definer set search_path='' as $$
begin
  if auth.uid() is null or coalesce(public.crm_role(),'') not in ('admin','lead') then
    raise exception 'Bulk import requires management' using errcode='42501';
  end if;
  if coalesce(cardinality(p_phones),0) not between 1 and 500 then
    raise exception 'Check between 1 and 500 mobile numbers' using errcode='22023';
  end if;
  return array(
    select distinct public.crm_normalize_phone(a.phone) from public.admissions a
    where public.crm_normalize_phone(a.phone)=any(p_phones)
  );
end;
$$;
revoke all on function public.crm_import_existing_phones(text[]) from public,anon;
grant execute on function public.crm_import_existing_phones(text[]) to authenticated;
create or replace function public.crm_import_history()
returns table(batch_id uuid, started_at timestamptz, imported_count bigint)
language plpgsql stable security invoker set search_path='' as $$
begin
  if auth.uid() is null or coalesce(public.crm_role(),'') not in ('admin','lead') then
    raise exception 'Bulk import requires management' using errcode='42501';
  end if;
  return query select r.batch_id,min(r.created_at),count(*)
    from public.crm_import_rows r group by r.batch_id
    order by min(r.created_at) desc,r.batch_id desc limit 25;
end;
$$;
revoke all on function public.crm_import_history() from public,anon;
grant execute on function public.crm_import_history() to authenticated;

-- restricted-claim

-- Restrict the existing API policies further for counsellors. Other role policies still apply.
drop policy if exists crm_counsellor_assigned_read on public.admissions;
create policy crm_counsellor_assigned_read on public.admissions as restrictive
  for select to authenticated using (
    (select public.crm_role()) is distinct from 'counsellor'
    or assigned_to=(select public.crm_staff_id())
  );
drop policy if exists crm_counsellor_activity_read on public.admission_activities;
create policy crm_counsellor_activity_read on public.admission_activities as restrictive
  for select to authenticated using (
    (select public.crm_role()) is distinct from 'counsellor'
    or exists(select 1 from public.admissions a where a.id=admission_id
      and a.assigned_to=(select public.crm_staff_id()))
  );

create table if not exists public.crm_claim_requests (
  actor_user_id uuid not null,
  request_id uuid not null,
  admission_id uuid not null references public.admissions(id),
  created_at timestamptz not null default clock_timestamp(),
  primary key(actor_user_id,request_id)
);
alter table public.crm_claim_requests enable row level security;
revoke all on public.crm_claim_requests from public,anon,authenticated;

create or replace function public.crm_claim_next_enquiry(p_request_id uuid)
returns uuid language plpgsql security definer set search_path='' as $$
declare
  actor uuid := auth.uid();
  staff uuid := public.crm_staff_id();
  lead_id uuid;
begin
  if actor is null or public.crm_role() is distinct from 'counsellor' or staff is null then
    raise exception 'Counsellor access required' using errcode='42501';
  end if;
  if p_request_id is null then raise exception 'Request ID required' using errcode='22023'; end if;
  perform pg_advisory_xact_lock(hashtextextended('crm-claim:' || actor::text || ':' || p_request_id::text,0));
  select admission_id into lead_id from public.crm_claim_requests
    where actor_user_id=actor and request_id=p_request_id;
  if found then return lead_id; end if;
  select id into lead_id from public.admissions
    where assigned_to is null and archived_at is null and status in ('new','contacted','processing')
    order by created_at,id for update skip locked limit 1;
  if not found then return null; end if;
  update public.admissions set assigned_to=staff where id=lead_id and assigned_to is null returning id into lead_id;
  insert into public.crm_claim_requests(actor_user_id,request_id,admission_id)
    values(actor,p_request_id,lead_id);
  return lead_id;
end;
$$;
revoke all on function public.crm_claim_next_enquiry(uuid) from public,anon;
grant execute on function public.crm_claim_next_enquiry(uuid) to authenticated;
create index if not exists crm_claim_queue
  on public.admissions(created_at,id)
  where assigned_to is null and archived_at is null and status in ('new','contacted','processing');
