-- directory-preview

create or replace function public.crm_latest_activity(p_ids uuid[])
returns table(admission_id uuid,kind text,note text)
language plpgsql stable security invoker set search_path='' as $$
declare
  role_name text := public.crm_role();
begin
  if auth.uid() is null or role_name is null or role_name not in ('admin','lead','counsellor') then
    raise exception 'CRM access required' using errcode='42501';
  end if;
  if coalesce(cardinality(p_ids),0) not between 1 and 120 then
    raise exception 'Supply between 1 and 120 enquiry IDs' using errcode='22023';
  end if;
  return query
    select a.id, activity.kind::text, left(activity.note,160)
    from public.admissions a
    cross join lateral (
      select e.kind,e.note from public.admission_activities e where e.admission_id=a.id
      order by e.created_at desc,e.id desc limit 1
    ) activity
    where a.id=any(p_ids) and a.archived_at is null
      and (role_name in ('admin','lead') or a.assigned_to=public.crm_staff_id());
end;
$$;
revoke all on function public.crm_latest_activity(uuid[]) from public,anon;
grant execute on function public.crm_latest_activity(uuid[]) to authenticated;

-- journey-hold

alter table public.admissions
  add column if not exists crm_held_at timestamptz,
  add column if not exists crm_held_by uuid,
  add column if not exists crm_hold_reason text,
  add column if not exists crm_held_from public.admission_status;

create or replace function public.crm_set_hold(p_id uuid,p_hold boolean,p_reason text default null)
returns boolean language plpgsql security definer set search_path='' as $$
declare
  actor uuid := auth.uid();
  lead public.admissions%rowtype;
  reason_text text := btrim(coalesce(p_reason,''));
begin
  if actor is null or coalesce(public.crm_role(),'') not in ('admin','lead') then
    raise exception 'Team lead or admin required' using errcode='42501';
  end if;
  if p_hold is null or (p_hold and length(reason_text) not between 1 and 500) then
    raise exception 'Enter a hold reason of up to 500 characters' using errcode='22023';
  end if;
  select * into lead from public.admissions where id=p_id for update;
  if not found or lead.archived_at is not null then raise exception 'Enquiry unavailable' using errcode='22023'; end if;
  if (lead.crm_held_at is not null)=p_hold then return false; end if;
  if p_hold and lead.status not in ('new','contacted','processing') then
    raise exception 'Only active enquiries can be held' using errcode='22023';
  end if;
  update public.admissions set
    status=case when p_hold then 'closed'::public.admission_status else lead.crm_held_from end,
    crm_held_at=case when p_hold then clock_timestamp() end,
    crm_held_by=case when p_hold then actor end,
    crm_hold_reason=case when p_hold then reason_text end,
    crm_held_from=case when p_hold then lead.status end
  where id=p_id;
  insert into public.admission_activities(admission_id,actor_user_id,kind,note)
    values(p_id,actor,'note',case when p_hold then 'Placed on hold: '||reason_text else 'Reactivated: '||lead.crm_hold_reason end);
  return true;
end;
$$;
revoke all on function public.crm_set_hold(uuid,boolean,text) from public,anon;
grant execute on function public.crm_set_hold(uuid,boolean,text) to authenticated;

create or replace function public.crm_guard_hold()
returns trigger language plpgsql security invoker set search_path='' as $$
begin
  if tg_op='INSERT' then
    if new.crm_held_at is not null or new.crm_held_by is not null or new.crm_hold_reason is not null or new.crm_held_from is not null then
      raise exception 'Use the CRM hold action' using errcode='42501';
    end if;
  elsif (new.crm_held_at,new.crm_held_by,new.crm_hold_reason,new.crm_held_from) is distinct from
        (old.crm_held_at,old.crm_held_by,old.crm_hold_reason,old.crm_held_from) then
    if current_user <> (select pg_get_userbyid(proowner) from pg_catalog.pg_proc
                           where oid='public.crm_set_hold(uuid,boolean,text)'::regprocedure)
       or auth.uid() is null or coalesce(public.crm_role(),'') not in ('admin','lead') then
      raise exception 'Use the CRM hold action' using errcode='42501';
    end if;
  elsif old.crm_held_at is not null and (new.status,new.next_follow_up_at) is distinct from (old.status,old.next_follow_up_at) then
    raise exception 'Reactivate the enquiry before changing its stage or follow-up' using errcode='42501';
  end if;
  return new;
end;
$$;
drop trigger if exists trg_crm_guard_hold on public.admissions;
create trigger trg_crm_guard_hold before insert or update on public.admissions
  for each row execute function public.crm_guard_hold();

-- smart-assignment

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

-- report-export

create or replace function public.crm_export_report(p_start date default null,p_end date default null)
returns jsonb language plpgsql stable security invoker set search_path='' as $$
begin
  if auth.uid() is null or (coalesce(public.crm_role(),'') not in ('admin','lead') and not public.crm_reporting_access()) then
    raise exception 'Report export requires authorized management access' using errcode='42501';
  end if;
  if public.crm_reporting_access() then return public.crm_management_report(p_start,p_end); end if;
  return public.crm_report_summary(p_start,p_end);
