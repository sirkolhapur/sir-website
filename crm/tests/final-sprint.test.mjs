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
