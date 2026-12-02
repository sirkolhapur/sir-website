begin;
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
commit;
