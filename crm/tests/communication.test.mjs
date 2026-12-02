import test from "node:test";
import assert from "node:assert/strict";
import {createCommunicationService,nextDeliveryStatus} from "../communication.mjs";

test("mock transport acceptance and authenticated delivery are distinct and events are idempotent",async()=>{
  const seen=new Set();
  let status;
  const provider={
    sendTemplate:async()=>({messageId:"mock-1"}),
    verifyWebhook:async(_,headers)=>headers.signature==="mock-trusted",
    parseEvents:async(body)=>JSON.parse(body),
  };
  const store={
    hasOptIn:async()=>true,
    enqueue:async(message)=>message,
    accept:async()=>{ status="accepted"; },
    applyVerifiedEvent:async(event,advance)=>{
      if(seen.has(event.id)) return;
      seen.add(event.id);
      status=advance(status,event.status);
    },
  };
  const service=createCommunicationService({provider,store});
  const actor={id:"actor-1",canSend:true,canAccessRecipient:id=>id==="student-1"};
  const job=await service.submit({actor,recipient:"student-1",requestId:"request-1",template:{id:"demo",approved:true}});
  await service.deliver(job);
  assert.equal(status,"accepted");
  const body=JSON.stringify([{id:"event-1",messageId:"mock-1",status:"delivered"}]);
  await assert.rejects(service.handleWebhook({body,headers:{}}),/signature/);
  assert.equal(status,"accepted");
  await service.handleWebhook({body,headers:{signature:"mock-trusted"}});
  await service.handleWebhook({body,headers:{signature:"mock-trusted"}});
  assert.equal(status,"delivered");
  assert.equal(seen.size,1);
  assert.equal(nextDeliveryStatus(status,"failed"),"delivered");
});

test("messaging requires authorization and rechecks consent before transport",async()=>{
  let allowed=true;
  let attempts=0;
  const store={hasOptIn:async()=>allowed,enqueue:async(job)=>job,cancel:async()=> "cancelled"};
  const provider={sendTemplate:async()=>{ attempts++; }};
  const service=createCommunicationService({provider,store});
  const payload={actor:{id:"actor",canSend:true,canAccessRecipient:id=>id==="permitted"},recipient:"permitted",
    requestId:"request",template:{id:"demo",approved:true}};
  await assert.rejects(service.submit({...payload,recipient:"other"}),/access/);
  await assert.rejects(service.submit({...payload,template:{approved:false}}),/template/);
  const job=await service.submit(payload);
  allowed=false;
  assert.equal(await service.deliver(job),"cancelled");
  assert.equal(attempts,0);
  await assert.rejects(service.submit(payload),/consent/);
});
