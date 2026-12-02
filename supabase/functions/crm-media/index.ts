const maxSize = 10 * 1024 * 1024;
const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
Deno.serve(async (request) => {
  const env = (key: string) => Deno.env.get(key) ?? "";
  const origin = env("CRM_MEDIA_ORIGIN") || "https://sir.net.in";
  const headers = {
    "Access-Control-Allow-Origin": origin,
    "Access-Control-Allow-Headers": "authorization, apikey, x-client-info, content-type",
    "Access-Control-Allow-Methods": "POST, OPTIONS", "Vary": "Origin", "Cache-Control": "no-store",
  };
  const reply = (status: number) => new Response(null,{status,headers});
  if(request.headers.get("Origin")!==origin) return reply(403);
  if(request.method==="OPTIONS") return reply(204);
  if(request.method!=="POST") return reply(405);
  const jwt=request.headers.get("Authorization");
  const database=env("SUPABASE_URL"), anon=env("SUPABASE_ANON_KEY"), service=env("SUPABASE_SERVICE_ROLE_KEY");
  const access=env("CRM_META_ACCESS_TOKEN"), version=env("CRM_META_GRAPH_VERSION");
  if(!jwt) return reply(401);
  if(!database || !anon || !service || !access || !/^v\d+\.\d+$/.test(version)) return reply(503);
  try {
    const {message}=await request.json();
    if(typeof message!=="string" || !uuid.test(message)) return reply(400);
    const authHeaders={apikey:anon,Authorization:jwt,"Content-Type":"application/json"};
    const [account,profile]=await Promise.all([
      fetch(database+"/auth/v1/user",{headers:authHeaders,signal:AbortSignal.timeout(5000)}),
      fetch(database+"/rest/v1/rpc/crm_whoami",{method:"POST",headers:authHeaders,body:"{}",signal:AbortSignal.timeout(5000)}),
    ]);
    if(!account.ok || !profile.ok) return reply(403);
    const user=await account.json(), crm=await profile.json();
    if(!user?.id || !crm?.role) return reply(403);
    const lookup=await fetch(database+"/rest/v1/rpc/crm_media_for_actor",{
      method:"POST",headers:{apikey:service,Authorization:"Bearer "+service,"Content-Type":"application/json"},
      body:JSON.stringify({p_message:message,p_actor:user.id,p_role:crm.role,p_staff:crm.staff_id || null}),
      signal:AbortSignal.timeout(5000),
    });
    if(!lookup.ok) return reply(502);
    const id=await lookup.json();
    if(typeof id!=="string" || !/^\d+$/.test(id)) return reply(404);
    const metaHeaders={Authorization:"Bearer "+access};
    const graphUrl=new URL("https://graph.facebook.com/"+version+"/"+id);
    const accountPhone=env("CRM_META_PHONE_NUMBER_ID");
    if(!/^\d+$/.test(accountPhone)) return reply(503);
    graphUrl.searchParams.set("phone_number_id",accountPhone);
    const meta=await fetch(graphUrl,{headers:metaHeaders,redirect:"error",signal:AbortSignal.timeout(5000)});
    if(!meta.ok) return reply(404);
    const description=await meta.json();
    const url=new URL(description.url);
    if(url.protocol!=="https:" || url.hostname!=="lookaside.fbsbx.com" || url.port || url.username || url.password ||
       !Number.isFinite(Number(description.file_size)) || Number(description.file_size)>maxSize) return reply(413);
    const file=await fetch(url,{headers:metaHeaders,redirect:"error",signal:AbortSignal.timeout(10000)});
    if(!file.ok || !file.body) return reply(502);
    const reader=file.body.getReader();
    const chunks: Uint8Array[]=[];
    let size=0;
    for(;;){
      const {value,done}=await reader.read();
      if(done) break;
      size+=value.byteLength;
      if(size>maxSize){await reader.cancel();return reply(413);}
      chunks.push(value);
    }
    return new Response(new Blob(chunks,{type:"application/octet-stream"}),{headers:{
      ...headers,"Content-Type":"application/octet-stream","Content-Disposition":"attachment; filename=whatsapp-attachment",
      "X-Content-Type-Options":"nosniff",
    }});
  } catch { return reply(502); }
});
