-- Run with psql -X -v ON_ERROR_STOP=1 -f crm/tests/write-protections.sql against an empty disposable PostgreSQL database.
begin;
create role anon;
create role authenticated;
create role service_role;
create table public.staff_designations(id uuid primary key,name text,is_active boolean);
create table public.staff_members(id uuid primary key,designation_id uuid references public.staff_designations,full_name text,is_active boolean,user_id uuid);
create schema auth;
create function auth.uid() returns uuid language sql stable as $$
  select nullif(current_setting('crm_test.actor',true),'')::uuid
$$;
create function public.crm_role() returns text language sql stable as $$
  select nullif(current_setting('crm_test.role',true),'')
$$;
create function public.crm_staff_id() returns uuid language sql stable as $$ select auth.uid() $$;
create table public.students(id uuid primary key,student_uid text unique,full_name text,phone text,is_active boolean);
create table public.talent_hunt_registrations(id uuid primary key,student_name text,whatsapp_number text,school_name text,student_class text,created_at timestamptz default now());
create function public.crm_sage_message(r public.talent_hunt_registrations) returns text language sql immutable as $$
  select 'SAGE Talent Hunt registration for ' || r.student_name
$$;
create type public.admission_status as enum ('new','contacted','processing','approved','rejected','closed');
create table public.admissions (
  id uuid primary key default gen_random_uuid(), student_name text, phone text,
  status public.admission_status not null default 'new', assigned_to uuid,
  created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
  sage_registration_id uuid, message text, parent_name text, student_class text, school_name text, course_interest text, email text, source text, priority text,
  interest text, last_contacted_at timestamptz, next_follow_up_at timestamptz, lost_reason text
);
create table public.admission_activities (
  id bigint generated always as identity primary key, admission_id uuid references public.admissions,
  created_at timestamptz not null default now(), actor_user_id uuid, actor_name text, kind text, note text, outcome text, interest text
);
grant usage on schema auth to authenticated;
grant select,insert,update,delete on admissions,admission_activities to authenticated;
alter table admissions enable row level security;
alter table admission_activities enable row level security;
create policy fixture_admissions on admissions to authenticated using (public.crm_role() is not null) with check (public.crm_role() is not null);
create policy fixture_activities on admission_activities to authenticated using (public.crm_role() is not null) with check (public.crm_role() is not null);
insert into admissions(id,student_name,phone,status)
values ('00000000-0000-4000-8000-000000000009','Synthetic historical','0000000009','approved');
commit;
\ir ../archive-restore.sql
\ir ../archive-protection.sql
\ir ../atomic-call-save.sql
\ir ../write-protections.sql
\ir ../confirmation-and-counts.sql
\ir ../management-access.sql
\ir ../report-summary.sql
\ir ../followup-tasks.sql
\ir ../admission-roles-and-audit.sql
\ir ../bulk-import.sql
\ir ../restricted-claim.sql
\ir ../directory-preview.sql
\ir ../journey-hold.sql
\ir ../smart-assignment.sql
\ir ../report-export.sql
\ir ../reminders.sql
\ir ../message-queue.sql
\ir ../message-worker.sql
\ir ../enrolment-link.sql
\ir ../sage-compatibility.sql
\ir ../message-inbox.sql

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
  assert (crm_export_report()->>'interested')::int=1;
  assert (crm_export_report()->>'followups_completed')::int=1;
  assert crm_set_hold(lead,true,'Synthetic hold');
  assert not crm_set_hold(lead,true,'Synthetic retry');
  assert (select status from admissions where id=lead)='closed';
  assert (select next_follow_up_at from admissions where id=lead)=next_date;
  begin
    update admissions set status='new' where id=lead;
    raise exception 'Direct reactivation succeeded';
  exception when insufficient_privilege then null;
  end;
  assert crm_set_hold(lead,false,null);
  assert (select count(*) from crm_followup_tasks where admission_id=lead and state='pending')=1;
  assert (crm_report_summary()->'daily_activity'->0->>'calls')::int=1;
  update admissions set status='approved' where id=lead returning admission_confirmed_at into saved_time;
  assert saved_time is not null;
  update admissions set admission_confirmed_at='2000-01-01' where id=lead;
  assert (select admission_confirmed_at from admissions where id=lead)=saved_time;
  counts := crm_dashboard_counts_v1();
  assert (counts->>'approved_month')::int=1;
  assert (counts->>'unknown_confirmation_date')::int=1;
  assert (select count(*) from crm_admission_changes where admission_id=lead and kind='stage')=3;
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
  begin
    perform crm_export_report();
    raise exception 'Counsellor export succeeded';
  exception when insufficient_privilege then null;
  end;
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