end;
$$;
revoke all on function public.crm_export_report(date,date) from public,anon;
grant execute on function public.crm_export_report(date,date) to authenticated;

-- reminders

create table public.crm_reminder_delivery (
  task_id bigint not null references public.crm_followup_tasks(id),
  staff_id uuid not null,
  kind text not null check (kind in ('due','overdue')),
  state text not null default 'waiting' check (state in ('waiting','sending','sent','failed','cancelled')),
  attempts integer not null default 0,
  next_attempt_at timestamptz not null default now(),
  lease_until timestamptz,
  lease_token uuid,
  delivered_at timestamptz,
  primary key(task_id,staff_id,kind)
);
alter table public.crm_reminder_delivery enable row level security;
revoke all on public.crm_reminder_delivery from public,anon,authenticated;

create or replace function public.crm_lease_reminders(p_advance_minutes integer default 15,p_overdue_minutes integer default 60)
returns table(task_id bigint,staff_id uuid,kind text,lease_token uuid)
language plpgsql security definer set search_path='' as $$
begin
  if p_advance_minutes is null or p_overdue_minutes is null
     or p_advance_minutes not between 0 and 1440 or p_overdue_minutes not between 1 and 10080 then
    raise exception 'Invalid reminder configuration' using errcode='22023';
  end if;
  insert into public.crm_reminder_delivery(task_id,staff_id,kind)
    select t.id,a.assigned_to,event.kind
    from public.crm_followup_tasks t join public.admissions a on a.id=t.admission_id
    join public.staff_members staff on staff.id=a.assigned_to and staff.is_active
    cross join lateral (values ('due', t.scheduled_at-make_interval(mins=>p_advance_minutes)),
      ('overdue',t.scheduled_at+make_interval(mins=>p_overdue_minutes))) event(kind,eligible_at)
    where t.state='pending' and a.archived_at is null and a.status in ('new','contacted','processing')
      and event.eligible_at<=now()
    on conflict on constraint crm_reminder_delivery_pkey do nothing;
  update public.crm_reminder_delivery d set state='cancelled',lease_until=null,lease_token=null
    where (d.state='waiting' or (d.state='sending' and d.lease_until<=now())) and not exists (
      select 1 from public.crm_followup_tasks t join public.admissions a on a.id=t.admission_id
      join public.staff_members staff on staff.id=a.assigned_to and staff.is_active
      where t.id=d.task_id and a.assigned_to=d.staff_id and t.state='pending'
        and a.archived_at is null and a.status in ('new','contacted','processing'));
  update public.crm_reminder_delivery d set state='failed',lease_token=null,lease_until=null
    where d.state='sending' and d.lease_until<=now() and d.attempts>=5;
  return query with ready as (
    select d.task_id,d.staff_id,d.kind from public.crm_reminder_delivery d
      where (d.state='waiting' and d.next_attempt_at<=now()) or (d.state='sending' and d.lease_until<=now())
      order by d.next_attempt_at,d.task_id,d.staff_id,d.kind for update skip locked limit 50
  )
  update public.crm_reminder_delivery d set
    state='sending',attempts=d.attempts+1,lease_until=now()+interval '5 minutes',lease_token=gen_random_uuid()
    from ready r where (d.task_id,d.staff_id,d.kind)=(r.task_id,r.staff_id,r.kind)
    returning d.task_id,d.staff_id,d.kind,d.lease_token;
end;
$$;

create or replace function public.crm_finish_reminder(p_token uuid,p_sent boolean)
returns boolean language plpgsql security definer set search_path='' as $$
begin
  update public.crm_reminder_delivery d set
    state=case when p_sent then 'sent' when d.attempts>=5 then 'failed' else 'waiting' end,
    lease_token=null,lease_until=null,delivered_at=case when p_sent then now() end,
    next_attempt_at=now()+make_interval(mins=>d.attempts*5)
  where d.lease_token=p_token and d.state='sending' and p_sent is not null;
  return found;
end;
$$;
revoke all on function public.crm_lease_reminders(integer,integer),public.crm_finish_reminder(uuid,boolean) from public,anon,authenticated;
grant execute on function public.crm_lease_reminders(integer,integer),public.crm_finish_reminder(uuid,boolean) to service_role;

-- message-queue

