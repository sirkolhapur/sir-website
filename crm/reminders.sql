begin;
create table public.crm_reminder_delivery (
  task_id bigint not null references public.crm_followup_tasks(id),
  staff_id uuid not null,
  kind text not null check (kind in ('due','overdue')),
  state text not null default 'waiting' check (state in ('waiting','sending','sent','failed','cancelled')),
  attempts integer not null default 0,
  next_attempt_at timestamptz not null default now(),
  lease_until timestamptz,
  lease_token uuid,
  delivered_at timestamptz,
  primary key(task_id,staff_id,kind)
);
alter table public.crm_reminder_delivery enable row level security;
revoke all on public.crm_reminder_delivery from public,anon,authenticated;

create or replace function public.crm_lease_reminders(p_advance_minutes integer default 15,p_overdue_minutes integer default 60)
returns table(task_id bigint,staff_id uuid,kind text,lease_token uuid)
language plpgsql security definer set search_path='' as $$
begin
  if p_advance_minutes is null or p_overdue_minutes is null
     or p_advance_minutes not between 0 and 1440 or p_overdue_minutes not between 1 and 10080 then
    raise exception 'Invalid reminder configuration' using errcode='22023';
  end if;
  insert into public.crm_reminder_delivery(task_id,staff_id,kind)
    select t.id,a.assigned_to,event.kind
    from public.crm_followup_tasks t join public.admissions a on a.id=t.admission_id
    join public.staff_members staff on staff.id=a.assigned_to and staff.is_active
    cross join lateral (values ('due', t.scheduled_at-make_interval(mins=>p_advance_minutes)),
      ('overdue',t.scheduled_at+make_interval(mins=>p_overdue_minutes))) event(kind,eligible_at)
    where t.state='pending' and a.archived_at is null and a.status in ('new','contacted','processing')
      and event.eligible_at<=now()
    on conflict on constraint crm_reminder_delivery_pkey do nothing;
  update public.crm_reminder_delivery d set state='cancelled',lease_until=null,lease_token=null
    where (d.state='waiting' or (d.state='sending' and d.lease_until<=now())) and not exists (
      select 1 from public.crm_followup_tasks t join public.admissions a on a.id=t.admission_id
      join public.staff_members staff on staff.id=a.assigned_to and staff.is_active
      where t.id=d.task_id and a.assigned_to=d.staff_id and t.state='pending'
        and a.archived_at is null and a.status in ('new','contacted','processing'));
  update public.crm_reminder_delivery d set state='failed',lease_token=null,lease_until=null
    where d.state='sending' and d.lease_until<=now() and d.attempts>=5;
  return query with ready as (
    select d.task_id,d.staff_id,d.kind from public.crm_reminder_delivery d
      where (d.state='waiting' and d.next_attempt_at<=now()) or (d.state='sending' and d.lease_until<=now())
      order by d.next_attempt_at,d.task_id,d.staff_id,d.kind for update skip locked limit 50
  )
  update public.crm_reminder_delivery d set
    state='sending',attempts=d.attempts+1,lease_until=now()+interval '5 minutes',lease_token=gen_random_uuid()
    from ready r where (d.task_id,d.staff_id,d.kind)=(r.task_id,r.staff_id,r.kind)
    returning d.task_id,d.staff_id,d.kind,d.lease_token;
end;
$$;

create or replace function public.crm_finish_reminder(p_token uuid,p_sent boolean)
returns boolean language plpgsql security definer set search_path='' as $$
begin
  update public.crm_reminder_delivery d set
    state=case when p_sent then 'sent' when d.attempts>=5 then 'failed' else 'waiting' end,
    lease_token=null,lease_until=null,delivered_at=case when p_sent then now() end,
    next_attempt_at=now()+make_interval(mins=>d.attempts*5)
  where d.lease_token=p_token and d.state='sending' and p_sent is not null;
  return found;
end;
$$;
revoke all on function public.crm_lease_reminders(integer,integer),public.crm_finish_reminder(uuid,boolean) from public,anon,authenticated;
grant execute on function public.crm_lease_reminders(integer,integer),public.crm_finish_reminder(uuid,boolean) to service_role;
commit;
