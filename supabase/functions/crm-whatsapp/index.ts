import { createCommunicationService, createMetaProvider } from "../../../crm/communication.mjs";

Deno.serve(async (request) => {
  const env = (name: string) => Deno.env.get(name) ?? "";
  const url = new URL(request.url);
  if (request.method === "GET") {
    const token = env("CRM_META_VERIFY_TOKEN");
    if (token && url.searchParams.get("hub.mode") === "subscribe" && url.searchParams.get("hub.verify_token") === token) {
      return new Response(url.searchParams.get("hub.challenge") ?? "", { headers: { "Content-Type": "text/plain" } });
    }
    return new Response(null, { status: 403 });
  }
  if (request.method !== "POST") return new Response(null, { status: 405 });
  if (env("CRM_META_ENABLED") !== "true") return new Response(null, { status: 503 });
  const key = env("SUPABASE_SERVICE_ROLE_KEY");
  async function rpc(name: string, input: unknown) {
    const response = await fetch(`${env("SUPABASE_URL")}/rest/v1/rpc/${name}`, {
      method: "POST",
      headers: { apikey: key, Authorization: `Bearer ${key}`, "Content-Type": "application/json" },
      body: JSON.stringify(input),
      signal: AbortSignal.timeout(10000),
    });
    if (!response.ok) throw new Error("Message database operation failed");
    return response.json();
  }
  try {
    const provider = createMetaProvider({
      version: env("CRM_META_GRAPH_VERSION"), phoneNumberId: env("CRM_META_PHONE_NUMBER_ID"),
      accessToken: env("CRM_META_ACCESS_TOKEN"), appSecret: env("CRM_META_APP_SECRET"),
    });
    if (request.headers.has("x-hub-signature-256")) {
      const body = new Uint8Array(await request.arrayBuffer());
      if (body.length > 1024 * 1024) return new Response(null, { status: 413 });
      if (!await provider.verifyWebhook(body, request.headers)) return new Response(null, { status: 403 });
      const service = createCommunicationService({
        provider: { ...provider, verifyWebhook: async () => true },
        store: { applyVerifiedEvent: (event: {id: string; messageId: string; status: string}) =>
          rpc("crm_record_message_event", { p_event: event.id, p_provider: event.messageId, p_state: event.status }) },
      });
      await service.handleWebhook({ body, headers: request.headers });
      for (const message of provider.parseInbound(body)) {
        await rpc("crm_record_inbound", { p_id: message.id, p_phone: message.phone, p_body: message.body,
          p_media_type: message.mediaType, p_media_id: message.mediaId });
      }
      return new Response(null, { status: 204 });
    }
    const secret = env("CRM_MESSAGE_SCHEDULER_SECRET");
    if (!secret || request.headers.get("Authorization") !== `Bearer ${secret}`) return new Response(null, { status: 401 });
    const jobs = await rpc("crm_lease_messages", {});
    for (const job of jobs) {
      let id = null, outcome = "unknown";
      try {
        id = (await provider.sendTemplate(job)).messageId ?? null;
        if (id) outcome = "accepted";
      } catch (error) {
        if (error instanceof Error && "retryable" in error) outcome = error.retryable ? "retry" : "failed";
      }
      await rpc("crm_finish_message", { p_token: job.lease_token, p_provider: id, p_outcome: outcome });
    }
    return Response.json({ processed: jobs.length });
  } catch {
    return Response.json({ error: "Message processing failed" }, { status: 502 });
  }
});