create table public.crm_message_templates (
  id bigint generated always as identity primary key,
  template_name text not null check (template_name ~ '^[a-z0-9_]+$'),
  language text not null,
  approved boolean not null default false,
  unique(template_name,language)
);
create table public.crm_message_consent (
  admission_id uuid primary key references public.admissions(id),
  phone text not null,
  opted_in boolean not null,
  changed_at timestamptz not null default now(),
  changed_by uuid not null
);
create table public.crm_message_queue (
  id bigint generated always as identity primary key,
  actor_id uuid not null,
  request_id uuid not null,
  admission_id uuid not null references public.admissions(id),
  template_id bigint not null references public.crm_message_templates(id),
  phone text not null,
  scheduled_at timestamptz not null,
  created_at timestamptz not null default now(),
  state text not null default 'queued' check (state in ('queued','sending','accepted','sent','delivered','read','failed','unknown','cancelled')),
  provider_id text unique,
  attempts integer not null default 0,
  lease_token uuid,
  lease_until timestamptz,
  unique(actor_id,request_id,admission_id)
);
create index crm_message_due on public.crm_message_queue(state,scheduled_at,id);
create table public.crm_message_events (
  event_id text primary key,
  provider_id text not null,
  state text not null check (state in ('sent','delivered','read','failed')),
  applied_at timestamptz
);
create index crm_message_events_provider on public.crm_message_events(provider_id);
alter table public.crm_message_templates enable row level security;
alter table public.crm_message_consent enable row level security;
alter table public.crm_message_queue enable row level security;
alter table public.crm_message_events enable row level security;
revoke all on public.crm_message_templates,public.crm_message_consent,public.crm_message_queue,public.crm_message_events
  from public,anon,authenticated;
grant select on public.crm_message_templates to authenticated;
grant insert,update,delete on public.crm_message_templates to authenticated;
grant select(id,admission_id,template_id,scheduled_at,created_at,state,request_id) on public.crm_message_queue to authenticated;
create policy crm_message_template_read on public.crm_message_templates for select to authenticated using (
  (select public.crm_role())='admin' or (approved and (select public.crm_role()) in ('lead','counsellor')));
create policy crm_message_template_admin on public.crm_message_templates to authenticated
  using ((select public.crm_role())='admin') with check ((select public.crm_role())='admin');
create policy crm_message_queue_read on public.crm_message_queue for select to authenticated using (
  exists(select 1 from public.admissions a where a.id=admission_id and
    ((select public.crm_role()) in ('admin','lead') or
     ((select public.crm_role())='counsellor' and a.assigned_to=(select public.crm_staff_id())))));

create or replace function public.crm_set_message_consent(p_admission uuid,p_opted_in boolean)
returns boolean language plpgsql security definer set search_path='' as $$
declare a public.admissions%rowtype; mobile text;
begin
  if auth.uid() is null or coalesce(public.crm_role(),'') not in ('admin','lead','counsellor') or p_opted_in is null then
    raise exception 'CRM access required' using errcode='42501';
  end if;
  select * into a from public.admissions where id=p_admission for update;
  if not found or a.archived_at is not null or (public.crm_role()='counsellor'
      and (a.assigned_to is null or a.assigned_to is distinct from public.crm_staff_id())) then
    raise exception 'Enquiry unavailable' using errcode='42501';
  end if;
  mobile:=public.crm_normalize_phone(a.phone);
  if mobile is null then raise exception 'Valid mobile required' using errcode='22023'; end if;
  insert into public.crm_message_consent(admission_id,phone,opted_in,changed_by)
    values(a.id,mobile,p_opted_in,auth.uid())
    on conflict(admission_id) do update set phone=excluded.phone,opted_in=excluded.opted_in,
      changed_by=excluded.changed_by,changed_at=clock_timestamp();
  return true;
end;
$$;

create or replace function public.crm_enqueue_messages(p_request uuid,p_ids uuid[],p_template bigint,p_when timestamptz default null)
returns integer language plpgsql security definer set search_path='' as $$
declare changed integer;
begin
  if auth.uid() is null or coalesce(public.crm_role(),'') not in ('admin','lead','counsellor')
     or (public.crm_role()='counsellor' and coalesce(cardinality(p_ids),0)<>1) then
    raise exception 'Messaging access required' using errcode='42501';
  end if;
  if p_request is null or coalesce(cardinality(p_ids),0) not between 1 and 100 or
    not exists(select 1 from public.crm_message_templates where id=p_template and approved) then
    raise exception 'Choose an approved template and 1–100 enquiries' using errcode='22023';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('crm-message:'||auth.uid()::text||':'||p_request::text,0));
  select count(*) into changed from public.crm_message_queue where actor_id=auth.uid() and request_id=p_request;
  if changed>0 then return changed; end if;
  insert into public.crm_message_queue(actor_id,request_id,admission_id,template_id,phone,scheduled_at)
    select distinct on (c.phone) auth.uid(),p_request,a.id,p_template,c.phone,coalesce(p_when,now())
    from public.admissions a join public.crm_message_consent c on c.admission_id=a.id and c.opted_in
    where a.id=any(p_ids) and a.archived_at is null and c.phone=public.crm_normalize_phone(a.phone)
      and (public.crm_role() in ('admin','lead') or a.assigned_to=public.crm_staff_id())
      and not exists(select 1 from public.crm_message_consent denied where denied.phone=c.phone and not denied.opted_in)
    order by c.phone,a.id
    on conflict(actor_id,request_id,admission_id) do nothing;
  select count(*) into changed from public.crm_message_queue where actor_id=auth.uid() and request_id=p_request;
  return changed;
