begin;
create or replace function public.crm_dashboard_counts_v1()
returns jsonb language plpgsql stable security invoker set search_path='' as $$
declare result jsonb; v_role text; v_staff uuid; v_day timestamptz; v_month timestamptz;
begin
 v_role:=public.crm_role(); v_staff:=public.crm_staff_id();
 if auth.uid() is null or v_role is null or v_role not in ('admin','lead','counsellor') then raise exception 'CRM access required' using errcode='42501'; end if;
 v_day:=date_trunc('day',now() at time zone 'Asia/Kolkata') at time zone 'Asia/Kolkata';
 v_month:=date_trunc('month',now() at time zone 'Asia/Kolkata') at time zone 'Asia/Kolkata';
 select jsonb_build_object(
 'open',count(*) filter(where mine and status in ('new','contacted','processing')),
 'today',count(*) filter(where mine and status in ('new','contacted','processing') and next_follow_up_at>=v_day and next_follow_up_at<v_day+interval '24 hours'),
 'overdue',count(*) filter(where mine and status in ('new','contacted','processing') and next_follow_up_at<now()),
 'fresh',count(*) filter(where status='new' and last_contacted_at is null),
 'approved_updated_month',count(*) filter(where mine and status='approved' and updated_at>=v_month)
 ) into result from (select a.*, (v_role in ('admin','lead') or a.assigned_to=v_staff) as mine from public.admissions a where archived_at is null) x;
 return result;
end;
$$;
revoke all on function public.crm_dashboard_counts_v1() from public,anon;
grant execute on function public.crm_dashboard_counts_v1() to authenticated;
commit;
