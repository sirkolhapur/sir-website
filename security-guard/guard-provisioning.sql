BEGIN;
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
COMMIT;