end;
$$;
revoke all on function public.crm_set_message_consent(uuid,boolean),public.crm_enqueue_messages(uuid,uuid[],bigint,timestamptz) from public,anon;
grant execute on function public.crm_set_message_consent(uuid,boolean),public.crm_enqueue_messages(uuid,uuid[],bigint,timestamptz) to authenticated;
create or replace function public.crm_preview_campaign(p_ids uuid[])
returns table(admission_id uuid,eligible boolean)
language plpgsql stable security definer set search_path='' as $$
begin
  if auth.uid() is null or coalesce(public.crm_role(),'') not in ('admin','lead') then
    raise exception 'Campaign access requires an admin or team lead' using errcode='42501';
  end if;
  if coalesce(cardinality(p_ids),0) not between 1 and 100 then
    raise exception 'Choose between 1 and 100 enquiries' using errcode='22023';
  end if;
  return query select a.id,
    a.archived_at is null and c.opted_in is true and c.phone=public.crm_normalize_phone(a.phone)
      and not exists(select 1 from public.crm_message_consent denied where denied.phone=c.phone and not denied.opted_in)
  from public.admissions a left join public.crm_message_consent c on c.admission_id=a.id
  where a.id=any(p_ids);
end;
$$;

create or replace function public.crm_message_history()
returns table(request_id uuid,created_at timestamptz,recipients bigint,delivered bigint,failed bigint)
language plpgsql stable security invoker set search_path='' as $$
begin
  if auth.uid() is null or coalesce(public.crm_role(),'') not in ('admin','lead') then
    raise exception 'Campaign access requires an admin or team lead' using errcode='42501';
  end if;
  return query select q.request_id,min(q.created_at),count(*),
    count(*) filter(where q.state in ('delivered','read')),
    count(*) filter(where q.state in ('failed','unknown'))
  from public.crm_message_queue q group by q.request_id
  order by min(q.created_at) desc,q.request_id limit 25;
end;
$$;
revoke all on function public.crm_preview_campaign(uuid[]),public.crm_message_history() from public,anon;
grant execute on function public.crm_preview_campaign(uuid[]),public.crm_message_history() to authenticated;

-- message-worker

create or replace function public.crm_lease_messages()
returns table(lease_token uuid,"to" text,template_name text,language text)
language plpgsql security definer set search_path='' as $$
begin
  -- Meta transport may have accepted an interrupted request. Reconcile uncertain sends manually.
  update public.crm_message_queue q set state='unknown',lease_token=null,lease_until=null
    where q.state='sending' and q.lease_until<=now();
  update public.crm_message_queue q set state='cancelled'
    where q.state='queued' and q.scheduled_at<=now() and (
      exists(select 1 from public.crm_message_consent c where c.phone=q.phone and not c.opted_in)
      or not exists(select 1 from public.admissions a
        join public.crm_message_consent c on c.admission_id=a.id and c.opted_in and c.phone=q.phone
        where a.id=q.admission_id and a.archived_at is null and public.crm_normalize_phone(a.phone)=q.phone)
      or not exists(select 1 from public.crm_message_templates t where t.id=q.template_id and t.approved));
  return query with ready as (
    select q.id from public.crm_message_queue q where q.state='queued' and q.scheduled_at<=now()
    order by q.scheduled_at,q.id for update skip locked limit 10
  )
  update public.crm_message_queue q set state='sending',lease_token=gen_random_uuid(),
    lease_until=now()+interval '5 minutes',attempts=q.attempts+1
    from ready r,public.crm_message_templates t where q.id=r.id and t.id=q.template_id
    returning q.lease_token,'91'||q.phone,t.template_name,t.language;
end;
$$;

create or replace function public.crm_apply_message_events(p_provider_id text)
returns void language plpgsql security definer set search_path='' as $$
declare message_id bigint; incoming record;
begin
  perform pg_advisory_xact_lock(hashtextextended(p_provider_id,0));
  select id into message_id from public.crm_message_queue where provider_id=p_provider_id for update;
  if not found then return; end if;
  for incoming in select * from public.crm_message_events where provider_id=p_provider_id and applied_at is null
  loop
    update public.crm_message_queue set state=case
      when state='read' or state=incoming.state then state
      when incoming.state='read' or incoming.state='delivered' then incoming.state
      when state='delivered' then state
      when incoming.state='failed' then 'failed'
      when state='accepted' and incoming.state='sent' then 'sent'
      else state end where id=message_id;
    update public.crm_message_events set applied_at=clock_timestamp() where event_id=incoming.event_id;
  end loop;
end;
$$;

create or replace function public.crm_record_message_event(p_event text,p_provider text,p_state text)
returns boolean language plpgsql security definer set search_path='' as $$
begin
  if nullif(p_event,'') is null or nullif(p_provider,'') is null or p_state not in ('sent','delivered','read','failed') then
    raise exception 'Invalid provider event' using errcode='22023';
  end if;
  insert into public.crm_message_events(event_id,provider_id,state)
    values(p_event,p_provider,p_state) on conflict(event_id) do nothing;
  perform public.crm_apply_message_events(p_provider);
  return true;
end;
$$;

