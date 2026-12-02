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
