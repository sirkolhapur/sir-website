# CRM staging and rollback

Use an isolated Supabase staging project with synthetic users and records. Apply the scripts in order with the database owner. Capture the original functions, triggers, grants and RLS policies before applying anything. Existing admissions, staff, student, SAGE registration and Reception schema and helpers are prerequisites.

1. `crm/archive-restore.sql`
2. `crm/archive-reception-integration.sql`
3. `crm/archive-protection.sql`
4. `crm/atomic-call-save.sql`
5. `crm/duplicate-phone-check.sql`
6. `crm/write-protections.sql`
7. `crm/confirmation-and-counts.sql` (supersedes `crm/dashboard-counts.sql`)
8. `crm/management-access.sql`
9. `crm/report-summary.sql`
10. `crm/followup-tasks.sql`
11. `crm/admission-roles-and-audit.sql`
12. `crm/bulk-import.sql`
13. `crm/restricted-claim.sql`
14. `crm/directory-preview.sql`
15. `crm/journey-hold.sql`
16. `crm/smart-assignment.sql`
17. `crm/report-export.sql`
18. `crm/reminders.sql`
19. `crm/message-queue.sql`
20. `crm/message-worker.sql`
21. `crm/enrolment-link.sql`
22. `crm/sage-compatibility.sql`
23. `crm/message-inbox.sql`

Apply the new scripts once. For a baseline already installed, refresh modified Reception and report SQL before releasing the frontend. Confirm that the original `trg_admissions_guard`, the replaced `trg_crm_admission_insert`, and the existing audit trigger fire in order. Unknown historical confirmation dates stay null. The enrolment link only accepts an existing active student UID with matching name and mobile. Existing enrolment and account creation stay in the student system.

## Activation

- **Management** — Grant reports-only access by inserting the approved active staff ID into `crm_management_access`. The CRM uses the same staff login. Test that this identity cannot open a student profile, modify records, or call write RPCs.
- **Assignment** — Admins configure `crm_assignment_rules` and `crm_assignment_leave` through the authenticated Data API. Lower numeric priority wins, with rule ID as a tie-breaker. Verify candidate configuration before enabling automatic assignment. Reception passes its actual source to the assignment trigger while retaining its public insert guard.
- **WhatsApp** — Deploy `crm-whatsapp` to staging with the endpoint’s own verification enabled through `CRM_META_APP_SECRET`, `CRM_META_VERIFY_TOKEN` and `CRM_MESSAGE_SCHEDULER_SECRET`. Supabase gateway JWT verification must be disabled for this endpoint because Meta sends signed webhook requests rather than Supabase JWTs. Set `CRM_META_GRAPH_VERSION`, `CRM_META_PHONE_NUMBER_ID`, and `CRM_META_ACCESS_TOKEN` in server secrets. Add only provider-approved names and language codes to `crm_message_templates`. Keep `CRM_META_ENABLED` disabled in local tests. Register the signed webhook and schedule authenticated POSTs from the server scheduler only after end-to-end staging acceptance. Ambiguous sends enter `unknown` for reconciliation. Retries are limited to provider rate-limit rejections to avoid duplicate delivery. Existing AiSensy workflows use their original paths. Unmatched or shared-number inbound records remain admin-only. Media references are stored for supported inbound types.
- **Reminders** — Deploy `crm-reminders` and schedule a POST every five minutes through the supported server scheduler. Store `CRM_REMINDER_SCHEDULER_SECRET`, `CRM_NOTIFICATION_URL` and `CRM_NOTIFICATION_TOKEN` in server secrets. Configure optional `CRM_REMINDER_ADVANCE_MINUTES` and `CRM_REMINDER_OVERDUE_MINUTES`. The notification endpoint must route by staff ID, enforce employee authorization, and deduplicate by `Idempotency-Key`. The lock-screen payload contains generic text. Keep gateway JWT verification enabled if using an authorized scheduler JWT in addition to the scheduler secret, or configure the endpoint to use its own required bearer secret.
- **Analytics** — Deploy `crm-analytics` with `CRM_GA4_API_SECRET` for the existing SIR stream and set `CRM_ANALYTICS_ORIGIN` to the exact staging origin. Confirm that the outgoing event contains only a random per-event client ID and an allowlisted feature name. Validate against a test property or a mocked collection endpoint before live activation.