create or replace function public.crm_finish_message(p_token uuid,p_provider text,p_outcome text)
returns boolean language plpgsql security definer set search_path='' as $$
declare updated boolean;
begin
  if p_outcome is null or p_outcome not in ('accepted','retry','failed','unknown') or
    (p_outcome='accepted' and nullif(p_provider,'') is null) then
    raise exception 'Invalid delivery result' using errcode='22023';
  end if;
  if p_provider is not null then perform pg_advisory_xact_lock(hashtextextended(p_provider,0)); end if;
  update public.crm_message_queue q set
    state=case when p_outcome='retry' then case when q.attempts<5 then 'queued' else 'failed' end else p_outcome end,
    scheduled_at=case when p_outcome='retry' then now()+make_interval(mins=>q.attempts*5) else q.scheduled_at end,
    provider_id=p_provider,lease_until=null,lease_token=null
    where q.lease_token=p_token and q.state='sending';
  updated:=found;
  if updated and p_provider is not null then perform public.crm_apply_message_events(p_provider); end if;
  return updated;
end;
$$;
revoke all on function public.crm_lease_messages(),public.crm_apply_message_events(text),
  public.crm_record_message_event(text,text,text),public.crm_finish_message(uuid,text,text) from public,anon,authenticated;
grant execute on function public.crm_lease_messages(),public.crm_record_message_event(text,text,text),
  public.crm_finish_message(uuid,text,text) to service_role;

-- enrolment-link

create table public.crm_enrolment_links (
  admission_id uuid primary key references public.admissions(id),
  student_id uuid not null unique references public.students(id),
  linked_at timestamptz not null default clock_timestamp(),
  linked_by uuid not null
);
alter table public.crm_enrolment_links enable row level security;
revoke all on public.crm_enrolment_links from public,anon,authenticated;
grant select(admission_id,linked_at) on public.crm_enrolment_links to authenticated;
create policy crm_enrolment_read on public.crm_enrolment_links for select to authenticated using (
  exists(select 1 from public.admissions a where a.id=admission_id and a.archived_at is null
    and ((select public.crm_role()) in ('admin','lead') or
      ((select public.crm_role())='counsellor' and a.assigned_to=(select public.crm_staff_id()))))
);

create or replace function public.crm_link_enrolment(p_admission uuid,p_student_uid text)
returns boolean language plpgsql security definer set search_path='' as $$
declare lead public.admissions%rowtype; student public.students%rowtype; existing uuid;
begin
  if auth.uid() is null or public.crm_role() is distinct from 'admin' then
    raise exception 'Admin access required to confirm enrolment' using errcode='42501';
  end if;
  if length(btrim(coalesce(p_student_uid,''))) not between 1 and 100 then
    raise exception 'Enter the existing student UID' using errcode='22023';
  end if;
  select * into lead from public.admissions where id=p_admission for update;
  if not found or lead.archived_at is not null or lead.status<>'approved' then
    raise exception 'Confirm the admission first' using errcode='22023';
  end if;
  select * into student from public.students where student_uid=btrim(p_student_uid) and is_active for update;
  if not found or public.crm_normalize_phone(lead.phone) is null or
    public.crm_normalize_phone(lead.phone) is distinct from public.crm_normalize_phone(student.phone) or
    lower(regexp_replace(btrim(lead.student_name),'\s+',' ','g')) is distinct from
    lower(regexp_replace(btrim(student.full_name),'\s+',' ','g')) then
    raise exception 'No active student matches this admission and UID' using errcode='22023';
  end if;
  select student_id into existing from public.crm_enrolment_links where admission_id=p_admission;
  if found then
    if existing=student.id then return false; end if;
    raise exception 'This admission is already linked' using errcode='23505';
  end if;
  insert into public.crm_enrolment_links(admission_id,student_id,linked_by) values(p_admission,student.id,auth.uid());
  insert into public.admission_activities(admission_id,kind,actor_user_id,note)
    values(p_admission,'note',auth.uid(),'Enrolment linked to an existing student record.');
  return true;
end;
$$;
revoke all on function public.crm_link_enrolment(uuid,text) from public,anon;
grant execute on function public.crm_link_enrolment(uuid,text) to authenticated;

create or replace function public.crm_journey_milestones(p_admission uuid)
returns table(step text,occurred_at timestamptz,employee text)
language sql stable security invoker set search_path='' as $$
  with evidence as (
    select case
      when e.kind::text='created' then 'received'
      when e.kind::text='call' and e.outcome in ('connected','call_back') then 'contact'
      when e.kind::text='visit' or (e.kind::text='stage' and e.outcome='processing') then 'counselling'
      when e.kind::text='demo' then 'demo'
      when e.kind::text='stage' and e.outcome='approved' then 'confirmed'
    end as milestone,e.created_at,e.actor_name,e.id
    from public.admission_activities e join public.admissions a on a.id=e.admission_id
    where a.id=p_admission and a.archived_at is null and auth.uid() is not null
      and (public.crm_role() in ('admin','lead') or (public.crm_role()='counsellor' and a.assigned_to=public.crm_staff_id()))
  )
  select distinct on (milestone) milestone,created_at,actor_name
    from evidence where milestone is not null order by milestone,created_at desc,id desc
