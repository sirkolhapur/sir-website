import assert from "node:assert/strict";
import test from "node:test";
import {processReminders} from "../reminder-worker.mjs";
import {reportWorkbook} from "../../js/sir-crm-export.mjs";
import {createMetaProvider} from "../communication.mjs";

test("Excel workbook stores spreadsheet-like input as escaped literal text",async()=>{
  const workbook=reportWorkbook([["=1+1","<&"],[10]]);
  const bytes=new Uint8Array(await workbook.arrayBuffer());
  assert.equal(new DataView(bytes.buffer).getUint32(0,true),0x04034b50);
  const physical=new TextDecoder().decode(bytes);
  assert.match(physical,/<c t="inlineStr"><is><t xml:space="preserve">=1\+1<\/t>/);
  assert.match(physical,/&lt;&amp;/);
  assert.doesNotMatch(physical,/<f>/);
});
test("reminder delivery uses an idempotency key and generic lock-screen content",async()=>{
  const completed=[];
  const sends=[];
  const job={task_id:99,staff_id:"synthetic-staff",kind:"due",lease_token:"lease"};
  const result=await processReminders({
    lease:async()=>[job,job],
    finish:async(input)=>{completed.push(input);return true;},
    send:async(message)=>{sends.push(message);if(sends.length===2)throw Error("mock failure");},
  });
  assert.deepEqual(result,{sent:1,failed:1});
  assert.equal(sends[0].idempotencyKey,sends[1].idempotencyKey);
  assert.deepEqual(Object.keys(sends[0].notification),["title","body"]);
  assert.deepEqual(completed.map(row=>row.p_sent),[true,false]);
});
test("Meta transport is mocked and authenticates the raw webhook body",async()=>{
  let outbound;
  const adapter=createMetaProvider({version:"v27.0",phoneNumberId:"1234",accessToken:"mock",appSecret:"synthetic",
    transport:async(url,request)=>{outbound={url,data:JSON.parse(request.body)};return Response.json({messages:[{id:"mock"}]});}});
  assert.deepEqual(await adapter.sendTemplate({to:"910000000000",template_name:"test",language:"en_US"}),{messageId:"mock"});
  assert.match(outbound.url,/\/1234\/messages$/);
  assert.equal(outbound.data.template.name,"test");
  const body=JSON.stringify({object:"whatsapp_business_account",entry:[{changes:[{field:"messages",value:{
    metadata:{phone_number_id:"1234"},statuses:[{id:"mock",status:"sent",timestamp:"1"}],
  }}]}]});
  const encoder=new TextEncoder();
  const key=await crypto.subtle.importKey("raw",encoder.encode("synthetic"),{name:"HMAC",hash:"SHA-256"},false,["sign"]);
  const signature=Buffer.from(await crypto.subtle.sign("HMAC",key,encoder.encode(body))).toString("hex");
  const headers=new Headers({"X-Hub-Signature-256":"sha256="+signature});
  assert.equal(await adapter.verifyWebhook(body,headers),true);
  assert.equal(await adapter.verifyWebhook(body+" ",headers),false);
  assert.deepEqual(adapter.parseEvents(body),[{id:"mock:sent:1",messageId:"mock",status:"sent"}]);
});

test("GA4 payload rejects unsanctioned values and contains no identifiers from input",async()=>{
  const {analyticsPayload}=await import("../analytics.mjs");
  assert.equal(analyticsPayload({feature:"home",student:"Synthetic Student"}),null);
  assert.equal(analyticsPayload("search:0000000000"),null);
  const payload=analyticsPayload("reports");
  assert.deepEqual(payload.events,[{name:"crm_feature_open",params:{feature:"reports"}}]);
  assert.notEqual(payload.client_id,analyticsPayload("reports").client_id);
});

import {createAiSensyProvider} from "../aisensy-provider.mjs";
test("AiSensy maps approved campaign parameters and distinguishes acceptance from delivery",async()=>{
  let outbound;
  const adapter=createAiSensyProvider({apiKey:"synthetic",campaigns:{"welcome:en":{name:"test_campaign",paramCount:1}},
    transport:async(url,request)=>{outbound={url,data:JSON.parse(request.body)};return new Response(null,{status:200});}});
  const result=await adapter.sendTemplate({template_name:"welcome",language:"en",to:"919999999999",userName:"Synthetic",templateParams:["Synthetic"]});
  assert.deepEqual(result,{accepted:true,messageId:null});
  assert.equal(outbound.url,"https://backend.aisensy.com/campaign/t1/api/v2");
  assert.equal(outbound.data.campaignName,"test_campaign");
  assert.equal(outbound.data.destination,"+919999999999");
  assert.deepEqual(outbound.data.templateParams,["Synthetic"]);
});
test("AiSensy rejects unmapped campaigns and missing parameters before sending",async()=>{
  const adapter=createAiSensyProvider({apiKey:"synthetic",campaigns:{"welcome:en":{name:"test",paramCount:1}},transport:async()=>{assert.fail("Unexpected network request");}});
  const job={template_name:"welcome",language:"en",to:"919999999999",userName:"Synthetic"};
  await assert.rejects(adapter.sendTemplate(job),{retryable:false});
  await assert.rejects(adapter.sendTemplate({...job,template_name:"unknown",templateParams:["x"]}),{retryable:false});
});
test("AiSensy ambiguous server failure does not request automatic retry",async()=>{
  const job={template_name:"welcome",language:"en",to:"919999999999",userName:"Synthetic"};
  const adapter=createAiSensyProvider({apiKey:"synthetic",campaigns:{"welcome:en":{name:"test",paramCount:0}},transport:async()=>new Response(null,{status:502})});
  await assert.rejects(adapter.sendTemplate(job),error=>error.retryable===undefined);
});