begin;
insert into staff_designations values('00000000-0000-4000-8000-000000000021','Admission Counsellor',true);
insert into staff_members(id,designation_id,full_name,is_active,user_id) values
 ('00000000-0000-4000-8000-000000000022','00000000-0000-4000-8000-000000000021','Synthetic A',true,'00000000-0000-4000-8000-000000000032'),
 ('00000000-0000-4000-8000-000000000023','00000000-0000-4000-8000-000000000021','Synthetic B',true,'00000000-0000-4000-8000-000000000033');
insert into crm_assignment_rules(priority,dimension,match_value,staff_id)
  values(1,'source','walk_in','00000000-0000-4000-8000-000000000023');
insert into admissions(id,student_name,phone,source,next_follow_up_at)
  values('00000000-0000-4000-8000-000000000024','Synthetic lead','0000000024','walk_in',now()-interval '2 hours');
insert into crm_message_templates(template_name,language,approved) values('synthetic_template','en_US',true);
set local role authenticated;
select set_config('crm_test.actor','00000000-0000-4000-8000-000000000001',true);
select set_config('crm_test.role','admin',true);
do $$
declare
  lead constant uuid:='00000000-0000-4000-8000-000000000024';
  assignee constant uuid:='00000000-0000-4000-8000-000000000023';
  request constant uuid:='00000000-0000-4000-8000-000000000025';
  template bigint;
begin
  assert (select assigned_to from admissions where id=lead)=assignee;
  select id into template from crm_message_templates where approved;
  assert crm_enqueue_messages(request,array[lead],template)=0;
  assert crm_set_message_consent(lead,true);
  assert crm_enqueue_messages(request,array[lead],template)=1;
  assert crm_enqueue_messages(request,array[lead],template)=1;
  assert (select count(*) from crm_message_queue where admission_id=lead)=1;
  assert cardinality(crm_bulk_assign('00000000-0000-4000-8000-000000000022',
    jsonb_build_array(jsonb_build_object('id',lead,'assigned_to',assignee))))=1;
  begin
    perform crm_lease_messages();
    raise exception 'CRM user could lease provider messages';
  exception when insufficient_privilege then null;
  end;
end $$;
reset role;
set local role service_role;
do $$
declare
  task_lease uuid;
  message_lease uuid;
begin
  select lease_token into task_lease from crm_lease_reminders() where kind='due';
  assert task_lease is not null;
  assert not exists(select 1 from crm_lease_reminders());
  assert crm_finish_reminder(task_lease,true);
  assert not crm_finish_reminder(task_lease,true);
  select lease_token into message_lease from crm_lease_messages();
  assert message_lease is not null;
  assert crm_record_message_event('synthetic-event','synthetic-message','delivered');
  assert crm_finish_message(message_lease,'synthetic-message','accepted');
  assert crm_record_message_event('synthetic-event','synthetic-message','delivered');
  assert crm_record_inbound('synthetic-inbound','910000000024','Synthetic reply');
  assert not crm_record_inbound('synthetic-inbound','910000000024','Synthetic retry');
end $$;
reset role;
do $$ begin
  assert (select state from crm_message_queue where provider_id='synthetic-message')='delivered';
  assert (select count(*) from crm_message_events)=1;
  assert (select admission_id from crm_message_inbound)='00000000-0000-4000-8000-000000000024';
end $$;
rollback;

begin;
insert into talent_hunt_registrations(id,student_name,whatsapp_number) values
 ('00000000-0000-4000-8000-000000000041','Synthetic Sibling One','0000000040'),
 ('00000000-0000-4000-8000-000000000042','Synthetic Sibling Two','0000000040');
insert into students values('00000000-0000-4000-8000-000000000043','SYNTHETIC-UID','Synthetic Sibling One','0000000040',true);
do $$
declare first_id constant uuid:='00000000-0000-4000-8000-000000000041';
  second_id constant uuid:='00000000-0000-4000-8000-000000000042'; lead uuid; second_lead uuid;
