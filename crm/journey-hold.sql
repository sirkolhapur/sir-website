begin;
alter table public.admissions
  add column if not exists crm_held_at timestamptz,
  add column if not exists crm_held_by uuid,
  add column if not exists crm_hold_reason text,
  add column if not exists crm_held_from public.admission_status;

create or replace function public.crm_set_hold(p_id uuid,p_hold boolean,p_reason text default null)
returns boolean language plpgsql security definer set search_path='' as $$
declare
  actor uuid := auth.uid();
  lead public.admissions%rowtype;
  reason_text text := btrim(coalesce(p_reason,''));
begin
  if actor is null or coalesce(public.crm_role(),'') not in ('admin','lead') then
    raise exception 'Team lead or admin required' using errcode='42501';
  end if;
  if p_hold is null or (p_hold and length(reason_text) not between 1 and 500) then
    raise exception 'Enter a hold reason of up to 500 characters' using errcode='22023';
  end if;
  select * into lead from public.admissions where id=p_id for update;
  if not found or lead.archived_at is not null then raise exception 'Enquiry unavailable' using errcode='22023'; end if;
  if (lead.crm_held_at is not null)=p_hold then return false; end if;
  if p_hold and lead.status not in ('new','contacted','processing') then
    raise exception 'Only active enquiries can be held' using errcode='22023';
  end if;
  update public.admissions set
    status=case when p_hold then 'closed'::public.admission_status else lead.crm_held_from end,
    crm_held_at=case when p_hold then clock_timestamp() end,
    crm_held_by=case when p_hold then actor end,
    crm_hold_reason=case when p_hold then reason_text end,
    crm_held_from=case when p_hold then lead.status end
  where id=p_id;
  insert into public.admission_activities(admission_id,actor_user_id,kind,note)
    values(p_id,actor,'note',case when p_hold then 'Placed on hold: '||reason_text else 'Reactivated: '||lead.crm_hold_reason end);
  return true;
end;
$$;
revoke all on function public.crm_set_hold(uuid,boolean,text) from public,anon;
grant execute on function public.crm_set_hold(uuid,boolean,text) to authenticated;

create or replace function public.crm_guard_hold()
returns trigger language plpgsql security invoker set search_path='' as $$
begin
  if tg_op='INSERT' then
    if new.crm_held_at is not null or new.crm_held_by is not null or new.crm_hold_reason is not null or new.crm_held_from is not null then
      raise exception 'Use the CRM hold action' using errcode='42501';
    end if;
  elsif (new.crm_held_at,new.crm_held_by,new.crm_hold_reason,new.crm_held_from) is distinct from
        (old.crm_held_at,old.crm_held_by,old.crm_hold_reason,old.crm_held_from) then
    if current_user <> (select pg_get_userbyid(proowner) from pg_catalog.pg_proc
                           where oid='public.crm_set_hold(uuid,boolean,text)'::regprocedure)
       or auth.uid() is null or coalesce(public.crm_role(),'') not in ('admin','lead') then
      raise exception 'Use the CRM hold action' using errcode='42501';
    end if;
  elsif old.crm_held_at is not null and (new.status,new.next_follow_up_at) is distinct from (old.status,old.next_follow_up_at) then
    raise exception 'Reactivate the enquiry before changing its stage or follow-up' using errcode='42501';
  end if;
  return new;
end;
$$;
drop trigger if exists trg_crm_guard_hold on public.admissions;
create trigger trg_crm_guard_hold before insert or update on public.admissions
  for each row execute function public.crm_guard_hold();
commit;
