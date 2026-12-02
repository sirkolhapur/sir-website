begin;
create or replace function public.crm_sage_to_lead(p_registration uuid)
returns void language plpgsql security definer set search_path='' as $$
declare
  r public.talent_hunt_registrations;
  mobile text;
  student text;
  linked public.admissions%rowtype;
  previous_sync text;
begin
  select * into r from public.talent_hunt_registrations where id=p_registration;
  if not found then return; end if;
  mobile:=public.crm_normalize_phone(r.whatsapp_number);
  if mobile is null then return; end if;
  student:=left(coalesce(nullif(btrim(r.student_name),''),'SAGE student'),120);
  perform pg_advisory_xact_lock(hashtextextended('crm-mobile:'||mobile,0));

  select * into linked from public.admissions where sage_registration_id=r.id
    order by created_at,id limit 1 for update;
  if found then
    if linked.archived_at is null then
      update public.admissions set message=public.crm_sage_message(r),
        school_name=coalesce(school_name,left(r.school_name,200))
      where id=linked.id and message like 'SAGE Talent Hunt registration%'
        and (message is distinct from public.crm_sage_message(r) or (school_name is null and r.school_name is not null));
    end if;
    return;
  end if;

  select * into linked from public.admissions
    where public.crm_normalize_phone(phone)=mobile
      and lower(regexp_replace(btrim(student_name),'\s+',' ','g'))=
          lower(regexp_replace(btrim(student),'\s+',' ','g'))
    order by (archived_at is not null),created_at,id limit 1 for update;
  if found then
    -- Archived enquiries and existing registration links are immutable.
    if linked.archived_at is not null or linked.sage_registration_id is not null then return; end if;
    update public.admissions set sage_registration_id=r.id,
      student_class=coalesce(student_class,r.student_class),school_name=coalesce(school_name,left(r.school_name,200))
      where id=linked.id;
    insert into public.admission_activities(admission_id,actor_name,kind,note)
      values(linked.id,'SAGE','note',public.crm_sage_message(r));
    return;
  end if;
  previous_sync:=coalesce(current_setting('sir.crm_sync',true),'off');
  perform set_config('sir.crm_sync','on',true);
  insert into public.admissions(student_name,phone,school_name,student_class,course_interest,message,
      source,sage_registration_id,created_at,updated_at)
    values(student,mobile,left(r.school_name,200),r.student_class,'SAGE Talent Hunt',public.crm_sage_message(r),
      'talent_hunt',r.id,coalesce(r.created_at,now()),now());
  perform set_config('sir.crm_sync',previous_sync,true);
end;
$$;
revoke all on function public.crm_sage_to_lead(uuid) from public,anon,authenticated;
-- Registration deletion must never permanently delete CRM history.
-- Retain the enquiry and detach the deleted registration on active records.
-- Archived records remain immutable; their historical registration ID is retained.
create or replace function public.crm_on_sage_registration()
returns trigger language plpgsql security definer set search_path='' as $sage_trigger$
begin
  begin
    if tg_op = 'DELETE' then
      update public.admissions
        set sage_registration_id=null
        where sage_registration_id=old.id and archived_at is null;
    else
      perform public.crm_sage_to_lead(new.id);
    end if;
  exception when others then
    perform set_config('sir.crm_sync','off',true);
    raise warning 'CRM sync failed for a SAGE registration: %', sqlerrm;
  end;
  return null;
end;
$sage_trigger$;
revoke all on function public.crm_on_sage_registration() from public,anon,authenticated;
commit;
