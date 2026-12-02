begin;
-- Apply after archive-restore.sql and archive-reception-integration.sql.
create or replace function public.crm_guard_archive_v1()
returns trigger language plpgsql security invoker set search_path='' as $$
begin
 if tg_op='DELETE' then
   raise exception 'Permanent enquiry deletion disabled; use archive' using errcode='42501';
 end if;
 if tg_op='INSERT' then
   if new.archived_at is not null or new.archived_by is not null or new.archive_reason is not null then
     raise exception 'New enquiries cannot be archived on insert' using errcode='42501';
   end if;
   return new;
 end if;
 if (new.archived_at,new.archived_by,new.archive_reason) is distinct from (old.archived_at,old.archived_by,old.archive_reason) then
   if auth.uid() is null or public.crm_role() is distinct from 'admin' then
     raise exception 'Admin required for archive changes' using errcode='42501';
   end if;
   if new.archived_at is not null and (new.status='approved' or new.archived_by is distinct from auth.uid() or length(btrim(coalesce(new.archive_reason,''))) not between 1 and 500) then
     raise exception 'Invalid archive metadata' using errcode='22023';
   end if;
   if new.archived_at is null and (new.archived_by is not null or new.archive_reason is not null) then
     raise exception 'Invalid restore metadata' using errcode='22023';
   end if;
   if (new.status,new.assigned_to,new.next_follow_up_at) is distinct from (old.status,old.assigned_to,old.next_follow_up_at) then
     raise exception 'Archive must preserve admission state' using errcode='22023';
   end if;
 end if;
 if old.archived_at is not null and (new.status,new.assigned_to,new.next_follow_up_at,new.last_contacted_at,new.interest) is distinct from (old.status,old.assigned_to,old.next_follow_up_at,old.last_contacted_at,old.interest) then
   raise exception 'Restore enquiry before operational changes' using errcode='42501';
 end if;
 return new;
end;
$$;
drop trigger if exists trg_crm_guard_archive_v1 on public.admissions;
create trigger trg_crm_guard_archive_v1 before insert or update or delete on public.admissions for each row execute function public.crm_guard_archive_v1();
-- Restrict ordinary API deletion; trigger also protects privileged paths.
revoke delete on public.admissions from anon, authenticated;
commit;
