-- Upgrade only: requires previously installed gate schema, role, hook and storage policies.
BEGIN;
-- Fail before changing anything if the previously deployed gate baseline is missing.
DO $preflight$
DECLARE item text;
BEGIN
 IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='sir_gate_user' AND NOT rolbypassrls AND NOT rolsuper) THEN RAISE EXCEPTION 'Missing or unsafe guard role'; END IF;
 FOREACH item IN ARRAY ARRAY['public.sir_gate_visits','public.sir_gate_movements','public.sir_gate_audit_log','public.staff_branch_assignments','public.staff_members','public.students','public.profiles','public.organization_branches','public.staff_designations','storage.objects'] LOOP
 IF to_regclass(item) IS NULL THEN RAISE EXCEPTION 'Missing prerequisite relation: %',item; END IF;
 END LOOP;
 FOREACH item IN ARRAY ARRAY['public.sir_gate_require()','public.sir_gate_access_token_hook(jsonb)','public.sir_gate_verify()','public.sir_gate_record_movement(text,uuid,text,text)','public.sir_gate_visitor_entry(text,text,text,text)','public.sir_gate_visitor_exit(uuid)','public.sir_gate_list_visitors()','public.sir_gate_attach_photo(uuid)','public.sir_gate_dashboard_stats()','public.sir_gate_daily_register(date,text,integer,integer)','public.sir_is_admin()','public.sir_reception_require()'] LOOP
 IF to_regprocedure(item) IS NULL THEN RAISE EXCEPTION 'Missing prerequisite function: %',item; END IF;
 END LOOP;
 IF NOT EXISTS(SELECT 1 FROM pg_policies WHERE schemaname='storage' AND tablename='objects' AND policyname='sir_gate_photo_read_boundary' AND permissive='RESTRICTIVE') THEN RAISE EXCEPTION 'Missing restrictive photo boundary'; END IF;
 IF NOT EXISTS(SELECT 1 FROM storage.buckets WHERE id='gate-visitor-photos' AND NOT public) THEN RAISE EXCEPTION 'Missing private visitor photo bucket'; END IF;
END;
$preflight$;

