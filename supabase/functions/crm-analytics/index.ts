import { analyticsPayload } from "../../../crm/analytics.mjs";

Deno.serve(async (request) => {
  const origin = Deno.env.get("CRM_ANALYTICS_ORIGIN") ?? "https://sir.net.in";
  const headers = {
    "Access-Control-Allow-Origin": origin,
    "Access-Control-Allow-Headers": "authorization, apikey, x-client-info, content-type",
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Vary": "Origin",
  };
  const reply = (status: number) => new Response(null, { status, headers });
  if (request.headers.get("Origin") !== origin) return reply(403);
  if (request.method === "OPTIONS") return reply(204);
  if (request.method !== "POST") return reply(405);
  const secret = Deno.env.get("CRM_GA4_API_SECRET");
  if (!secret) return reply(204);
  const token = request.headers.get("Authorization");
  const key = Deno.env.get("SUPABASE_ANON_KEY");
  if (!token || !key) return reply(401);
  try {
    const input = await request.json();
    const payload = analyticsPayload(input?.feature);
    if (!payload) return reply(400);
    const role = await fetch(`${Deno.env.get("SUPABASE_URL")}/rest/v1/rpc/crm_whoami`, {
      method: "POST", headers: { apikey: key, Authorization: token, "Content-Type": "application/json" },
      body: "{}", signal: AbortSignal.timeout(5000),
    });
    if (!role.ok || !(await role.json())?.role) return reply(403);
    const ga = new URL("https://www.google-analytics.com/mp/collect");
    ga.searchParams.set("measurement_id","G-4ZCZP0DS9T");
    ga.searchParams.set("api_secret",secret);
    const result = await fetch(ga, {
      method:"POST",headers:{"Content-Type":"application/json"},
      body:JSON.stringify(payload),signal:AbortSignal.timeout(5000),
    });
    return reply(result.ok?204:502);
  } catch {
    return reply(502);
  }
});
