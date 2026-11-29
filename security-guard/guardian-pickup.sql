BEGIN;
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
COMMIT;