begin
  perform set_config('crm_test.actor','00000000-0000-4000-8000-000000000001',true);
  perform set_config('crm_test.role','admin',true);
  perform crm_sage_to_lead(first_id);
  perform crm_sage_to_lead(second_id);
  perform crm_sage_to_lead(first_id);
  assert (select count(*) from admissions where phone='0000000040')=2;
  select id into lead from admissions where sage_registration_id=first_id;
  select id into second_lead from admissions where sage_registration_id=second_id;
  perform crm_set_archive_v1(second_lead,true,'Synthetic hold out');
  perform crm_sage_to_lead(second_id);
  assert (select archived_at is not null from admissions where id=second_lead);
  update admissions set status='approved' where id=lead;
  assert crm_link_enrolment(lead,'SYNTHETIC-UID');
  assert not crm_link_enrolment(lead,'SYNTHETIC-UID');
  assert (select count(*) from crm_enrolment_links where admission_id=lead)=1;
  assert (select count(*) from students)=1;
end $$;
rollback;

begin;
insert into staff_members(id,full_name,is_active,user_id)
  values('00000000-0000-4000-8000-000000000051','Synthetic manager',true,'00000000-0000-4000-8000-000000000052');
insert into crm_management_access values('00000000-0000-4000-8000-000000000051');
set local role authenticated;
select set_config('crm_test.actor','00000000-0000-4000-8000-000000000052',true);
select set_config('crm_test.role','',true);
do $$ begin
  assert crm_reporting_access();
  assert (select count(*) from admissions)=0;
  assert (crm_export_report()->>'total')::int=1;
  begin
    perform crm_set_hold('00000000-0000-4000-8000-000000000009',true,'Unauthorized');
    raise exception 'Management changed an admission';
  exception when insufficient_privilege then null;
  end;
end $$;
rollback;

\ir ../write-retries.sql
\ir ../inbox-resolution.sql
\ir ../reminder-scheduler.sql

begin;
insert into staff_designations values('00000000-0000-4000-8000-000000000071','Admission Counsellor',true);
insert into staff_members(id,designation_id,full_name,is_active,user_id) values
 ('00000000-0000-4000-8000-000000000072','00000000-0000-4000-8000-000000000071','Synthetic active',true,'00000000-0000-4000-8000-000000000073'),
 ('00000000-0000-4000-8000-000000000074','00000000-0000-4000-8000-000000000071','Synthetic unavailable',false,'00000000-0000-4000-8000-000000000075');
set local role authenticated;
set crm_test.role='admin';
set crm_test.actor='00000000-0000-4000-8000-000000000079';
do $$
declare
  req uuid:='00000000-0000-4000-8000-000000000076';
  lead uuid;
  record jsonb:='{"student_name":"Synthetic Retry","phone":"0000000077","source":"other","priority":"normal"}';
begin
  lead:=crm_save_enquiry_retry(req,record);
  assert lead=crm_save_enquiry_retry(req,record), 'Lost-response retry must return the existing enquiry';
  assert (select count(*) from admissions where student_name='Synthetic Retry')=1;
  begin
    update admissions set assigned_to='00000000-0000-4000-8000-000000000074' where id=lead;
    raise exception 'Unavailable counsellor was accepted';
  exception when invalid_parameter_value then null;
  end;
  perform crm_save_enquiry_retry(gen_random_uuid(),record||'{"student_name":"Synthetic Sibling"}'::jsonb);
end;
$$;
reset role;
set local role service_role;
select crm_record_inbound('synthetic-unmatched','910000000077','Synthetic reply','image','123456');
reset role;
set local role authenticated;
do $$
declare
  message uuid;
  lead uuid;
begin
  select inbox_key into message from crm_message_inbound where admission_id is null;
  assert message is not null;
  assert (select count(*) from crm_inbound_candidates(message))=2;
  select id into lead from admissions where student_name='Synthetic Retry';
  assert crm_resolve_inbound(message,lead);
  assert not crm_resolve_inbound(message,lead);
  begin
    perform crm_media_for_actor(message,auth.uid(),'admin',null);
    raise exception 'Browser role could read provider media ID';
  exception when insufficient_privilege then null;
  end;
end;
$$;
reset role;
do $$
declare message uuid;
begin
  select inbox_key into message from crm_message_inbound;
  assert crm_media_for_actor(message,gen_random_uuid(),'counsellor',gen_random_uuid()) is null;
  assert crm_media_for_actor(message,gen_random_uuid(),'counsellor','00000000-0000-4000-8000-000000000072')='123456';
end;
$$;
rollback;

-- Exercise the actual SAGE trigger, including deletion and re-registration.
begin;
create trigger crm_test_sage_registration after insert or update or delete
  on public.talent_hunt_registrations for each row execute function public.crm_on_sage_registration();
