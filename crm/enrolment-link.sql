begin;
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
commit;

begin;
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
commit;