$$;
revoke all on function public.crm_journey_milestones(uuid) from public,anon;
grant execute on function public.crm_journey_milestones(uuid) to authenticated;

-- sage-compatibility

create or replace function public.crm_sage_to_lead(p_registration uuid)
returns void language plpgsql security definer set search_path='' as $$
declare
  r public.talent_hunt_registrations;
  mobile text;
  student text;
  linked public.admissions%rowtype;
  previous_sync text;
begin
  select * into r from public.talent_hunt_registrations where id=p_registration;
  if not found then return; end if;
  mobile:=public.crm_normalize_phone(r.whatsapp_number);
  if mobile is null then return; end if;
  student:=left(coalesce(nullif(btrim(r.student_name),''),'SAGE student'),120);
  perform pg_advisory_xact_lock(hashtextextended('crm-mobile:'||mobile,0));

  select * into linked from public.admissions where sage_registration_id=r.id
    order by created_at,id limit 1 for update;
  if found then
    if linked.archived_at is null then
      update public.admissions set message=public.crm_sage_message(r),
        school_name=coalesce(school_name,left(r.school_name,200))
      where id=linked.id and message like 'SAGE Talent Hunt registration%'
        and (message is distinct from public.crm_sage_message(r) or (school_name is null and r.school_name is not null));
    end if;
    return;
  end if;

  select * into linked from public.admissions
    where public.crm_normalize_phone(phone)=mobile
      and lower(regexp_replace(btrim(student_name),'\s+',' ','g'))=
          lower(regexp_replace(btrim(student),'\s+',' ','g'))
    order by (archived_at is not null),created_at,id limit 1 for update;
  if found then
    -- Archived enquiries and existing registration links are immutable.
    if linked.archived_at is not null or linked.sage_registration_id is not null then return; end if;
    update public.admissions set sage_registration_id=r.id,
      student_class=coalesce(student_class,r.student_class),school_name=coalesce(school_name,left(r.school_name,200))
      where id=linked.id;
    insert into public.admission_activities(admission_id,actor_name,kind,note)
      values(linked.id,'SAGE','note',public.crm_sage_message(r));
    return;
  end if;
  previous_sync:=coalesce(current_setting('sir.crm_sync',true),'off');
  perform set_config('sir.crm_sync','on',true);
  insert into public.admissions(student_name,phone,school_name,student_class,course_interest,message,
      source,sage_registration_id,created_at,updated_at)
    values(student,mobile,left(r.school_name,200),r.student_class,'SAGE Talent Hunt',public.crm_sage_message(r),
      'talent_hunt',r.id,coalesce(r.created_at,now()),now());
  perform set_config('sir.crm_sync',previous_sync,true);
end;
$$;
revoke all on function public.crm_sage_to_lead(uuid) from public,anon,authenticated;
-- Registration deletion must never permanently delete CRM history.
-- Retain the enquiry and detach the deleted registration on active records.
-- Archived records remain immutable; their historical registration ID is retained.
create or replace function public.crm_on_sage_registration()
returns trigger language plpgsql security definer set search_path='' as $sage_trigger$
begin
  begin
    if tg_op = 'DELETE' then
      update public.admissions
        set sage_registration_id=null
        where sage_registration_id=old.id and archived_at is null;
    else
      perform public.crm_sage_to_lead(new.id);
    end if;
  exception when others then
    perform set_config('sir.crm_sync','off',true);
    raise warning 'CRM sync failed for a SAGE registration: %', sqlerrm;
  end;
  return null;
end;
$sage_trigger$;
revoke all on function public.crm_on_sage_registration() from public,anon,authenticated;

-- message-inbox

create table public.crm_message_inbound (
  provider_id text primary key,
  admission_id uuid references public.admissions(id),
  phone text not null,
  body text,
  media_type text,
  media_id text,
  received_at timestamptz not null default clock_timestamp()
);
create index crm_message_inbound_profile on public.crm_message_inbound(admission_id,received_at desc);
alter table public.crm_message_inbound enable row level security;
revoke all on public.crm_message_inbound from public,anon,authenticated;
grant select(admission_id,body,media_type,received_at) on public.crm_message_inbound to authenticated;
create policy crm_message_inbound_read on public.crm_message_inbound for select to authenticated using (
  (admission_id is null and (select public.crm_role())='admin') or
  exists(select 1 from public.admissions a where a.id=admission_id and a.archived_at is null and
    ((select public.crm_role()) in ('admin','lead') or
     ((select public.crm_role())='counsellor' and a.assigned_to=(select public.crm_staff_id()))))
);

create or replace function public.crm_record_inbound(p_id text,p_phone text,p_body text,p_media_type text default null,p_media_id text default null)
returns boolean language plpgsql security definer set search_path='' as $$
declare
  mobile text:=public.crm_normalize_phone(p_phone);
  lead uuid;
  matches uuid[];
