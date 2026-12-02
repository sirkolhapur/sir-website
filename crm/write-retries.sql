begin;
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
commit;
