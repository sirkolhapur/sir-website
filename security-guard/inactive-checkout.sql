BEGIN;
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
COMMIT;