begin
  if length(coalesce(p_id,'')) not between 1 and 250 or mobile is null then
    raise exception 'Invalid inbound message' using errcode='22023';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('crm-mobile:'||mobile,0));
  select array_agg(a.id) into matches from public.admissions a
    where a.archived_at is null and public.crm_normalize_phone(a.phone)=mobile;
  if cardinality(matches)=1 then lead:=matches[1]; end if;
  insert into public.crm_message_inbound(provider_id,admission_id,phone,body,media_type,media_id)
    values(p_id,lead,mobile,left(p_body,4096),left(p_media_type,24),left(p_media_id,250))
    on conflict(provider_id) do nothing;
  return found;
end;
$$;
revoke all on function public.crm_record_inbound(text,text,text,text,text) from public,anon,authenticated;
grant execute on function public.crm_record_inbound(text,text,text,text,text) to service_role;

-- write-retries

-- Apply after the current 23 migrations. The original assignment trigger remains the insert entry point.
create or replace function public.crm_validate_assignee()
returns trigger language plpgsql security definer set search_path='' as $$
declare role_name text:=public.crm_role();
begin
  if tg_op='INSERT' then
    if new.assigned_to is not null and coalesce(role_name,'') not in ('admin','lead','counsellor') then
      raise exception 'Caller cannot specify a counsellor' using errcode='42501';
    end if;
  elsif new.assigned_to is not distinct from old.assigned_to then
    return new;
  elsif coalesce(role_name,'') not in ('admin','lead') and not (
    coalesce(role_name,'')='counsellor' and old.assigned_to is null and new.assigned_to is not null
    and new.assigned_to is not distinct from public.crm_staff_id()
  ) then
    raise exception 'Caller cannot change counsellor assignment' using errcode='42501';
  end if;
  if new.assigned_to is not null and not public.crm_assignment_candidate(new.assigned_to) then
    raise exception 'Select an active, available counsellor' using errcode='22023';
  end if;
  return new;
end;
$$;
revoke all on function public.crm_validate_assignee() from public,anon,authenticated;
-- Before the original insert sanitizer and assignment handler, so this only checks caller-supplied ownership.
create trigger crm_validate_assignee before insert or update of assigned_to on public.admissions
  for each row execute function public.crm_validate_assignee();

create table public.crm_enquiry_requests (
  actor_id uuid not null,
  request_id uuid not null,
  admission_id uuid not null references public.admissions(id),
  primary key(actor_id,request_id)
);
alter table public.crm_enquiry_requests enable row level security;
revoke all on public.crm_enquiry_requests from public,anon,authenticated;

create or replace function public.crm_save_enquiry_retry(p_request uuid,p_record jsonb)
returns uuid language plpgsql security definer set search_path='' as $$
declare
  actor uuid:=auth.uid();
  result uuid;
  item public.admissions%rowtype;
begin
  if actor is null or coalesce(public.crm_role(),'') not in ('admin','lead','counsellor') then
    raise exception 'CRM access required' using errcode='42501';
  end if;
  if p_request is null or jsonb_typeof(p_record) is distinct from 'object' then
    raise exception 'Valid enquiry and request ID required' using errcode='22023';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('crm-enquiry:'||actor::text||':'||p_request::text,0));
  select admission_id into result from public.crm_enquiry_requests where actor_id=actor and request_id=p_request;
  if found then return result; end if;
  item:=jsonb_populate_record(null::public.admissions,p_record);
  item.student_name:=btrim(coalesce(item.student_name,''));
  if length(item.student_name) not between 1 and 120 or public.crm_normalize_phone(item.phone) is null
     or coalesce(item.source::text,'') not in ('walk_in','phone','whatsapp','school_event','referral','social_ads','other')
     or coalesce(item.priority::text,'') not in ('hot','warm','normal','cold')
     or (public.crm_role()='counsellor' and item.assigned_to is not null) then
    raise exception 'Invalid enquiry details' using errcode='22023';
  end if;
  insert into public.admissions(student_name,parent_name,phone,email,student_class,course_interest,school_name,
    source,priority,message,next_follow_up_at,alternate_mobile,tehsil,village_city,assigned_to)
  values(item.student_name,item.parent_name,item.phone,item.email,item.student_class,item.course_interest,item.school_name,
    item.source,item.priority,item.message,item.next_follow_up_at,item.alternate_mobile,item.tehsil,item.village_city,item.assigned_to)
  returning id into result;
  insert into public.crm_enquiry_requests(actor_id,request_id,admission_id) values(actor,p_request,result);
  return result;
end;
$$;
revoke all on function public.crm_save_enquiry_retry(uuid,jsonb) from public,anon;
grant execute on function public.crm_save_enquiry_retry(uuid,jsonb) to authenticated;
create table public.crm_detail_requests (
  actor_id uuid not null,
  request_id uuid not null,
  admission_id uuid not null references public.admissions(id),
  primary key(actor_id,request_id)
);
alter table public.crm_detail_requests enable row level security;
revoke all on public.crm_detail_requests from public,anon,authenticated;

create or replace function public.crm_save_details_retry(p_request uuid,p_id uuid,p_revision timestamptz,p_patch jsonb)
returns uuid language plpgsql security definer set search_path='' as $$
declare
  actor uuid:=auth.uid();
  role_name text:=public.crm_role();
  original public.admissions%rowtype;
  edited public.admissions%rowtype;
  receipt uuid;
