import assert from "node:assert/strict";
import test from "node:test";
import {createDraftStore} from "../../js/sir-crm-drafts.mjs";

const setup = () => {
  const memory=new Map();
  return {getItem:key=>memory.get(key),setItem:(key,value)=>memory.set(key,value),removeItem:key=>memory.delete(key)};
};
test("same account can recover call, note and follow-up drafts and retry keys after reload",()=>{
  const storage=setup(), original=createDraftStore(storage);
  original.open("staff-one");
  original.set("call:lead",{text:"Synthetic call",next:"2026-12-03T15:30",requestId:"request"});
  original.set("note:lead",{text:"Synthetic note"});
  original.set("task:one",{next:"2026-12-03T15:30"});
  const refreshed=createDraftStore(storage);
  refreshed.open("staff-one");
  assert.equal(refreshed.get("call:lead").requestId,"request");
  assert.equal(refreshed.get("note:lead").text,"Synthetic note");
  assert.equal(refreshed.get("task:one").next,"2026-12-03T15:30");
});
test("account switch and sign out remove access to former draft contents",()=>{
  const storage=setup(), original=createDraftStore(storage);
  original.open("staff-one");
  original.set("note:lead",{text:"Synthetic note"});
  original.open("staff-two");
  assert.equal(original.get("note:lead"),undefined);
  original.open("staff-one");
  assert.equal(original.get("note:lead"),undefined);
  original.set("call:lead",{text:"Synthetic call"});
  original.clear();
  const refreshed=createDraftStore(storage);
  refreshed.open("staff-one");
  assert.equal(refreshed.get("call:lead"),undefined);
});

test("media gateway denies missing lead access and forbids untrusted download hosts",async()=>{
  const vm=await import("node:vm");
  const {stripTypeScriptTypes}=await import("node:module");
  const {readFile}=await import("node:fs/promises");
  const source=await readFile(new URL("../../supabase/functions/crm-media/index.ts",import.meta.url),"utf8");
  const env={
    SUPABASE_URL:"https://database.test", SUPABASE_ANON_KEY:"mock-anon",
    SUPABASE_SERVICE_ROLE_KEY:"mock-service", CRM_META_ACCESS_TOKEN:"mock-meta",
    CRM_META_GRAPH_VERSION:"v27.0", CRM_META_PHONE_NUMBER_ID:"123",
  };
  const calls=[];
  let handle, mode="denied";
  const transport=async(input, options)=>{
    const url=String(input);
    calls.push(url);
    if(url.endsWith("/auth/v1/user")) return Response.json({id:"synthetic-user"});
    if(url.endsWith("/crm_whoami")) return Response.json({role:"counsellor",staff_id:"synthetic-staff"});
    if(url.endsWith("/crm_media_for_actor")) {
      assert.equal(options.headers.Authorization,"Bearer mock-service");
      assert.equal(JSON.parse(options.body).p_staff,"synthetic-staff");
      return Response.json(mode==="denied"?null:"456");
    }
    if(url.startsWith("https://graph.facebook.com/")) {
      assert.equal(options.redirect,"error");
      return Response.json({url:mode==="unsafe"?"https://unexpected.test/media":"https://lookaside.fbsbx.com/media",file_size:2});
    }
    assert.equal(url,"https://lookaside.fbsbx.com/media");
    return new Response(new Uint8Array([1,2]));
  };
  vm.runInNewContext(stripTypeScriptTypes(source),{
    Deno:{env:{get:key=>env[key]},serve:callback=>{handle=callback;}},
    URL,Response,Blob,AbortSignal,fetch:transport,
  });
  const invoke=()=>handle(new Request("https://function.test",{
    method:"POST",headers:{Origin:"https://sir.net.in",Authorization:"Bearer mock-user"},
    body:JSON.stringify({message:"00000000-0000-4000-8000-000000000001"}),
  }));
  assert.equal((await invoke()).status,404);
  assert.equal(calls.some(url=>url.includes("facebook.com")),false);
  mode="unsafe";
  assert.equal((await invoke()).status,413);
  assert.equal(calls.some(url=>url.includes("unexpected.test")),false);
  mode="allowed";
  const download=await invoke();
  assert.equal(download.status,200);
  assert.match(download.headers.get("Content-Disposition"),/^attachment/);
  assert.deepEqual([...new Uint8Array(await download.arrayBuffer())],[1,2]);
});
