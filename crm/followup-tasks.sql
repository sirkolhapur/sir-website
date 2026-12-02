begin;
create table if not exists public.crm_followup_tasks (
  id bigint generated always as identity primary key,
  admission_id uuid not null references public.admissions(id),
  scheduled_at timestamptz not null,
  state text not null default 'pending' check (state in ('pending','completed','rescheduled','cancelled')),
  created_at timestamptz not null default clock_timestamp(),
  closed_at timestamptz,
  closed_by uuid
);
create unique index if not exists crm_followup_one_pending
  on public.crm_followup_tasks(admission_id) where state='pending';
create index if not exists crm_followup_due on public.crm_followup_tasks(state,scheduled_at,id);
create index if not exists crm_followup_closed on public.crm_followup_tasks(state,closed_at,id);

alter table public.crm_followup_tasks enable row level security;
revoke all on public.crm_followup_tasks from public,anon,authenticated;
grant select on public.crm_followup_tasks to authenticated;
drop policy if exists crm_followup_read on public.crm_followup_tasks;
create policy crm_followup_read on public.crm_followup_tasks for select to authenticated using (
  exists(select 1 from public.admissions a where a.id=admission_id and a.archived_at is null
    and ((select public.crm_role()) in ('admin','lead') or
      ((select public.crm_role())='counsellor' and a.assigned_to=(select public.crm_staff_id()))))
);

create or replace function public.crm_sync_followup_task()
returns trigger language plpgsql security definer set search_path='' as $$
begin
  if tg_op='UPDATE' and (new.next_follow_up_at,new.status) is not distinct from (old.next_follow_up_at,old.status) then
    return new;
  end if;
  if tg_op='UPDATE' then
    update public.crm_followup_tasks set
      state=case when new.next_follow_up_at is null or new.status not in ('new','contacted','processing')
        then 'cancelled' else 'rescheduled' end,
      closed_at=clock_timestamp(),closed_by=auth.uid()
    where admission_id=new.id and state='pending'
      and (scheduled_at is distinct from new.next_follow_up_at or new.status not in ('new','contacted','processing'));
  end if;
  if new.archived_at is null and new.next_follow_up_at is not null and new.status in ('new','contacted','processing') then
    insert into public.crm_followup_tasks(admission_id,scheduled_at) values(new.id,new.next_follow_up_at)
      on conflict(admission_id) where state='pending' do nothing;
  end if;
  return new;
end;
$$;
revoke all on function public.crm_sync_followup_task() from public,anon,authenticated;
drop trigger if exists trg_crm_sync_followup_task on public.admissions;
create trigger trg_crm_sync_followup_task after insert or update of next_follow_up_at,status on public.admissions
  for each row execute function public.crm_sync_followup_task();

insert into public.crm_followup_tasks(admission_id,scheduled_at)
select id,next_follow_up_at from public.admissions
where next_follow_up_at is not null and status in ('new','contacted','processing')
on conflict(admission_id) where state='pending' do nothing;

create or replace function public.crm_complete_followup(p_id bigint,p_next timestamptz default null)
returns boolean language plpgsql security definer set search_path='' as $$
declare
  actor uuid := auth.uid();
  role_name text := public.crm_role();
  staff uuid := public.crm_staff_id();
  lead public.admissions%rowtype;
  lead_id uuid;
begin
  if actor is null or role_name is null or role_name not in ('admin','lead','counsellor') then
    raise exception 'CRM access required' using errcode='42501';
  end if;
  if p_next is not null and p_next<=now() then
    raise exception 'Choose a future follow-up time' using errcode='22023';
  end if;
  select admission_id into lead_id from public.crm_followup_tasks where id=p_id;
  select * into lead from public.admissions where id=lead_id for update;
  if not found or lead.archived_at is not null or lead.status not in ('new','contacted','processing')
     or (role_name='counsellor' and (staff is null or lead.assigned_to is distinct from staff)) then
    raise exception 'Follow-up unavailable' using errcode='42501';
  end if;
  update public.crm_followup_tasks set state='completed',closed_at=clock_timestamp(),closed_by=actor
    where id=p_id and state='pending';
  if not found then return false; end if;
  update public.admissions set next_follow_up_at=p_next where id=lead_id;
  if p_next is not null then
    insert into public.crm_followup_tasks(admission_id,scheduled_at) values(lead_id,p_next)
      on conflict(admission_id) where state='pending' do nothing;
  end if;
  return true;
end;
$$;
revoke all on function public.crm_complete_followup(bigint,timestamptz) from public,anon;
grant execute on function public.crm_complete_followup(bigint,timestamptz) to authenticated;
commit;
