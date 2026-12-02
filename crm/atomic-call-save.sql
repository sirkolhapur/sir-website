begin;
alter table public.admission_activities add column if not exists crm_request_id uuid;
create unique index if not exists crm_activity_request_unique on public.admission_activities(actor_user_id, crm_request_id) where crm_request_id is not null;
create or replace function public.crm_save_call_v1(p_admission_id uuid,p_request_id uuid,p_outcome text,p_note text,p_interest text,p_next timestamptz,p_lost boolean)
returns bigint language plpgsql security invoker set search_path = '' as $$
declare v_actor uuid := auth.uid(); v_role text := public.crm_role(); v_staff uuid := public.crm_staff_id(); v_lead public.admissions%rowtype; v_id bigint;
begin
 if v_actor is null or v_role is null or v_role not in ('admin','lead','counsellor') then raise exception 'CRM access required' using errcode='42501'; end if;
 if p_request_id is null or p_outcome is null or p_outcome not in ('connected','call_back','not_answered','switched_off','wrong_number','not_interested') or (p_interest is not null and p_interest not in ('interested','maybe','not_interested')) or length(coalesce(p_note,''))>2000 or p_lost is null then raise exception 'Invalid call details' using errcode='22023'; end if;
 select * into v_lead from public.admissions where id=p_admission_id for update;
 if not found then raise exception 'Lead unavailable' using errcode='42501'; end if;
 select id into v_id from public.admission_activities where actor_user_id=v_actor and crm_request_id=p_request_id and admission_id=p_admission_id and kind='call';
 if found then return v_id; end if;
 if v_lead.archived_at is not null or v_lead.status not in ('new','contacted','processing') then raise exception 'Lead is archived or finalized' using errcode='22023'; end if;
 if v_role='counsellor' and (v_staff is null or (v_lead.assigned_to is not null and v_lead.assigned_to<>v_staff)) then raise exception 'Lead unavailable' using errcode='42501'; end if;
 insert into public.admission_activities(admission_id,actor_user_id,kind,outcome,note,interest,crm_request_id)
 values(p_admission_id,v_actor,'call',p_outcome,nullif(btrim(p_note),''),p_interest,p_request_id) returning id into v_id;
 update public.admissions set
 assigned_to=case when v_role='counsellor' and assigned_to is null then v_staff else assigned_to end,
 interest=coalesce((jsonb_populate_record(null::public.admissions,jsonb_build_object('interest',p_interest))).interest,interest),
 last_contacted_at=case when p_outcome in ('connected','call_back') then clock_timestamp() else last_contacted_at end,
 next_follow_up_at=case when p_lost or p_outcome in ('not_interested','wrong_number') then null else p_next end,
 status=case when p_outcome='wrong_number' then 'closed'::public.admission_status when p_lost or p_outcome='not_interested' then 'rejected'::public.admission_status else status end,
 lost_reason=case when p_outcome='wrong_number' then null when p_lost or p_outcome='not_interested' then 'Not serious / just enquiry' else lost_reason end
 where id=p_admission_id;
 if not found then raise exception 'Follow-up update denied' using errcode='42501'; end if;
 return v_id;
end;
$$;
revoke all on function public.crm_save_call_v1(uuid,uuid,text,text,text,timestamptz,boolean) from public, anon;
grant execute on function public.crm_save_call_v1(uuid,uuid,text,text,text,timestamptz,boolean) to authenticated;
commit;
