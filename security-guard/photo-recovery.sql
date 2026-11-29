BEGIN;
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
COMMIT;
