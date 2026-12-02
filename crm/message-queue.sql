begin;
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
commit;
