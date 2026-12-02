begin;
create index if not exists crm_activity_report_period on public.admission_activities(created_at desc);
create or replace function public.crm_report_summary(p_start date default null,p_end date default null)
returns jsonb language plpgsql stable security invoker set search_path='' as $$
declare
  role_name text := public.crm_role();
  staff uuid := public.crm_staff_id();
  results jsonb;
begin
  if role_name is null and public.crm_reporting_access() then role_name:='management'; end if;
  if auth.uid() is null or role_name is null or role_name not in ('admin','lead','counsellor','management') then
    raise exception 'CRM access required' using errcode='42501';
  end if;
  if p_start is not null and p_end is not null and p_start>p_end then
    raise exception 'Start date must be on or before end date' using errcode='22023';
  end if;
  with filtered as materialized (
    select * from public.admissions
    where archived_at is null
      and (role_name in ('admin','lead','management') or assigned_to=staff)
      and (p_start is null or created_at >= p_start::timestamp at time zone 'Asia/Kolkata')
      and (p_end is null or created_at < (p_end+1)::timestamp at time zone 'Asia/Kolkata')
  ), grouped as (
    select dimension, label, count(*) as total, count(*) filter(where status='approved') as admitted
    from filtered f cross join lateral (values
      ('stage',f.status::text),('source',to_jsonb(f)->>'source'),
      ('counsellor',f.assigned_to::text),('school',to_jsonb(f)->>'school_name'),
      ('tehsil',to_jsonb(f)->>'tehsil'),('course',to_jsonb(f)->>'course_interest'),
      ('lost_reason',case when f.status='rejected' then coalesce(f.lost_reason,'Unknown') end)
    ) groups(dimension,label)
    where nullif(label,'') is not null
    group by dimension,label
  ), daily_activity as (
    select (e.created_at at time zone 'Asia/Kolkata')::date as day,
      e.actor_user_id, max(nullif(to_jsonb(e)->>'actor_name','')) as employee,
      count(*) as total,
      count(*) filter(where e.kind::text='call') as calls
    from public.admission_activities e
    join public.admissions a on a.id=e.admission_id and a.archived_at is null
    where (role_name in ('admin','lead','management') or (e.actor_user_id=auth.uid() and a.assigned_to=staff))
      and e.created_at >= coalesce(p_start,coalesce(p_end,(now() at time zone 'Asia/Kolkata')::date)-29)::timestamp at time zone 'Asia/Kolkata'
      and (p_end is null or e.created_at < (p_end+1)::timestamp at time zone 'Asia/Kolkata')
    group by 1,e.actor_user_id order by 1 desc,total desc,e.actor_user_id limit 50
  ), ranked as (
    select *, row_number() over(partition by dimension order by total desc,label) as rank,
      count(*) over(partition by dimension) as group_count from grouped
  )
  select jsonb_build_object(
    'total',count(*),
    'contacted',count(*) filter(where last_contacted_at is not null),
    'interested',count(*) filter(where interest::text='interested'),
    'admitted',count(*) filter(where status='approved'),
    'pending',count(*) filter(where status in ('new','contacted','processing') and next_follow_up_at is not null),
    'overdue',count(*) filter(where status in ('new','contacted','processing') and next_follow_up_at<now()),
    'confirmed_in_period', (select count(*) from public.admissions a
      where a.archived_at is null and a.admission_confirmed_at is not null
        and (role_name in ('admin','lead','management') or a.assigned_to=staff)
        and (p_start is null or a.admission_confirmed_at>=p_start::timestamp at time zone 'Asia/Kolkata')
        and (p_end is null or a.admission_confirmed_at<(p_end+1)::timestamp at time zone 'Asia/Kolkata')),
    'followups_completed', (select count(*) from public.crm_followup_tasks t
      join public.admissions a on a.id=t.admission_id and a.archived_at is null
      where t.state='completed' and (role_name in ('admin','lead','management') or t.closed_by=auth.uid())
        and (p_start is null or t.closed_at>=p_start::timestamp at time zone 'Asia/Kolkata')
        and (p_end is null or t.closed_at<(p_end+1)::timestamp at time zone 'Asia/Kolkata')),
    'daily_activity',coalesce((select jsonb_agg(to_jsonb(d) order by day desc,total desc,actor_user_id) from daily_activity d),'[]'::jsonb),
    'groups',coalesce((select jsonb_agg(to_jsonb(r) order by dimension,rank) from ranked r where rank<=50),'[]'::jsonb)
  ) into results from filtered;
  return results;
end;
$$;
revoke all on function public.crm_report_summary(date,date) from public,anon;
grant execute on function public.crm_report_summary(date,date) to authenticated;
create or replace function public.crm_management_report(p_start date default null,p_end date default null)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  if not public.crm_reporting_access() then raise exception 'Management analytics access required' using errcode='42501'; end if;
  return public.crm_report_summary(p_start,p_end);
end;
$$;
revoke all on function public.crm_management_report(date,date) from public,anon;
grant execute on function public.crm_management_report(date,date) to authenticated;
commit;
