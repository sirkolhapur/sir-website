-- Staging activation only. Run with psql -X -v ON_ERROR_STOP=1 -f crm/reminder-scheduler.sql for a dry run.
-- Set -v crm_activate_scheduler=true only after the destination has been verified as a staging mock.
\if :{?crm_activate_scheduler}
\else
\set crm_activate_scheduler false
\endif
begin;
select current_database() as database_name,
  to_regprocedure('cron.schedule(text,text,text)') is not null as cron_available,
  to_regprocedure('net.http_post(text,jsonb,jsonb,jsonb,integer)') is not null as net_available,
  to_regclass('vault.decrypted_secrets') is not null as vault_available;
\if :crm_activate_scheduler
do $check$
declare
  target text;
  token_count integer;
begin
  if to_regprocedure('cron.schedule(text,text,text)') is null
     or to_regprocedure('net.http_post(text,jsonb,jsonb,jsonb,integer)') is null
     or to_regclass('vault.decrypted_secrets') is null then
    raise exception 'Enable pg_cron, pg_net and Vault on isolated staging first';
  end if;
  select max(decrypted_secret) into target from vault.decrypted_secrets where name='crm_reminder_staging_url';
  select count(*) into token_count from vault.decrypted_secrets
    where name='crm_reminder_scheduler_secret' and length(decrypted_secret)>=32;
  if target is null or target !~ '^https://[a-z0-9-]+\.supabase\.co/functions/v1/crm-reminders$'
    or target='https://asbyosqpupqspzvqqhfj.supabase.co/functions/v1/crm-reminders' or token_count<>1 then
    raise exception 'Configure the isolated staging URL and dedicated scheduler bearer in Vault';
  end if;
end
$check$;
select cron.schedule('sir-crm-reminders-staging','*/5 * * * *',$job$
  select net.http_post(
    url := (select decrypted_secret from vault.decrypted_secrets where name='crm_reminder_staging_url'),
    headers := (select jsonb_build_object('Content-Type','application/json','Authorization','Bearer '||decrypted_secret)
      from vault.decrypted_secrets where name='crm_reminder_scheduler_secret'),
    body := '{}'::jsonb,
    timeout_milliseconds := 20000
  ) where exists (
    select 1 from vault.decrypted_secrets where name='crm_reminder_staging_url'
      and decrypted_secret ~ '^https://[a-z0-9-]+\.supabase\.co/functions/v1/crm-reminders$'
      and decrypted_secret<>'https://asbyosqpupqspzvqqhfj.supabase.co/functions/v1/crm-reminders'
  );
$job$);
\endif
commit;
