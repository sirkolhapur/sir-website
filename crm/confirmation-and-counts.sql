begin;
alter table public.admissions add column if not exists admission_confirmed_at timestamptz;

create or replace function public.crm_set_confirmation_time()
returns trigger language plpgsql security invoker set search_path='' as $$
begin
  if tg_op='INSERT' then
    new.admission_confirmed_at := case when new.status='approved' then clock_timestamp() end;
  elsif old.status is distinct from new.status and new.status='approved' then
    new.admission_confirmed_at := clock_timestamp();
  else
    new.admission_confirmed_at := old.admission_confirmed_at;
  end if;
  return new;
end;
$$;
drop trigger if exists trg_crm_set_confirmation_time on public.admissions;
create trigger trg_crm_set_confirmation_time before insert or update on public.admissions
  for each row execute function public.crm_set_confirmation_time();

create index if not exists crm_active_followups
  on public.admissions(next_follow_up_at,id) where archived_at is null and status in ('new','contacted','processing');
create index if not exists crm_active_stage_created
  on public.admissions(status,created_at desc,id desc) where archived_at is null;
create index if not exists crm_student_activity_order
  on public.admission_activities(admission_id,created_at desc,id desc);

create or replace function public.crm_dashboard_counts_v1()
returns jsonb language plpgsql stable security invoker set search_path='' as $$
declare
  role_name text := public.crm_role();
  staff uuid := public.crm_staff_id();
  day_start timestamptz := date_trunc('day',now() at time zone 'Asia/Kolkata') at time zone 'Asia/Kolkata';
  month_start timestamptz := date_trunc('month',now() at time zone 'Asia/Kolkata') at time zone 'Asia/Kolkata';
  next_month timestamptz := (date_trunc('month',now() at time zone 'Asia/Kolkata') + interval '1 month') at time zone 'Asia/Kolkata';
  totals jsonb;
begin
  if auth.uid() is null or role_name is null or role_name not in ('admin','lead','counsellor') then
    raise exception 'CRM access required' using errcode='42501';
  end if;
  select jsonb_build_object(
    'total',count(*),
    'new',count(*) filter(where status='new'),
    'interested',count(*) filter(where interest::text='interested'),
    'thinking',count(*) filter(where interest::text='maybe'),
    'not_interested',count(*) filter(where interest::text='not_interested'),
    'admitted',count(*) filter(where status='approved'),
    'open', count(*) filter(where status in ('new','contacted','processing')),
    'today', count(*) filter(where status in ('new','contacted','processing') and next_follow_up_at>=day_start and next_follow_up_at<day_start+interval '24 hours'),
    'overdue', count(*) filter(where status in ('new','contacted','processing') and next_follow_up_at<now()),
    'fresh', count(*) filter(where status='new' and last_contacted_at is null),
    'approved_month', count(*) filter(where status='approved' and admission_confirmed_at>=month_start and admission_confirmed_at<next_month),
    'unknown_confirmation_date', count(*) filter(where status='approved' and admission_confirmed_at is null)
  ) into totals from public.admissions
  where archived_at is null and (role_name in ('admin','lead') or assigned_to=staff);
  return totals;
end;
$$;
revoke all on function public.crm_dashboard_counts_v1() from public,anon;
grant execute on function public.crm_dashboard_counts_v1() to authenticated;
commit;
