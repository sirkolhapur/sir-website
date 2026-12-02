begin;
-- One invitation per normalized phone across both individual and bulk queue paths.
create or replace function public.crm_guard_sage_invite()
returns trigger language plpgsql security definer set search_path='' as $$
begin
  if not exists(select 1 from public.crm_message_templates t where t.id=new.template_id and t.template_name='sir_sage_scholarship_invite') then return new; end if;
  perform pg_advisory_xact_lock(hashtextextended('sage-2026-invite:'||new.phone,0));
  if exists(select 1 from public.crm_message_queue q join public.crm_message_templates t on t.id=q.template_id
    where q.phone=new.phone and t.template_name='sir_sage_scholarship_invite' and q.state not in ('failed','cancelled')) then
    return null;
  end if;
  if now() >= timestamptz '2026-12-20 11:00:00+05:30' or new.scheduled_at >= timestamptz '2026-12-20 11:00:00+05:30' then return null; end if;
  return new;
end;
$$;
revoke all on function public.crm_guard_sage_invite() from public,anon,authenticated;
drop trigger if exists trg_crm_guard_sage_invite on public.crm_message_queue;
create trigger trg_crm_guard_sage_invite before insert on public.crm_message_queue for each row execute function public.crm_guard_sage_invite();
create or replace function public.crm_queue_sage_invite(p_request uuid,p_id uuid)
returns integer language plpgsql security definer set search_path='' as $$
declare template bigint;
begin
  if auth.uid() is null or coalesce(public.crm_role(),'') not in ('admin','lead','counsellor') then raise exception 'CRM access required' using errcode='42501'; end if;
  select id into template from public.crm_message_templates where approved and template_name='sir_sage_scholarship_invite' and language='mr';
  if template is null then return 0; end if;
  return public.crm_enqueue_messages(p_request,array[p_id],template,null);
end;
$$;
revoke all on function public.crm_queue_sage_invite(uuid,uuid) from public,anon;
grant execute on function public.crm_queue_sage_invite(uuid,uuid) to authenticated;
-- Do not enable the template before the poster, secrets and scheduler are configured.
insert into public.crm_message_templates(template_name,language,approved) values('sir_sage_scholarship_invite','mr',false) on conflict(template_name,language) do nothing;
commit;
