BEGIN;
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
COMMIT;
