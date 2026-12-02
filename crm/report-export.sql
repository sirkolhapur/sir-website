begin;
create or replace function public.crm_export_report(p_start date default null,p_end date default null)
returns jsonb language plpgsql stable security invoker set search_path='' as $$
begin
  if auth.uid() is null or (coalesce(public.crm_role(),'') not in ('admin','lead') and not public.crm_reporting_access()) then
    raise exception 'Report export requires authorized management access' using errcode='42501';
  end if;
  if public.crm_reporting_access() then return public.crm_management_report(p_start,p_end); end if;
  return public.crm_report_summary(p_start,p_end);
end;
$$;
revoke all on function public.crm_export_report(date,date) from public,anon;
grant execute on function public.crm_export_report(date,date) to authenticated;
commit;
