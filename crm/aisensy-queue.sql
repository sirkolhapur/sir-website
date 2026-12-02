begin;
-- Keep existing Meta functions unchanged; operator must select one transport.
-- PL/pgSQL statement boundaries ensure leased rows are visible to the subsequent query.
create or replace function public.crm_lease_aisensy_messages()
returns table(lease_token uuid,"to" text,template_name text,language text,student_name text,parent_name text,course_interest text)
language plpgsql security definer set search_path='' as $$
declare j record;
begin
  -- Cancel expired SAGE invitations before leasing, including deferred retries.
  update public.crm_message_queue q set state='cancelled'
    where q.state='queued' and clock_timestamp() >= timestamptz '2026-12-20 11:00:00+05:30'
      and exists(select 1 from public.crm_message_templates t where t.id=q.template_id and t.template_name='sir_sage_scholarship_invite');
  for j in select * from public.crm_lease_messages() loop
    if j.template_name='sir_sage_scholarship_invite' and clock_timestamp() >= timestamptz '2026-12-20 11:00:00+05:30' then
      update public.crm_message_queue q set state='cancelled',lease_token=null,lease_until=null where q.lease_token=j.lease_token and q.state='sending';
      continue;
    end if;
    return query select j.lease_token,j."to",j.template_name,j.language,a.student_name::text,a.parent_name::text,a.course_interest::text
      from public.crm_message_queue q join public.admissions a on a.id=q.admission_id
      where q.lease_token=j.lease_token;
  end loop;
end;
$$;
create or replace function public.crm_finish_aisensy_message(p_token uuid,p_outcome text)
returns boolean language plpgsql security definer set search_path='' as $$
begin
  if p_outcome is null or p_outcome not in ('accepted','retry','failed','unknown') then
    raise exception 'Invalid delivery result' using errcode='22023';
  end if;
  if p_outcome<>'accepted' then
    return public.crm_finish_message(p_token,null,p_outcome);
  end if;
  update public.crm_message_queue set state='accepted',provider_id=null,lease_token=null,lease_until=null
    where lease_token=p_token and state='sending';
  return found;
end;
$$;
revoke all on function public.crm_lease_aisensy_messages(),public.crm_finish_aisensy_message(uuid,text) from public,anon,authenticated;
grant execute on function public.crm_lease_aisensy_messages(),public.crm_finish_aisensy_message(uuid,text) to service_role;
commit;