do $$
declare
  reg uuid:=gen_random_uuid();
  replacement uuid:=gen_random_uuid();
  lead uuid;
  archived_reg uuid:=gen_random_uuid();
  archived_lead uuid;
begin
  perform set_config('crm_test.actor','00000000-0000-4000-8000-000000000001',true);
  perform set_config('crm_test.role','admin',true);
  insert into talent_hunt_registrations(id,student_name,whatsapp_number)
    values(reg,'Synthetic rollback','0000000081');
  select id into lead from admissions where sage_registration_id=reg;
  assert lead is not null;
  insert into admission_activities(admission_id,kind,note) values(lead,'note','Retain history');
  delete from talent_hunt_registrations where id=reg;
  assert exists(select 1 from admissions where id=lead and sage_registration_id is null);
  assert exists(select 1 from admission_activities where admission_id=lead and note='Retain history');
  insert into talent_hunt_registrations(id,student_name,whatsapp_number)
    values(replacement,'Synthetic rollback','0000000081');
  assert exists(select 1 from admissions where id=lead and sage_registration_id=replacement);
  assert (select count(*) from admissions where phone='0000000081')=1;
  insert into talent_hunt_registrations(id,student_name,whatsapp_number)
    values(archived_reg,'Synthetic archived rollback','0000000082');
  select id into archived_lead from admissions where sage_registration_id=archived_reg;
  assert archived_lead is not null;
  perform crm_set_archive_v1(archived_lead,true,'Synthetic archive');
  delete from talent_hunt_registrations where id=archived_reg;
  assert exists(select 1 from admissions where id=archived_lead and archived_at is not null and sage_registration_id=archived_reg);
end $$;
rollback;


-- Standalone follow-up must reschedule rather than complete tasks, and never create calls.
\ir ../standalone-followup.sql
begin;
set local role authenticated;
set crm_test.actor='00000000-0000-4000-8000-000000000001';
set crm_test.role='admin';
do $$
declare
  lead_id uuid;
  rev timestamptz;
  req uuid:=gen_random_uuid();
  first_time timestamptz:=now()+interval '2 days';
  second_time timestamptz:=now()+interval '3 days';
begin
  insert into admissions(student_name,phone,source,priority)
    values('Synthetic standalone followup','0000000091','other','normal') returning id,updated_at into lead_id,rev;
  assert crm_schedule_followup_v1(req,lead_id,rev,first_time)=lead_id;
  assert crm_schedule_followup_v1(req,lead_id,rev,first_time)=lead_id;
  assert (select count(*) from admission_activities where admission_id=lead_id)=1;
  assert (select count(*) from crm_followup_tasks where admission_id=lead_id and state='pending' and scheduled_at=first_time)=1;
  assert crm_schedule_followup_v1(gen_random_uuid(),lead_id,rev-interval '1 day',second_time) is null;
  select updated_at into rev from admissions where id=lead_id;
  assert crm_schedule_followup_v1(gen_random_uuid(),lead_id,rev,second_time)=lead_id;
  assert (select count(*) from crm_followup_tasks where admission_id=lead_id and state='rescheduled')=1;
  assert (select count(*) from crm_followup_tasks where admission_id=lead_id and state='pending' and scheduled_at=second_time)=1;
  select updated_at into rev from admissions where id=lead_id;
  assert crm_schedule_followup_v1(gen_random_uuid(),lead_id,rev,null)=lead_id;
  assert not exists(select 1 from crm_followup_tasks where admission_id=lead_id and state='pending');
  assert (select count(*) from crm_followup_tasks where admission_id=lead_id and state='cancelled')=1;
  assert not exists(select 1 from crm_followup_tasks where admission_id=lead_id and state='completed');
  assert not exists(select 1 from admission_activities where admission_id=lead_id and kind='call');
  assert (select count(*) from admission_activities where admission_id=lead_id and kind='note')=3;
  select updated_at into rev from admissions where id=lead_id;
  begin
    perform crm_schedule_followup_v1(gen_random_uuid(),lead_id,rev,now()-interval '1 day');
    raise exception 'Past follow-up accepted';
  exception when invalid_parameter_value then null;
  end;
  perform set_config('crm_test.role','counsellor',true);
  begin
    perform crm_schedule_followup_v1(gen_random_uuid(),lead_id,rev,first_time);
    raise exception 'Unassigned counsellor scheduling accepted';
  exception when insufficient_privilege then null;
  end;
end $$;
rollback;
