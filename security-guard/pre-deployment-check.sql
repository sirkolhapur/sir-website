-- Read-only production baseline inspection. No changes.
SELECT current_database(),current_user,version();
SELECT rolname,rolsuper,rolinherit,rolbypassrls,rolcanlogin FROM pg_roles WHERE rolname='sir_gate_user';
SELECT n.nspname,c.relname,c.relrowsecurity FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='public' AND c.relname IN ('sir_gate_visits','sir_gate_movements','sir_gate_audit_log');
SELECT p.oid::regprocedure AS signature,p.prosecdef,p.proconfig FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname='public' AND (p.proname LIKE 'sir_gate_%' OR p.proname IN ('sir_is_admin','sir_reception_require')) ORDER BY 1;
SELECT table_name,column_name,data_type FROM information_schema.columns WHERE table_schema='public' AND table_name IN ('staff_branch_assignments','staff_members','organization_branches','sir_gate_visits','sir_gate_movements','students') ORDER BY table_name,ordinal_position;
SELECT id,public,file_size_limit,allowed_mime_types FROM storage.buckets WHERE id='gate-visitor-photos';
SELECT policyname,roles,cmd,permissive,qual,with_check FROM pg_policies WHERE schemaname='storage' AND tablename='objects' AND policyname LIKE 'sir_gate_%';
SELECT count(*) AS active_guard_mappings FROM public.staff_members WHERE designation_id='59dfce2a-e599-441b-8ed3-21e97a46625f' AND is_active;
