begin;
create or replace function public.crm_report_summary(p_start date default null,p_end date default null)
returns jsonb language plpgsql stable security invoker set search_path='' as $$
declare
  role_name text := public.crm_role();
  staff uuid := public.crm_staff_id();
  results jsonb;
begin
  if auth.uid() is null or role_name is null or role_name not in ('admin','lead','counsellor') then
    raise exception 'CRM access required' using errcode='42501';
  end if;
  if p_start is not null and p_end is not null and p_start>p_end then
    raise exception 'Start date must be on or before end date' using errcode='22023';
  end if;
  with filtered as materialized (
    select * from public.admissions
    where archived_at is null
      and (role_name in ('admin','lead') or assigned_to=staff)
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
    'groups',coalesce((select jsonb_agg(to_jsonb(r) order by dimension,rank) from ranked r where rank<=50),'[]'::jsonb)
  ) into results from filtered;
  return results;
end;
$$;
revoke all on function public.crm_report_summary(date,date) from public,anon;
grant execute on function public.crm_report_summary(date,date) to authenticated;
commit;
