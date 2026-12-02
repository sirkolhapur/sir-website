begin;
create table if not exists public.crm_import_rows (
  batch_id uuid not null,
  row_number integer not null check (row_number>0),
  actor_user_id uuid not null,
  admission_id uuid references public.admissions(id),
  created_at timestamptz not null default clock_timestamp(),
  primary key(actor_user_id,batch_id,row_number)
);
alter table public.crm_import_rows enable row level security;
revoke all on public.crm_import_rows from public,anon,authenticated;
grant select on public.crm_import_rows to authenticated;
drop policy if exists crm_import_history_read on public.crm_import_rows;
create policy crm_import_history_read on public.crm_import_rows for select to authenticated using (
  (select public.crm_role())='admin'
  or ((select public.crm_role())='lead' and actor_user_id=(select auth.uid()))
);

create or replace function public.crm_import_leads(p_batch_id uuid,p_rows jsonb)
returns table(row_number integer, result text, detail text)
language plpgsql security definer set search_path='' as $$
declare
  actor uuid := auth.uid();
  entry jsonb;
  student text;
  mobile text;
  source_name text;
  priority_name text;
  new_lead uuid;
  row_no integer;
  existing uuid;
  note_text text;
begin
  if actor is null or coalesce(public.crm_role(),'') not in ('admin','lead') then
    raise exception 'Bulk import requires management' using errcode='42501';
  end if;
  if p_batch_id is null or jsonb_typeof(p_rows) is distinct from 'array'
     or jsonb_array_length(p_rows) not between 1 and 50 then
    raise exception 'Submit between 1 and 50 rows with a batch ID' using errcode='22023';
  end if;
  for entry in select value from jsonb_array_elements(p_rows)
  loop
    row_no := null;
    begin
      row_no := (entry->>'row_number')::integer;
      row_number := row_no;
      if row_no is null or row_no<1 then raise exception 'Invalid row number' using errcode='22023'; end if;
      perform pg_advisory_xact_lock(hashtextextended('crm-import:' || actor::text || ':' || p_batch_id::text || ':' || row_no::text,0));
      select r.admission_id into existing from public.crm_import_rows r
        where r.actor_user_id=actor and r.batch_id=p_batch_id and r.row_number=row_no;
      if found then
        result := 'already_imported'; detail := null; return next; continue;
      end if;
      student := btrim(coalesce(entry->>'student_name',''));
      mobile := public.crm_normalize_phone(entry->>'phone');
      source_name := coalesce(nullif(entry->>'source',''),'other');
      priority_name := coalesce(nullif(entry->>'priority',''),'normal');
      note_text := nullif(btrim(entry->>'note'),'');
      if length(student) not between 1 and 120 or mobile is null then
        raise exception 'Student name and valid mobile required' using errcode='22023';
      end if;
      if source_name not in ('walk_in','phone','whatsapp','school_event','referral','social_ads','other')
         or priority_name not in ('normal','hot','warm','cold') or length(coalesce(note_text,''))>2000
         or length(coalesce(entry->>'parent_name',''))>120 or length(coalesce(entry->>'school_name',''))>200
         or length(coalesce(entry->>'course_interest',''))>120 or length(coalesce(entry->>'email',''))>254
         or length(coalesce(entry->>'student_class',''))>40 or length(coalesce(entry->>'tehsil',''))>100
         or length(coalesce(entry->>'village_city',''))>100
         or (nullif(entry->>'email','') is not null and (entry->>'email') !~ '^[^[:space:]@]+@[^[:space:]@]+[.][^[:space:]@]+$') then
        raise exception 'Invalid source, priority or field length' using errcode='22023';
      end if;
      if coalesce(entry->>'alternate_mobile','')<>'' and public.crm_normalize_phone(entry->>'alternate_mobile') is null then
        raise exception 'Invalid alternate mobile' using errcode='22023';
      end if;
      insert into public.admissions(student_name,phone,parent_name,alternate_mobile,student_class,school_name,tehsil,village_city,
        course_interest,email,source,priority,next_follow_up_at)
      select student,mobile,nullif(entry->>'parent_name',''),public.crm_normalize_phone(entry->>'alternate_mobile'),
        nullif(entry->>'student_class',''),nullif(entry->>'school_name',''),nullif(entry->>'tehsil',''),nullif(entry->>'village_city',''),
        nullif(entry->>'course_interest',''),nullif(entry->>'email',''),fields.source,fields.priority,
        nullif(entry->>'next_follow_up_at','')::timestamptz
      from jsonb_populate_record(null::public.admissions,jsonb_build_object('source',source_name,'priority',priority_name)) fields
      returning id into new_lead;
      if note_text is not null then
        insert into public.admission_activities(admission_id,actor_user_id,kind,note)
          values(new_lead,actor,'note',note_text);
      end if;
      insert into public.crm_import_rows(actor_user_id,batch_id,row_number,admission_id)
        values(actor,p_batch_id,row_no,new_lead);
      result := 'imported'; detail := null;
    exception
      when unique_violation then result := 'duplicate'; detail := 'An enquiry already matches this student and mobile';
      when data_exception or check_violation then result := 'invalid'; detail := 'The row contains invalid or unsupported values';
    end;
    row_number := row_no;
    return next;
  end loop;
end;
$$;
revoke all on function public.crm_import_leads(uuid,jsonb) from public,anon;
grant execute on function public.crm_import_leads(uuid,jsonb) to authenticated;
create or replace function public.crm_import_existing_phones(p_phones text[])
returns text[] language plpgsql stable security definer set search_path='' as $$
begin
  if auth.uid() is null or coalesce(public.crm_role(),'') not in ('admin','lead') then
    raise exception 'Bulk import requires management' using errcode='42501';
  end if;
  if coalesce(cardinality(p_phones),0) not between 1 and 500 then
    raise exception 'Check between 1 and 500 mobile numbers' using errcode='22023';
  end if;
  return array(
    select distinct public.crm_normalize_phone(a.phone) from public.admissions a
    where public.crm_normalize_phone(a.phone)=any(p_phones)
  );
end;
$$;
revoke all on function public.crm_import_existing_phones(text[]) from public,anon;
grant execute on function public.crm_import_existing_phones(text[]) to authenticated;
create or replace function public.crm_import_history()
returns table(batch_id uuid, started_at timestamptz, imported_count bigint)
language plpgsql stable security invoker set search_path='' as $$
begin
  if auth.uid() is null or coalesce(public.crm_role(),'') not in ('admin','lead') then
    raise exception 'Bulk import requires management' using errcode='42501';
  end if;
  return query select r.batch_id,min(r.created_at),count(*)
    from public.crm_import_rows r group by r.batch_id
    order by min(r.created_at) desc,r.batch_id desc limit 25;
end;
$$;
revoke all on function public.crm_import_history() from public,anon;
grant execute on function public.crm_import_history() to authenticated;
commit;
