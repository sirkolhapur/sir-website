begin;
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
commit;
