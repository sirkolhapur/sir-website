begin;
-- Standalone scheduling must not mark a call or complete an existing task.
create or replace function public.crm_schedule_followup_v1(p_request uuid,p_id uuid,p_revision timestamptz,p_next timestamptz)
returns uuid language plpgsql security definer set search_path='' as $$
declare
  actor uuid:=auth.uid();
  role_name text:=public.crm_role();
  staff uuid:=public.crm_staff_id();
  lead public.admissions%rowtype;
  receipt uuid;
begin
  if actor is null or coalesce(role_name,'') not in ('admin','lead','counsellor') then
    raise exception 'CRM access required' using errcode='42501';
  end if;
  if p_request is null or p_id is null or p_revision is null then
    raise exception 'Valid request and revision required' using errcode='22023';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('crm-followup:'||actor::text||':'||p_request::text,0));
  select * into lead from public.admissions where id=p_id for update;
  if not found or lead.archived_at is not null or
      (role_name='counsellor' and (staff is null or lead.assigned_to is distinct from staff)) then
    raise exception 'Enquiry unavailable' using errcode='42501';
  end if;
  select admission_id into receipt from public.admission_activities
    where actor_user_id=actor and crm_request_id=p_request and kind='note';
  if found then
    if receipt=p_id then return receipt; end if;
    raise exception 'Request already used' using errcode='22023';
  end if;
  if lead.status not in ('new','contacted','processing') or lead.crm_held_at is not null then
    raise exception 'Only active enquiries can be scheduled' using errcode='22023';
  end if;
  if lead.updated_at is distinct from p_revision then return null; end if;
  if p_next is not null and p_next<=now() then
    raise exception 'Choose a future follow-up time' using errcode='22023';
  end if;
  if lead.next_follow_up_at is distinct from p_next then
    update public.admissions set next_follow_up_at=p_next where id=p_id;
  end if;
  insert into public.admission_activities(admission_id,actor_user_id,kind,note,crm_request_id)
    values(p_id,actor,'note',case when p_next is null then 'Follow-up cleared'
      else 'Follow-up scheduled: '||to_char(p_next at time zone 'Asia/Kolkata','DD Mon YYYY, HH12:MI AM')||' IST' end,p_request);
  return p_id;
end;
$$;
revoke all on function public.crm_schedule_followup_v1(uuid,uuid,timestamptz,timestamptz) from public,anon;
grant execute on function public.crm_schedule_followup_v1(uuid,uuid,timestamptz,timestamptz) to authenticated;
commit;
