begin;
alter table public.admissions add column if not exists archived_at timestamptz, add column if not exists archived_by uuid, add column if not exists archive_reason text;
create or replace function public.crm_set_archive_v1(p_id uuid,p_archive boolean,p_reason text)
returns void language plpgsql security invoker set search_path='' as $$
declare v_row public.admissions%rowtype;
begin
 if auth.uid() is null or public.crm_role() is distinct from 'admin' then raise exception 'Admin required' using errcode='42501'; end if;
 if p_archive is null or length(btrim(coalesce(p_reason,''))) not between 1 and 500 then raise exception 'Reason required (1-500 characters)' using errcode='22023'; end if;
 select * into v_row from public.admissions where id=p_id for update;
 if not found then raise exception 'Enquiry unavailable'; end if;
 if (v_row.archived_at is not null)=p_archive then return; end if;
 if p_archive and v_row.status='approved' then raise exception 'Admitted enquiries cannot be archived'; end if;
 update public.admissions set archived_at=case when p_archive then now() else null end,
 archived_by=case when p_archive then auth.uid() else null end,
 archive_reason=case when p_archive then btrim(p_reason) else null end where id=p_id;
 if not found then raise exception 'Archive update denied'; end if;
 insert into public.admission_activities(admission_id,actor_user_id,kind,note)
 values(p_id,auth.uid(),'note',case when p_archive then 'Archived: ' else 'Restored: ' end || btrim(p_reason));
end;
$$;
revoke all on function public.crm_set_archive_v1(uuid,boolean,text) from public,anon;
grant execute on function public.crm_set_archive_v1(uuid,boolean,text) to authenticated;
-- Draft only: shared consumers and column-write authorization must be reviewed before deployment.
commit;
