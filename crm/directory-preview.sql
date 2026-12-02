begin;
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
commit;