import {runAiSensyQueue,prepareAiSensyJob} from "../aisensy-worker.mjs";
test("AiSensy queue maps lead data and does not invent a delivery receipt",async()=>{
  const campaigns={"welcome:en":{name:"welcome_campaign",paramCount:2,fields:["parent_name","student_name"]}};
  const job={lease_token:"synthetic-lease",template_name:"welcome",language:"en",to:"919999999999",student_name:"Student",parent_name:"Parent"};
  const calls=[];
  const rpc=async(name,args)=>{calls.push({name,args});return name==="crm_lease_aisensy_messages"?[job]:true;};
  const provider={sendTemplate:async(payload)=>{assert.deepEqual(payload.templateParams,["Parent","Student"]);return {accepted:true,messageId:null};}};
  assert.deepEqual(await runAiSensyQueue({rpc,provider,campaigns}),{processed:1});
  assert.deepEqual(calls[1],{name:"crm_finish_aisensy_message",args:{p_token:"synthetic-lease",p_outcome:"accepted"}});
  assert.throws(()=>prepareAiSensyJob({...job,parent_name:null},campaigns),{retryable:false});
});
test("AiSensy queue leaves ambiguous transport failures unknown",async()=>{
  const campaigns={"welcome:en":{name:"welcome_campaign",paramCount:0,fields:[]}};
  const job={lease_token:"synthetic",template_name:"welcome",language:"en",to:"919999999999",student_name:"Student"};
  const outcomes=[];
  await runAiSensyQueue({campaigns,rpc:async(name,args)=>name==="crm_lease_aisensy_messages"?[job]:outcomes.push(args.p_outcome),provider:{sendTemplate:async()=>{throw new Error("timeout");}}});
  assert.deepEqual(outcomes,["unknown"]);
});

test("Scholarship campaign requires the approved poster and passes media to AiSensy",async()=>{
  const key="sir_sage_scholarship_invite:mr";
  const job={template_name:"sir_sage_scholarship_invite",language:"mr",to:"919999999999",userName:"Synthetic",templateParams:[]};
  const media={url:"https://sir.net.in/talent-hunt/sage-scholarship-2026.jpg",filename:"sage-scholarship-2026.jpg"};
  let payload;
  const transport=async(url,request)=>{payload=JSON.parse(request.body);return new Response(null,{status:200});};
  const adapter=createAiSensyProvider({apiKey:"synthetic",campaigns:{[key]:{name:"SIR SAGE Scholarship Invite",paramCount:0,media}},transport});
  await adapter.sendTemplate(job);
  assert.deepEqual(payload.media,media);
  assert.deepEqual(payload.templateParams,[]);
  const invalid=createAiSensyProvider({apiKey:"synthetic",campaigns:{[key]:{name:"SIR SAGE Scholarship Invite",paramCount:0}},transport:async()=>assert.fail("Missing media must not send")});
  await assert.rejects(invalid.sendTemplate(job),{retryable:false});
});

test("SAGE dispatch cutoff is inclusive and does not block unrelated campaigns",async()=>{
  const deadline=Date.parse("2026-12-20T11:00:00+05:30");
  const campaigns={"sir_sage_scholarship_invite:mr":{name:"SAGE",paramCount:0,fields:[]},"welcome:en":{name:"Welcome",paramCount:0,fields:[]}};
  for(const [time,expected] of [[deadline-1,["accepted","accepted"]],[deadline,["failed","accepted"]],[deadline+1,["failed","accepted"]]]){
    const outcomes=[],sent=[];
    const jobs=[{template_name:"sir_sage_scholarship_invite",language:"mr"},{template_name:"welcome",language:"en"}].map((j,i)=>({...j,lease_token:String(i),student_name:"Synthetic",to:"919999999999"}));
    await runAiSensyQueue({campaigns,now:()=>time,rpc:async(name,args)=>name==="crm_lease_aisensy_messages"?jobs:outcomes.push(args.p_outcome),provider:{sendTemplate:async(job)=>{sent.push(job.template_name);return {accepted:true};}}});
    assert.deepEqual(outcomes,expected);
    assert.equal(sent.includes("sir_sage_scholarship_invite"),time<deadline);
  }
});