-- guard-provisioning.sql
CREATE OR REPLACE FUNCTION public.sir_gate_access_token_hook(event jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE v_user uuid := (event->>'user_id')::uuid; v_role text; v_guard boolean; v_marker boolean; v_count integer;
BEGIN
 SELECT role::text INTO v_role FROM public.profiles WHERE id=v_user;
 SELECT EXISTS(SELECT 1 FROM public.staff_members WHERE user_id=v_user AND designation_id='59dfce2a-e599-441b-8ed3-21e97a46625f') INTO v_guard;
 SELECT EXISTS(SELECT 1 FROM auth.users WHERE id=v_user AND raw_app_meta_data->>'account_type'='sir_security_guard') INTO v_marker;
 IF v_role IS DISTINCT FROM 'security_guard' AND NOT v_guard AND NOT v_marker THEN RETURN event; END IF;
 IF v_role IS DISTINCT FROM 'security_guard' OR NOT v_guard THEN RAISE EXCEPTION 'Guard configuration incomplete' USING ERRCODE='42501'; END IF;
 SELECT count(*) INTO v_count FROM public.staff_members m JOIN public.staff_designations d ON d.id=m.designation_id JOIN public.organization_branches b ON b.id=m.branch_id WHERE m.user_id=v_user AND d.id='59dfce2a-e599-441b-8ed3-21e97a46625f' AND m.is_active AND d.is_active AND b.status='active';
 IF v_marker AND NOT EXISTS(SELECT 1 FROM public.staff_members m JOIN public.staff_branch_assignments a ON a.staff_member_id=m.id AND a.branch_id=m.branch_id AND a.is_primary WHERE m.user_id=v_user AND m.designation_id='59dfce2a-e599-441b-8ed3-21e97a46625f' AND m.is_active) THEN RAISE EXCEPTION 'Guard branch assignment incomplete' USING ERRCODE='42501'; END IF;
 IF v_count<>1 THEN RAISE EXCEPTION 'Guard access unavailable' USING ERRCODE='42501'; END IF;
 RETURN jsonb_set(event,'{claims,role}',to_jsonb('sir_gate_user'::text),true);
END;
$fn$;
REVOKE ALL ON FUNCTION public.sir_gate_access_token_hook(jsonb) FROM PUBLIC,anon,authenticated,sir_gate_user;
GRANT EXECUTE ON FUNCTION public.sir_gate_access_token_hook(jsonb) TO supabase_auth_admin;


-- inactive-checkout.sql
CREATE OR REPLACE FUNCTION public.sir_gate_find_person(p_person_type text,p_query text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE v_guard uuid; v_branch uuid; v_query text:=btrim(coalesce(p_query,'')); v_digits text;
BEGIN
 v_guard:=public.sir_gate_require();
 SELECT branch_id INTO STRICT v_branch FROM public.staff_members WHERE id=v_guard;
 IF char_length(v_query) NOT BETWEEN 3 AND 100 THEN RAISE EXCEPTION 'Invalid search'; END IF;
 v_digits:=regexp_replace(v_query,'[^0-9]','','g');
 IF length(v_digits)=12 AND left(v_digits,2)='91' THEN v_digits:=substring(v_digits from 3); END IF;
 IF p_person_type='student' THEN
 RETURN (SELECT coalesce(jsonb_agg(to_jsonb(r)),'[]'::jsonb) FROM (
 SELECT s.id,s.full_name,s.student_uid AS identification_number,s.is_active,CASE WHEN NOT s.is_active THEN s.phone ELSE NULL END AS visitor_phone,
 EXISTS(SELECT 1 FROM public.sir_gate_movements m WHERE m.student_id=s.id AND m.branch_id=v_branch AND m.exit_at IS NULL) AS is_inside
 FROM public.students s
 WHERE (lower(s.student_uid)=lower(v_query) OR (v_query ~ '^[+0-9 ()-]+$' AND length(v_digits)=10 AND regexp_replace(coalesce(s.phone,''),'[^0-9]','','g') IN (v_digits,'91'||v_digits)))
 ORDER BY s.id LIMIT 5) r);
 ELSIF p_person_type='staff' THEN
 RETURN (SELECT coalesce(jsonb_agg(to_jsonb(r)),'[]'::jsonb) FROM (
 SELECT s.id,s.full_name,s.employee_id AS identification_number,s.is_active,
 EXISTS(SELECT 1 FROM public.sir_gate_movements m WHERE m.staff_id=s.id AND m.branch_id=v_branch AND m.exit_at IS NULL) AS is_inside
 FROM public.staff_members s WHERE lower(s.employee_id)=lower(v_query)
 AND ((s.is_active AND s.branch_id=v_branch) OR EXISTS(SELECT 1 FROM public.sir_gate_movements m WHERE m.staff_id=s.id AND m.branch_id=v_branch AND m.exit_at IS NULL))
 ORDER BY s.id LIMIT 5) r);
 ELSE RAISE EXCEPTION 'Invalid person type';
 END IF;
END;
$fn$;
REVOKE ALL ON FUNCTION public.sir_gate_find_person(text,text) FROM PUBLIC,anon;
REVOKE EXECUTE ON FUNCTION public.sir_gate_find_person(text,text) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.sir_gate_find_person(text,text) TO sir_gate_user;


-- former-student-visitor.sql
ALTER TABLE public.sir_gate_visits ADD COLUMN IF NOT EXISTS former_student_id uuid REFERENCES public.students(id);
CREATE UNIQUE INDEX IF NOT EXISTS sir_gate_former_student_open_idx ON public.sir_gate_visits(former_student_id) WHERE exit_at IS NULL AND former_student_id IS NOT NULL;
CREATE OR REPLACE FUNCTION public.sir_gate_former_student_entry(p_student_id uuid,p_phone text,p_purpose text,p_person_to_meet text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE v_guard uuid; v_branch uuid; v_student public.students%ROWTYPE; v_result jsonb;
BEGIN
 v_guard:=public.sir_gate_require();
 SELECT branch_id INTO STRICT v_branch FROM public.staff_members WHERE id=v_guard;
 SELECT * INTO STRICT v_student FROM public.students WHERE id=p_student_id AND NOT is_active FOR UPDATE;
 IF EXISTS(SELECT 1 FROM public.sir_gate_movements WHERE student_id=p_student_id AND exit_at IS NULL) THEN RAISE EXCEPTION 'Close existing student entry first'; END IF;
 v_result:=public.sir_gate_visitor_entry(v_student.full_name,p_phone,p_purpose,p_person_to_meet);
 UPDATE public.sir_gate_visits SET former_student_id=p_student_id WHERE id=(v_result->>'visit_id')::uuid AND branch_id=v_branch AND entry_by=v_guard;
 IF NOT FOUND THEN RAISE EXCEPTION 'Visitor link failed'; END IF;
 RETURN v_result;
END;
$fn$;
REVOKE ALL ON FUNCTION public.sir_gate_former_student_entry(uuid,text,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.sir_gate_former_student_entry(uuid,text,text,text) TO sir_gate_user;


-- guardian-pickup.sql
CREATE TABLE IF NOT EXISTS public.sir_gate_authorized_guardians (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), student_id uuid NOT NULL REFERENCES public.students(id),
 full_name text NOT NULL CHECK(char_length(btrim(full_name)) BETWEEN 1 AND 150),
 relationship text NOT NULL CHECK(char_length(btrim(relationship)) BETWEEN 1 AND 80),
 is_active boolean NOT NULL DEFAULT true, created_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE IF NOT EXISTS public.sir_gate_pickups (
 movement_id uuid PRIMARY KEY REFERENCES public.sir_gate_movements(id),
 guardian_id uuid NOT NULL REFERENCES public.sir_gate_authorized_guardians(id),
 guardian_name text NOT NULL, relationship text NOT NULL, verified_by uuid NOT NULL REFERENCES public.staff_members(id),
 verification_method text NOT NULL CHECK(verification_method='manual_identity_check'),
 recorded_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.sir_gate_authorized_guardians ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sir_gate_pickups ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.sir_gate_authorized_guardians,public.sir_gate_pickups FROM PUBLIC,anon,authenticated,sir_gate_user;
CREATE OR REPLACE FUNCTION public.sir_admin_gate_guardians(p_student_id uuid,p_name text DEFAULT NULL,p_relationship text DEFAULT NULL,p_disable_id uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
BEGIN
 IF NOT public.sir_is_admin() THEN RAISE EXCEPTION 'Admin required' USING ERRCODE='42501'; END IF;
 IF p_disable_id IS NOT NULL THEN
 UPDATE public.sir_gate_authorized_guardians SET is_active=false WHERE id=p_disable_id AND student_id=p_student_id;
 ELSIF p_name IS NOT NULL THEN
 INSERT INTO public.sir_gate_authorized_guardians(student_id,full_name,relationship) VALUES(p_student_id,btrim(p_name),btrim(p_relationship));
 END IF;
 RETURN (SELECT coalesce(jsonb_agg(to_jsonb(g) ORDER BY g.created_at),'[]'::jsonb) FROM public.sir_gate_authorized_guardians g WHERE g.student_id=p_student_id);
END;
$fn$;
CREATE OR REPLACE FUNCTION public.sir_gate_pickup_guardians(p_student_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE v_guard uuid; v_branch uuid;
BEGIN
 v_guard:=public.sir_gate_require();
 SELECT branch_id INTO STRICT v_branch FROM public.staff_members WHERE id=v_guard;
 IF NOT EXISTS(SELECT 1 FROM public.sir_gate_movements WHERE student_id=p_student_id AND branch_id=v_branch AND exit_at IS NULL) THEN RAISE EXCEPTION 'No open student entry'; END IF;
 RETURN (SELECT coalesce(jsonb_agg(jsonb_build_object('id',id,'full_name',full_name,'relationship',relationship) ORDER BY full_name),'[]'::jsonb) FROM public.sir_gate_authorized_guardians WHERE student_id=p_student_id AND is_active);
END;
$fn$;
CREATE OR REPLACE FUNCTION public.sir_gate_record_pickup(p_student_id uuid,p_guardian_id uuid,p_identity_checked boolean)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE v_guard uuid; v_g public.sir_gate_authorized_guardians%ROWTYPE; v_result jsonb;
BEGIN
 v_guard:=public.sir_gate_require();
 IF p_identity_checked IS DISTINCT FROM true THEN RAISE EXCEPTION 'Manual identity check required'; END IF;
 SELECT * INTO STRICT v_g FROM public.sir_gate_authorized_guardians WHERE id=p_guardian_id AND student_id=p_student_id AND is_active FOR UPDATE;
 v_result:=public.sir_gate_record_movement('student',p_student_id,'exit','Guardian pickup');
 INSERT INTO public.sir_gate_pickups(movement_id,guardian_id,guardian_name,relationship,verified_by,verification_method) VALUES((v_result->>'movement_id')::uuid,v_g.id,v_g.full_name,v_g.relationship,v_guard,'manual_identity_check');
 RETURN v_result;
END;
$fn$;
REVOKE ALL ON FUNCTION public.sir_admin_gate_guardians(uuid,text,text,uuid) FROM PUBLIC,anon,sir_gate_user;
GRANT EXECUTE ON FUNCTION public.sir_admin_gate_guardians(uuid,text,text,uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.sir_gate_pickup_guardians(uuid),public.sir_gate_record_pickup(uuid,uuid,boolean) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.sir_gate_pickup_guardians(uuid),public.sir_gate_record_pickup(uuid,uuid,boolean) TO sir_gate_user;


-- photo-recovery.sql
CREATE OR REPLACE FUNCTION public.sir_gate_pending_photos()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE g uuid; b uuid;
BEGIN
 g:=public.sir_gate_require();
 SELECT branch_id INTO STRICT b FROM public.staff_members WHERE id=g;
 RETURN (SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY r.entry_at DESC),'[]'::jsonb) FROM (
 SELECT v.id,v.visitor_name,v.entry_at,EXISTS(SELECT 1 FROM storage.objects o WHERE o.bucket_id='gate-visitor-photos' AND o.name=b::text||'/'||v.id::text||'/visitor.jpg') AS uploaded
 FROM public.sir_gate_visits v WHERE v.branch_id=b AND v.entry_by=g AND v.exit_at IS NULL AND v.photo_path IS NULL ORDER BY v.entry_at DESC LIMIT 100) r);
END;
$fn$;
REVOKE ALL ON FUNCTION public.sir_gate_pending_photos() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.sir_gate_pending_photos() TO sir_gate_user;


-- emergency-register.sql
CREATE OR REPLACE FUNCTION public.sir_gate_occupancy_snapshot(p_branch_id uuid)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path=''
AS $fn$
 SELECT jsonb_build_object('generated_at',now(),'records',coalesce(jsonb_agg(to_jsonb(r) ORDER BY r.person_type,r.full_name,r.id),'[]'::jsonb))
 FROM (
 SELECT m.id,m.person_type,s.full_name,s.student_uid AS identification_number,m.entry_at FROM public.sir_gate_movements m JOIN public.students s ON s.id=m.student_id WHERE m.branch_id=p_branch_id AND m.exit_at IS NULL
 UNION ALL
 SELECT m.id,m.person_type,s.full_name,s.employee_id,m.entry_at FROM public.sir_gate_movements m JOIN public.staff_members s ON s.id=m.staff_id WHERE m.branch_id=p_branch_id AND m.exit_at IS NULL
 UNION ALL
 SELECT v.id,'visitor'::text,v.visitor_name,NULL::text,v.entry_at FROM public.sir_gate_visits v WHERE v.branch_id=p_branch_id AND v.exit_at IS NULL
 ) r;
$fn$;
REVOKE ALL ON FUNCTION public.sir_gate_occupancy_snapshot(uuid) FROM PUBLIC,anon,authenticated,sir_gate_user;
CREATE OR REPLACE FUNCTION public.sir_gate_emergency_register()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE g uuid; b uuid;
BEGIN
 g:=public.sir_gate_require();
 SELECT branch_id INTO STRICT b FROM public.staff_members WHERE id=g;
 RETURN public.sir_gate_occupancy_snapshot(b);
END;
$fn$;
CREATE OR REPLACE FUNCTION public.sir_admin_gate_emergency_register(p_branch_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $fn$
BEGIN
 IF NOT public.sir_is_admin() THEN RAISE EXCEPTION 'Admin required' USING ERRCODE='42501'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.organization_branches WHERE id=p_branch_id) THEN RAISE EXCEPTION 'Invalid branch'; END IF;
 RETURN public.sir_gate_occupancy_snapshot(p_branch_id);
END;
$fn$;
REVOKE ALL ON FUNCTION public.sir_gate_emergency_register() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.sir_gate_emergency_register() TO sir_gate_user;
REVOKE ALL ON FUNCTION public.sir_admin_gate_emergency_register(uuid) FROM PUBLIC,anon,sir_gate_user;
GRANT EXECUTE ON FUNCTION public.sir_admin_gate_emergency_register(uuid) TO authenticated;


-- reception-integration.sql
CREATE OR REPLACE FUNCTION public.sir_reception_list_visitors()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE v_staff uuid; v_branch uuid;
BEGIN
 v_staff := public.sir_reception_require();
 SELECT m.branch_id INTO STRICT v_branch FROM public.staff_members m
 JOIN public.organization_branches b ON b.id=m.branch_id
 WHERE m.id=v_staff AND m.is_active AND b.status='active';
 RETURN (SELECT coalesce(jsonb_agg(to_jsonb(v) ORDER BY v.entry_at DESC),'[]'::jsonb)
 FROM (SELECT id,visitor_name,purpose,person_to_meet,entry_at,'Inside campus'::text AS status
 FROM public.sir_gate_visits WHERE branch_id=v_branch AND exit_at IS NULL) v);
END;
$fn$;
REVOKE ALL ON FUNCTION public.sir_reception_list_visitors() FROM PUBLIC,anon,sir_gate_user;
GRANT EXECUTE ON FUNCTION public.sir_reception_list_visitors() TO authenticated;


-- admin-monitoring.sql
CREATE OR REPLACE FUNCTION public.sir_admin_gate_monitor(p_branch_id uuid,p_date date DEFAULT NULL,p_limit integer DEFAULT 100,p_offset integer DEFAULT 0)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE v_day date := coalesce(p_date,(now() AT TIME ZONE 'Asia/Kolkata')::date); v_start timestamptz; v_end timestamptz; v_counts jsonb; v_records jsonb;
BEGIN
 IF NOT public.sir_is_admin() THEN RAISE EXCEPTION 'Admin access required' USING ERRCODE='42501'; END IF;
 IF p_branch_id IS NULL OR NOT EXISTS(SELECT 1 FROM public.organization_branches WHERE id=p_branch_id) THEN RAISE EXCEPTION 'Invalid branch'; END IF;
 IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 200 OR p_offset IS NULL OR p_offset<0 OR v_day>(now() AT TIME ZONE 'Asia/Kolkata')::date THEN RAISE EXCEPTION 'Invalid register parameters'; END IF;
 v_start := v_day::timestamp AT TIME ZONE 'Asia/Kolkata'; v_end := (v_day+1)::timestamp AT TIME ZONE 'Asia/Kolkata';
 SELECT jsonb_build_object('students_inside',count(*) FILTER(WHERE person_type='student'),'staff_inside',count(*) FILTER(WHERE person_type='staff'),'visitors_inside',(SELECT count(*) FROM public.sir_gate_visits WHERE branch_id=p_branch_id AND exit_at IS NULL)) INTO v_counts FROM public.sir_gate_movements WHERE branch_id=p_branch_id AND exit_at IS NULL;
 SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY r.activity_at DESC,r.id,r.action),'[]'::jsonb) INTO v_records FROM (
 SELECT * FROM (
 SELECT m.id,m.person_type,coalesce(s.full_name,f.full_name,'Unknown') AS full_name,e.action,e.activity_at,CASE WHEN e.action='exit' AND p.movement_id IS NOT NULL THEN 'Guardian pickup: '||p.guardian_name||' ('||p.relationship||')' ELSE NULL END AS purpose,NULL::text AS photo_path,NULL::text AS visitor_category FROM public.sir_gate_movements m LEFT JOIN public.students s ON s.id=m.student_id LEFT JOIN public.staff_members f ON f.id=m.staff_id LEFT JOIN public.sir_gate_pickups p ON p.movement_id=m.id CROSS JOIN LATERAL (VALUES ('entry',m.entry_at),('exit',m.exit_at)) e(action,activity_at) WHERE m.branch_id=p_branch_id AND e.activity_at>=v_start AND e.activity_at<v_end
 UNION ALL
 SELECT v.id,'visitor',v.visitor_name,e.action,e.activity_at,v.purpose,v.photo_path,CASE WHEN v.former_student_id IS NOT NULL THEN 'Inactive Student' ELSE 'General Visitor' END FROM public.sir_gate_visits v CROSS JOIN LATERAL (VALUES ('entry',v.entry_at),('exit',v.exit_at)) e(action,activity_at) WHERE v.branch_id=p_branch_id AND e.activity_at>=v_start AND e.activity_at<v_end
 ) events ORDER BY activity_at DESC,id,action LIMIT p_limit OFFSET p_offset
 ) r;
 RETURN jsonb_build_object('branch_id',p_branch_id,'register_date',v_day,'occupancy_now',v_counts,'records',v_records,'generated_at',now());
END;
$fn$;
REVOKE ALL ON FUNCTION public.sir_admin_gate_monitor(uuid,date,integer,integer) FROM PUBLIC,anon,sir_gate_user;
GRANT EXECUTE ON FUNCTION public.sir_admin_gate_monitor(uuid,date,integer,integer) TO authenticated;
CREATE OR REPLACE FUNCTION public.sir_admin_gate_can_read_photo(p_path text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=''
AS $fn$ SELECT public.sir_is_admin() AND EXISTS (SELECT 1 FROM public.sir_gate_visits v WHERE v.photo_path=p_path AND v.photo_path=v.branch_id::text||'/'||v.id::text||'/visitor.jpg'); $fn$;
REVOKE ALL ON FUNCTION public.sir_admin_gate_can_read_photo(text) FROM PUBLIC,sir_gate_user;
GRANT EXECUTE ON FUNCTION public.sir_admin_gate_can_read_photo(text) TO authenticated,anon;
DROP POLICY IF EXISTS sir_gate_admin_photo_read ON storage.objects;
CREATE POLICY sir_gate_admin_photo_read ON storage.objects FOR SELECT TO authenticated
USING (bucket_id='gate-visitor-photos' AND public.sir_admin_gate_can_read_photo(name));
-- Keep existing restrictive policy; permit only attached visitor photos for admins.
ALTER POLICY sir_gate_photo_read_boundary ON storage.objects TO authenticated,anon
USING (bucket_id <> 'gate-visitor-photos' OR public.sir_admin_gate_can_read_photo(name));


-- Restrict guard-only RPC entry points; retain photo policy helper grants.
REVOKE EXECUTE ON FUNCTION public.sir_gate_verify() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.sir_gate_verify() TO sir_gate_user;
REVOKE EXECUTE ON FUNCTION public.sir_gate_record_movement(text,uuid,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.sir_gate_record_movement(text,uuid,text,text) TO sir_gate_user;
REVOKE EXECUTE ON FUNCTION public.sir_gate_visitor_entry(text,text,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.sir_gate_visitor_entry(text,text,text,text) TO sir_gate_user;
REVOKE EXECUTE ON FUNCTION public.sir_gate_visitor_exit(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.sir_gate_visitor_exit(uuid) TO sir_gate_user;
REVOKE EXECUTE ON FUNCTION public.sir_gate_list_visitors() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.sir_gate_list_visitors() TO sir_gate_user;
REVOKE EXECUTE ON FUNCTION public.sir_gate_attach_photo(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.sir_gate_attach_photo(uuid) TO sir_gate_user;
REVOKE EXECUTE ON FUNCTION public.sir_gate_dashboard_stats() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.sir_gate_dashboard_stats() TO sir_gate_user;
REVOKE EXECUTE ON FUNCTION public.sir_gate_daily_register(date,text,integer,integer) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.sir_gate_daily_register(date,text,integer,integer) TO sir_gate_user;
COMMIT;
