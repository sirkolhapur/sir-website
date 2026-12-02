# CRM staging and rollback

Apply these scripts in order to a staging copy of the existing Supabase schema. Use the normal database owner for migrations. The existing CRM role helpers, admissions and activity tables, and Reception functions are prerequisites.

1. `crm/archive-restore.sql`
2. `crm/archive-reception-integration.sql`
3. `crm/archive-protection.sql`
4. `crm/atomic-call-save.sql`
5. `crm/duplicate-phone-check.sql`
6. `crm/write-protections.sql`
7. `crm/confirmation-and-counts.sql` (supersedes `crm/dashboard-counts.sql`)
8. `crm/report-summary.sql`
9. `crm/followup-tasks.sql`
10. `crm/admission-roles-and-audit.sql`
11. `crm/bulk-import.sql`
12. `crm/restricted-claim.sql`
13. `crm/directory-preview.sql`

Take a schema snapshot and confirm backups before applying. Verify the staging owner of the archive RPC, exposed grants, and the complete pre-existing RLS and trigger definitions. Test Reception stage changes, anonymous website enquiries, SAGE synchronization and enrolment with synthetic accounts. Existing approved records without a reliable event retain a null confirmation date. Task backfill creates pending items from the existing schedule without inferring historical completions.

Run the synthetic database regression suite on a separate empty disposable database using `psql -X -v ON_ERROR_STOP=1 -f crm/tests/write-protections.sql`. The fixture deliberately grants broad table write permissions to exercise the trigger restrictions. Run end-to-end tests separately under the real staging policies.

For application rollback, revert the CRM frontend first and retain the additive schema and audit history. If a database rollback is required, restore affected function and trigger definitions from the recorded schema snapshot in reverse order. Remove the new task sync, admission audit, role guard, confirmation, duplicate and archived-activity triggers as applicable within one maintenance transaction. Restore the previous archive guard and archive RPC together. Remove the new restrictive counsellor read policies if reverting the claim flow. Retain the audit, claim, import and task tables and confirmation values for reconciliation with any writes recorded since deployment. Do not reapply the legacy dashboard script while the new frontend is in use.

11. Apply crm/bulk-import.sql after the admission role and audit migration. Keep import history during rollback.