begin
  if actor is null or coalesce(role_name,'') not in ('admin','lead','counsellor') then
    raise exception 'CRM access required' using errcode='42501';
  end if;
  if p_request is null or p_id is null or p_revision is null or jsonb_typeof(p_patch) is distinct from 'object' then
    raise exception 'Valid edit and revision required' using errcode='22023';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('crm-edit:'||actor::text||':'||p_request::text,0));
  select admission_id into receipt from public.crm_detail_requests where actor_id=actor and request_id=p_request;
  if found then
    if receipt=p_id then return receipt; end if;
    raise exception 'Request ID has already been used' using errcode='22023';
  end if;
  select * into original from public.admissions where id=p_id for update;
  if not found or original.archived_at is not null or (role_name='counsellor' and
      (original.assigned_to is null or original.assigned_to is distinct from public.crm_staff_id())) then
    raise exception 'Enquiry unavailable' using errcode='42501';
  end if;
  if original.updated_at is distinct from p_revision then return null; end if;
  edited:=jsonb_populate_record(original,p_patch);
  if role_name='counsellor' then edited.assigned_to:=original.assigned_to; end if;
  update public.admissions set status=edited.status,priority=edited.priority,lost_reason=edited.lost_reason,
    student_class=edited.student_class,course_interest=edited.course_interest,parent_name=edited.parent_name,
    assigned_to=edited.assigned_to,
    next_follow_up_at=case when edited.status in ('new','contacted','processing') then original.next_follow_up_at end
    where id=p_id;
  insert into public.crm_detail_requests(actor_id,request_id,admission_id) values(actor,p_request,p_id);
  return p_id;
end;
$$;
revoke all on function public.crm_save_details_retry(uuid,uuid,timestamptz,jsonb) from public,anon;
grant execute on function public.crm_save_details_retry(uuid,uuid,timestamptz,jsonb) to authenticated;

-- inbox-resolution

alter table public.crm_message_inbound
  add column inbox_key uuid not null default gen_random_uuid() unique,
  add column resolved_at timestamptz,
  add column resolved_by uuid;
grant select(inbox_key) on public.crm_message_inbound to authenticated;

create or replace function public.crm_resolve_inbound(p_message uuid,p_admission uuid)
returns boolean language plpgsql security definer set search_path='' as $$
declare entry public.crm_message_inbound%rowtype; lead public.admissions%rowtype;
begin
  if auth.uid() is null or public.crm_role() is distinct from 'admin' then
    raise exception 'Admin access required' using errcode='42501';
  end if;
  select * into entry from public.crm_message_inbound where inbox_key=p_message for update;
  if not found then raise exception 'Message unavailable' using errcode='22023'; end if;
  if entry.admission_id=p_admission then return false; end if;
  if entry.admission_id is not null then raise exception 'Message has already been linked' using errcode='22023'; end if;
  select * into lead from public.admissions where id=p_admission for share;
  if not found or lead.archived_at is not null or public.crm_normalize_phone(lead.phone) is distinct from entry.phone then
    raise exception 'Choose an active enquiry with the same mobile number' using errcode='22023';
  end if;
  update public.crm_message_inbound set admission_id=p_admission,resolved_by=auth.uid(),resolved_at=clock_timestamp()
    where inbox_key=p_message;
  return true;
end;
$$;

create or replace function public.crm_inbound_candidates(p_message uuid)
returns table(id uuid,student_name text)
language plpgsql stable security definer set search_path='' as $$
begin
  if auth.uid() is null or public.crm_role() is distinct from 'admin' then
    raise exception 'Admin access required' using errcode='42501';
  end if;
  return query select a.id,a.student_name::text from public.crm_message_inbound m join public.admissions a
    on public.crm_normalize_phone(a.phone)=m.phone and a.archived_at is null
    where m.inbox_key=p_message and m.admission_id is null order by a.created_at,a.id limit 50;
end;
$$;

-- Only the service gateway may read provider identifiers. The caller role travels as a JWT to the gateway separately.
create or replace function public.crm_media_for_actor(p_message uuid,p_actor uuid,p_role text,p_staff uuid)
returns text language sql stable security definer set search_path='' as $$
  select m.media_id from public.crm_message_inbound m left join public.admissions a on a.id=m.admission_id
  where m.inbox_key=p_message and p_actor is not null and m.media_id is not null
    and ((m.admission_id is null and p_role='admin') or
      (a.id is not null and a.archived_at is null and
        (p_role in ('admin','lead') or (p_role='counsellor' and a.assigned_to=p_staff))))
$$;
revoke all on function public.crm_resolve_inbound(uuid,uuid),public.crm_inbound_candidates(uuid) from public,anon;
grant execute on function public.crm_resolve_inbound(uuid,uuid),public.crm_inbound_candidates(uuid) to authenticated;
revoke all on function public.crm_media_for_actor(uuid,uuid,text,uuid) from public,anon,authenticated;
grant execute on function public.crm_media_for_actor(uuid,uuid,text,uuid) to service_role;
