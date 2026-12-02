begin;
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
commit;
