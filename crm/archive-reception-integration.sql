begin;
-- Apply after crm/archive-restore.sql. Preserve existing reception authorization.
create or replace function public.sir_reception_list_enquiries()
returns setof public.admissions language plpgsql stable security definer set search_path = ''
as $$
begin
 perform public.sir_reception_require();
 return query select a.* from public.admissions a where a.archived_at is null order by a.created_at desc limit 2000;
end;
$$;
create or replace function public.sir_reception_save_enquiry(p_record jsonb)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare v_id uuid; v_row public.admissions; v_status text; v_phone text; v_source text; v_previous_source text;
begin
 perform public.sir_reception_require();
 v_id:=nullif(p_record->>'id','')::uuid;
 v_status:=coalesce(nullif(p_record->>'status',''),'new');
 if nullif(p_record->>'id','') is null and v_status<>'new' then raise exception 'New enquiry must start as new' using errcode='22023'; end if;
 if v_status not in ('new','contacted','processing') then
   raise exception 'Invalid CRM status' using errcode='22023';
 end if;
 v_phone:=regexp_replace(coalesce(p_record->>'phone',''),'[^0-9+]','','g');
 if p_record is null or jsonb_typeof(p_record)<>'object' then raise exception 'Invalid enquiry payload' using errcode='22023'; end if;
 if length(btrim(coalesce(p_record->>'student_name','')))<2 or v_phone !~ '^\+?[0-9]{10,15}$' then
   raise exception 'Valid student name and phone required' using errcode='22023';
 end if;
 if v_id is null then
   v_source:=coalesce(nullif(p_record->>'source',''),'walk_in');
   if v_source not in ('walk_in','phone','whatsapp','school_event','referral','other') then
      raise exception 'Invalid reception enquiry source' using errcode='22023';
   end if;
   -- Existing BEFORE INSERT guard sanitizes non-CRM actors and applies rate limits.
   -- Update after insert preserves the guard and automatic counsellor assignment.
   v_previous_source:=coalesce(current_setting('sir.crm_reception_source',true),'');
   perform set_config('sir.crm_reception_source',v_source,true);
   insert into public.admissions(student_name,phone,parent_name,course_interest,message,source)
   values(left(btrim(p_record->>'student_name'),120),v_phone,
     nullif(left(btrim(coalesce(p_record->>'parent_name','')),120),''),
     nullif(left(btrim(coalesce(p_record->>'course_interest','')),120),''),
     nullif(left(btrim(coalesce(p_record->>'message','')),2000),''),
     'website') returning * into v_row;
   perform set_config('sir.crm_reception_source',v_previous_source,true);
   update public.admissions set source=v_source,
     next_follow_up_at=nullif(p_record->>'next_follow_up_at','')::timestamptz
   where id=v_row.id returning * into v_row;
 else
   update public.admissions set
     student_name=left(btrim(p_record->>'student_name'),120),
     phone=v_phone,
     parent_name=nullif(left(btrim(coalesce(p_record->>'parent_name','')),120),''),
     course_interest=nullif(left(btrim(coalesce(p_record->>'course_interest','')),120),''),
     message=nullif(left(btrim(coalesce(p_record->>'message','')),2000),''),
     status=v_status::public.admission_status,
     next_follow_up_at=case when v_status in ('new','contacted','processing')
       then nullif(p_record->>'next_follow_up_at','')::timestamptz else null end
   where id=v_id and archived_at is null and status in ('new','contacted','processing') returning * into v_row;
   if not found then raise exception 'Enquiry not found or already finalized' using errcode='22023'; end if;
 end if;
 return to_jsonb(v_row);
end;
$$;
create or replace function public.sir_reception_add_followup(p_enquiry_id uuid,p_record jsonb)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare v_row public.admission_activities; v_outcome text; v_actor_name text; v_current_status public.admission_status;
begin
 perform public.sir_reception_require();
 if p_record is null or jsonb_typeof(p_record)<>'object' then
   raise exception 'Invalid follow-up payload' using errcode='22023';
 end if;
 -- Lock the lead before inserting an activity: a concurrent approval/closure
 -- cannot slip between the status check and the CRM activity trigger.
 select a.status into v_current_status from public.admissions a
 where a.id=p_enquiry_id and a.archived_at is null for update;
 if not found or v_current_status not in ('new','contacted','processing') then
   raise exception 'Enquiry not found or already finalized' using errcode='22023';
 end if;
 v_outcome:=p_record->>'outcome';
 if v_outcome is null or v_outcome not in ('connected','call_back','not_answered','switched_off','wrong_number','not_interested') then
   raise exception 'Invalid call outcome' using errcode='22023';
 end if;
 select m.full_name into v_actor_name from public.staff_members m where m.id=public.sir_reception_require();
 insert into public.admission_activities(admission_id,actor_user_id,actor_name,kind,outcome,note)
 values(p_enquiry_id,(select auth.uid()),v_actor_name,'call',v_outcome,
   nullif(left(btrim(coalesce(p_record->>'note','')),2000),''))
 returning * into v_row;
 if p_record ? 'next_follow_up_at' then
   update public.admissions set next_follow_up_at=
      nullif(p_record->>'next_follow_up_at','')::timestamptz
   where id=p_enquiry_id and archived_at is null and status in ('new','contacted','processing');
 end if;
 return to_jsonb(v_row);
end;
$$;
commit;
