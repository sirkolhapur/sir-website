begin;
-- Search only rows visible under existing CRM RLS. No cross-counsellor data disclosure.
create or replace function public.crm_find_phone_matches_v1(p_phone text)
returns table(id uuid, student_name text, status text)
language plpgsql stable security invoker set search_path='' as $$
declare v_phone text := right(regexp_replace(coalesce(p_phone,''),'[^0-9]','','g'),10);
begin
 if auth.uid() is null or public.crm_role() is null then raise exception 'CRM access required' using errcode='42501'; end if;
 if length(v_phone)<>10 then raise exception 'Enter a valid mobile number' using errcode='22023'; end if;
 return query select a.id,a.student_name,a.status::text from public.admissions a
 where right(regexp_replace(coalesce(a.phone,''),'[^0-9]','','g'),10)=v_phone
 order by a.created_at desc limit 20;
end;
$$;
revoke all on function public.crm_find_phone_matches_v1(text) from public,anon;
grant execute on function public.crm_find_phone_matches_v1(text) to authenticated;
commit;
