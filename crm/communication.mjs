const deliveryOrder = new Map([["accepted",0],["sent",1],["delivered",2],["read",3]]);
const validEvents = new Set([...deliveryOrder.keys(),"failed"]);

export function nextDeliveryStatus(current, incoming) {
  if (!validEvents.has(incoming)) return current;
  if (!current) return incoming;
  if (incoming==="failed") return (deliveryOrder.get(current) ?? -1)<2 ? incoming : current;
  if (current==="failed") return deliveryOrder.get(incoming)>=2 ? incoming : current;
  return deliveryOrder.get(incoming)>deliveryOrder.get(current) ? incoming : current;
}

export function createCommunicationService({provider,store}) {
  return {
    async submit({actor,recipient,template,scheduledAt=null,requestId}) {
      if (!actor?.canSend || !actor.canAccessRecipient(recipient)) throw new Error("Messaging access required.");
      if (!requestId || !template?.approved) throw new Error("An approved template and request ID are required.");
      if (!(await store.hasOptIn(recipient))) throw new Error("No current WhatsApp consent.");
      return store.enqueue({requestId,actorId:actor.id,recipient,templateId:template.id,scheduledAt});
    },
    async deliver(job) {
      if (!(await store.hasOptIn(job.recipient))) return store.cancel(job.id,"Consent withdrawn");
      // Transport acceptance is distinct from provider delivery evidence.
      const receipt=await provider.sendTemplate(job);
      if (!receipt?.messageId) throw new Error("Provider acceptance could not be confirmed.");
      return store.accept(job.id,receipt.messageId);
    },
    async handleWebhook({body,headers}) {
      if (!(await provider.verifyWebhook(body,headers))) throw new Error("Invalid provider signature.");
      const events=await provider.parseEvents(body);
      for(const event of events) {
        if (!event.id || !event.messageId || !validEvents.has(event.status)) continue;
        // The store must atomically deduplicate event.id and update the locked message.
        await store.applyVerifiedEvent(event,nextDeliveryStatus);
      }
    },
  };
}

export function createMetaProvider({version,phoneNumberId,accessToken,appSecret,transport=fetch}) {
  if (!/^v\d+\.\d+$/.test(version) || !/^\d+$/.test(phoneNumberId) || !accessToken || !appSecret) {
    throw new Error("Meta provider configuration is incomplete.");
  }
  return {
    async sendTemplate(job) {
      const response=await transport(`https://graph.facebook.com/${version}/${phoneNumberId}/messages`,{
        method:"POST",
        headers:{Authorization:`Bearer ${accessToken}`,"Content-Type":"application/json"},
        body:JSON.stringify({messaging_product:"whatsapp",to:job.to,type:"template",
          template:{name:job.template_name,language:{code:job.language}}}),
        signal:AbortSignal.timeout(10000),
      });
      if(!response.ok) {
        const error=new Error("Meta rejected the request.");
        error.retryable=response.status===429;
        throw error;
      }
      const result=await response.json();
      return {messageId:result.messages?.[0]?.id};
    },
    async verifyWebhook(body,headers) {
      const signature=headers.get("x-hub-signature-256");
      if(!/^sha256=[a-f\d]{64}$/i.test(signature || "")) return false;
      const key=await crypto.subtle.importKey("raw",new TextEncoder().encode(appSecret),{name:"HMAC",hash:"SHA-256"},false,["verify"]);
      const bytes=Uint8Array.from(signature.slice(7).match(/../g),pair=>parseInt(pair,16));
      return crypto.subtle.verify("HMAC",key,bytes,typeof body==="string"?new TextEncoder().encode(body):body);
    },
    parseInbound(body) {
      const payload=JSON.parse(typeof body==="string"?body:new TextDecoder().decode(body));
      if(payload.object!=="whatsapp_business_account") return [];
      const supportedMedia=new Set(["image","document","audio","video","sticker"]);
      return (payload.entry || []).flatMap(entry=>(entry.changes || []).flatMap(change=>{
        const value=change.value;
        if(change.field!=="messages" || value?.metadata?.phone_number_id!==phoneNumberId) return [];
        return (value.messages || []).filter(msg=>msg.id && /^(?:91)?\d{10}$/.test(msg.from || "")).map(msg=>{
          const media=supportedMedia.has(msg.type)?msg[msg.type]:null;
          return {id:msg.id,phone:msg.from,body:msg.text?.body ?? media?.caption ?? null,
            mediaType:media?msg.type:null,mediaId:media?.id ?? null};
        });
      }));
    },
    parseEvents(body) {
      const payload=JSON.parse(typeof body==="string"?body:new TextDecoder().decode(body));
      if(payload.object!=="whatsapp_business_account") return [];
      return (payload.entry || []).flatMap(entry=>(entry.changes || []).flatMap(change=>{
        const value=change.value;
        if(change.field!=="messages" || value?.metadata?.phone_number_id!==phoneNumberId) return [];
        return (value.statuses || []).map(status=>({
          id:`${status.id}:${status.status}:${status.timestamp}`, messageId:status.id, status:status.status,
        }));
      }));
    },
  };
}
