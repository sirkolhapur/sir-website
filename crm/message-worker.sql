begin;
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
commit;
