-- Run with psql -X -v ON_ERROR_STOP=1 -f crm/tests/write-protections.sql against an empty disposable PostgreSQL database.
begin;
create role anon;
create role authenticated;
create schema auth;
create function auth.uid() returns uuid language sql stable as $$
  select nullif(current_setting('crm_test.actor',true),'')::uuid
$$;
create function public.crm_role() returns text language sql stable as $$
  select nullif(current_setting('crm_test.role',true),'')
$$;
create function public.crm_staff_id() returns uuid language sql stable as $$ select auth.uid() $$;
create type public.admission_status as enum ('new','contacted','processing','approved','rejected','closed');
create table public.admissions (
  id uuid primary key default gen_random_uuid(), student_name text, phone text,
  status public.admission_status not null default 'new', assigned_to uuid,
  created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
  parent_name text, student_class text, school_name text, course_interest text, email text, source text, priority text,
  interest text, last_contacted_at timestamptz, next_follow_up_at timestamptz, lost_reason text
);
create table public.admission_activities (
  id bigint generated always as identity primary key, admission_id uuid references public.admissions,
  created_at timestamptz not null default now(), actor_user_id uuid, kind text, note text, outcome text, interest text
);
grant usage on schema auth to authenticated;
grant select,insert,update,delete on admissions,admission_activities to authenticated;
alter table admissions enable row level security;
alter table admission_activities enable row level security;
create policy fixture_admissions on admissions to authenticated using (true) with check (true);
create policy fixture_activities on admission_activities to authenticated using (true) with check (true);
insert into admissions(id,student_name,phone,status)
values ('00000000-0000-4000-8000-000000000009','Synthetic historical','0000000009','approved');
commit;
\ir ../archive-restore.sql
\ir ../archive-protection.sql
\ir ../atomic-call-save.sql
\ir ../write-protections.sql
\ir ../confirmation-and-counts.sql
\ir ../report-summary.sql
\ir ../followup-tasks.sql
\ir ../admission-roles-and-audit.sql
\ir ../bulk-import.sql
\ir ../restricted-claim.sql
\ir ../directory-preview.sql

begin;
set local role authenticated;
select set_config('crm_test.actor','00000000-0000-4000-8000-000000000001',true);
select set_config('crm_test.role','admin',true);
do $$
declare
  lead uuid;
  sibling uuid;
  activity bigint;
  saved_time timestamptz;
  counts jsonb;
  task bigint;
  next_date timestamptz := now()+interval '2 days';
