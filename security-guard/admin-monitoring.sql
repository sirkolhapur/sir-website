BEGIN;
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
COMMIT;
