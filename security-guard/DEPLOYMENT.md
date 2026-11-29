# Gate upgrade deployment

1. Back up live database schema and data; export current hook, gate RPCs, grants, storage policies and deployed admin-create-staff function. Record current main commit. Verify hook is enabled and test existing logins.
2. Rehearse consolidated-upgrade.sql on a matching staging database. The transaction preflight checks baseline objects, not all schema semantics. Run permission-validation.sql and review results. Do not proceed on errors.
3. Apply consolidated-upgrade.sql in production as one transaction. Do not deploy the Edge Function first. Run permission-validation.sql; verify expected guard RPC grants and private storage policies.
4. Deploy admin-create-staff from this branch. Test new guard provisioning and inactive guard rejection. Then merge reviewed frontend PR.
5. Test existing admin, teacher, student, SAGE and receptionist logins; guard entry/exit, pickup, photo recovery, emergency register and negative access tests. Use synthetic data and never share tokens or passwords.

## Rollback
If SQL fails before COMMIT, roll back the transaction. After COMMIT, stop deployment and restore affected function definitions, grants and policies from the pre-upgrade export after reviewing dependencies; do not drop tables containing new records. Revert frontend merge and restore previous Edge Function if deployed. Keep the guard token hook active; if isolation cannot be guaranteed, disable affected guard accounts and revoke sessions before any hook change. A database-wide restore requires explicit approval because it may discard unrelated live changes. No automatic destructive rollback is provided.