begin
  insert into admissions(student_name,phone) values('Synthetic Alpha','+91 0000000001') returning id into lead;
  insert into admissions(student_name,phone) values('Synthetic Beta','0000000001') returning id into sibling;
  assert crm_phone_in_use('0000000001');
  begin
    insert into admissions(student_name,phone) values('  SYNTHETIC   ALPHA ','0000000001');
    raise exception 'Duplicate insert succeeded';
  exception when unique_violation then null;
  end;
  begin
    update admissions set archived_at=now() where id=lead;
    raise exception 'Direct archive succeeded';
  exception when insufficient_privilege then null;
  end;
  perform crm_set_archive_v1(lead,true,'Synthetic reason');
  assert (select count(*) from crm_archive_audit where admission_id=lead and archived)=1;
  begin
    insert into admission_activities(admission_id,kind,note) values(lead,'note','Blocked');
    raise exception 'Archived activity insert succeeded';
  exception when insufficient_privilege then null;
  end;
  perform crm_set_archive_v1(lead,false,'Synthetic restore');
  assert (select count(*) from crm_archive_audit where admission_id=lead and not archived)=1;
  activity := crm_save_call_v1(lead,'00000000-0000-4000-8000-000000000002','connected','Synthetic note','interested',now(),false);
  assert activity=crm_save_call_v1(lead,'00000000-0000-4000-8000-000000000002','connected','Synthetic note','interested',now(),false);
  assert (select count(*) from admission_activities where admission_id=lead)=1;
  assert (select interest from admissions where id=lead)='interested';
  assert (select note from crm_latest_activity(array[lead]))='Synthetic note';
  select id into task from crm_followup_tasks where admission_id=lead and state='pending';
  assert task is not null;
  assert crm_complete_followup(task,next_date);
  assert not crm_complete_followup(task,next_date);
  assert (select count(*) from crm_followup_tasks where admission_id=lead and state='completed')=1;
  assert (select count(*) from crm_followup_tasks where admission_id=lead and state='pending' and scheduled_at=next_date)=1;
  assert (crm_report_summary()->>'interested')::int=1;
  assert (crm_report_summary()->'daily_activity'->0->>'calls')::int=1;
  update admissions set status='approved' where id=lead returning admission_confirmed_at into saved_time;
  assert saved_time is not null;
  update admissions set admission_confirmed_at='2000-01-01' where id=lead;
  assert (select admission_confirmed_at from admissions where id=lead)=saved_time;
  counts := crm_dashboard_counts_v1();
  assert (counts->>'approved_month')::int=1;
  assert (counts->>'unknown_confirmation_date')::int=1;
  assert (select count(*) from crm_admission_changes where admission_id=lead and kind='stage')=1;
  assert (select result from crm_import_leads('00000000-0000-4000-8000-000000000004',
    '[{"row_number":1,"student_name":"Synthetic import","phone":"0000000007","note":"Imported note"}]'))='imported';
  assert (select result from crm_import_leads('00000000-0000-4000-8000-000000000004',
    '[{"row_number":1,"student_name":"Synthetic import","phone":"0000000007","note":"Imported note"}]'))='already_imported';
  assert (select count(*) from admission_activities where note='Imported note')=1;
  assert (select imported_count from crm_import_history())=1;
  assert (select result from crm_import_leads('00000000-0000-4000-8000-000000000005',
    '[{"row_number":1,"student_name":"Synthetic import","phone":"0000000007"}]'))='duplicate';
  update admissions set assigned_to='00000000-0000-4000-8000-000000000003'
    where student_name='Synthetic import';
  perform set_config('crm_test.role','counsellor',true);
  assert (select count(*) from admissions)=0, 'Unclaimed and other counsellors leads must be hidden';
  assert (select count(*) from admission_activities)=0, 'Other counsellors activities must be hidden';
  assert crm_claim_next_enquiry('00000000-0000-4000-8000-000000000006')=sibling;
  assert crm_claim_next_enquiry('00000000-0000-4000-8000-000000000006')=sibling;
  assert (select count(*) from admissions)=1, 'Claimed enquiry must be visible';
  begin
    update admissions set status='approved' where id=sibling;
    raise exception 'Counsellor approval succeeded';
  exception when insufficient_privilege then null;
  end;
  begin
    perform crm_import_leads('00000000-0000-4000-8000-000000000005',
      '[{"row_number":1,"student_name":"Unauthorized","phone":"0000000007"}]');
    raise exception 'Counsellor import succeeded';
  exception when insufficient_privilege then null;
  end;
  begin
    perform crm_set_archive_v1(sibling,true,'Synthetic unauthorized');
    raise exception 'Counsellor archive succeeded';
  exception when insufficient_privilege then null;
  end;

end
$$;
select set_config('crm_test.role','counsellor',true);
do $$ begin
  assert (select count(*) from crm_archive_audit)=0, 'Counsellor audit reads must be empty';
end $$;
rollback;

begin;
\timing on
insert into admissions(student_name,phone)
  select 'Synthetic count ' || i, null from generate_series(1,10000) i;
set local role authenticated;
select set_config('crm_test.actor','00000000-0000-4000-8000-000000000001',true);
select set_config('crm_test.role','admin',true);
do $$ begin
  assert (crm_report_summary()->>'total')::int=10001;
  assert (crm_dashboard_counts_v1()->>'open')::int=10000;
end $$;
reset role;
insert into admissions(student_name,phone)
  select 'Synthetic count ' || i, null from generate_series(10001,50000) i;
set local role authenticated;
do $$ begin
  assert (crm_report_summary()->>'total')::int=50001;
  assert (crm_dashboard_counts_v1()->>'open')::int=50000;
  assert (select count(*) from (select id from admissions where archived_at is null and status='new' order by created_at desc,id desc offset 49970 limit 30) page)=30;
end $$;
rollback;