Provider references: [Meta WhatsApp Cloud API](https://developers.facebook.com/documentation/business-messaging/whatsapp/overview) and [GA4 Measurement Protocol](https://developers.google.com/analytics/devguides/collection/protocol/ga4/reference).

## Acceptance checks

Run the repository checks against a fresh disposable database and local Node runtime:

```powershell
$env:PGOPTIONS = '-c statement_timeout=25000 -c lock_timeout=3000'
psql -X -v ON_ERROR_STOP=1 -f crm/tests/write-protections.sql
node --test crm/tests/communication.test.mjs crm/tests/final-sprint.test.mjs
```

On staging, run the actual browser and auth flows for an admin, lead, two counsellors, receptionist and reports-only manager. Submit synthetic website, Reception and SAGE sibling enquiries. Verify source-rule assignment, replays and existing links, archiving and restoration, hold and reactivation, task history, confirmation and enrolment linkage. Check admin pipeline changes and report export scopes. Submit a message through a mocked proxy and signed events through the webhook. Verify duplicate and out-of-order events, then complete and archive reminder tasks before the next scheduler cycle. Verify the signed provider integration and gateway settings separately. Keep staging SMS, WhatsApp and notification endpoints pointed at mocks throughout acceptance.

## Rollback

Pause scheduled workers and disable live integrations first. Revert the frontend and restore the captured definitions and policies for the original assignment, Reception and SAGE functions, then reverse the remaining trigger and grant changes with the database owner. Identify and reactivate held leads through the CRM before removing the hold trigger. Preserve audit, import, task, claim, enrolment, reminder and message records for reconciliation. Keep completed deliveries and confirmation timestamps. Reconcile any processed provider events and uncertain sends before re-enabling a worker.

## Remaining-gap migrations and scheduler

On a database with migrations 1–23 already applied, run `crm/write-retries.sql` and then `crm/inbox-resolution.sql` before publishing the updated CRM frontend. Fresh installations apply the same two scripts immediately after migration 23. The assignment guard runs before the existing admission insert sanitizer and automatic assignment trigger. This requires the currently deployed role helper, the staff candidate predicate from migration 16, and the existing `updated_at` trigger on admissions for optimistic CRM edits. Reception updates must continue to omit `assigned_to`. The inbox migration requires the inbound table, phone normalizer and the existing Supabase `service_role`.

Deploy `crm-media` only in isolated staging, with the exact `CRM_MEDIA_ORIGIN`, the existing Meta server secrets and phone number ID. Verify the Meta download host and the 10 MB cap against a mock. The gateway verifies the calling Supabase user and CRM role before resolving the provider media ID. Roll back the client before disabling new RPCs. Retain inbox resolution history and submission receipts.

For a credential-free scheduler preflight, run `psql -X -v ON_ERROR_STOP=1 -f crm/reminder-scheduler.sql`. It reports availability of pg_cron, pg_net and Vault without scheduling anything. On isolated staging only, create Vault entries `crm_reminder_staging_url` and `crm_reminder_scheduler_secret`, using a strong token matching the Edge function setting. Point staging notifications at a mock. Configure the Edge gateway to allow its dedicated scheduler bearer authentication. Then run the same script with `-v crm_activate_scheduler=true`. Record cron run status and pg_net HTTP status. Release requires a successful mocked notification plus duplicate and cancellation checks. To disable this staging job, run `select cron.unschedule('sir-crm-reminders-staging');`.

Use the [staging acceptance record](STAGING-ACCEPTANCE.md) to record results.
