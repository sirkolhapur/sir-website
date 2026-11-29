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
COMMIT;
