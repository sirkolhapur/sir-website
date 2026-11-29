BEGIN;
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
COMMIT;
