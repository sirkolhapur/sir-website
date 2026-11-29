BEGIN;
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
 FROM (SELECT id,visitor_name,purpose,person_to_meet,entry_at,exit_at,CASE WHEN exit_at IS NULL THEN 'Inside campus' ELSE 'Exited' END AS status
 FROM public.sir_gate_visits WHERE branch_id=v_branch AND (exit_at IS NULL OR entry_at >= (date_trunc('day',now() AT TIME ZONE 'Asia/Kolkata') AT TIME ZONE 'Asia/Kolkata') OR exit_at >= (date_trunc('day',now() AT TIME ZONE 'Asia/Kolkata') AT TIME ZONE 'Asia/Kolkata'))) v);
END;
$fn$;
REVOKE ALL ON FUNCTION public.sir_reception_list_visitors() FROM PUBLIC,anon,sir_gate_user;
GRANT EXECUTE ON FUNCTION public.sir_reception_list_visitors() TO authenticated;
CREATE OR REPLACE FUNCTION public.sir_reception_list_movements()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE v_staff uuid; v_branch uuid; v_start timestamptz := date_trunc('day',now() AT TIME ZONE 'Asia/Kolkata') AT TIME ZONE 'Asia/Kolkata';
BEGIN
 v_staff := public.sir_reception_require();
 SELECT m.branch_id INTO STRICT v_branch FROM public.staff_members m
 JOIN public.organization_branches b ON b.id=m.branch_id
 WHERE m.id=v_staff AND m.is_active AND b.status='active';
 RETURN (SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY r.entry_at DESC,r.id),'[]'::jsonb)
 FROM (SELECT m.id,m.person_type,coalesce(s.full_name,f.full_name,'Unknown') AS full_name,m.entry_at,m.exit_at,
 CASE WHEN m.exit_at IS NULL THEN 'Inside campus' ELSE 'Exited' END AS status
 FROM public.sir_gate_movements m
 LEFT JOIN public.students s ON s.id=m.student_id
 LEFT JOIN public.staff_members f ON f.id=m.staff_id
 WHERE m.branch_id=v_branch AND (m.exit_at IS NULL OR m.entry_at>=v_start OR m.exit_at>=v_start)) r);
END;
$fn$;
REVOKE ALL ON FUNCTION public.sir_reception_list_movements() FROM PUBLIC,anon,sir_gate_user;
GRANT EXECUTE ON FUNCTION public.sir_reception_list_movements() TO authenticated;
COMMIT;
