import { processReminders } from "../../../crm/reminder-worker.mjs";

Deno.serve(async (request) => {
  const schedulerSecret = Deno.env.get("CRM_REMINDER_SCHEDULER_SECRET");
  if (request.method !== "POST") return new Response(null, { status: 405 });
  if (!schedulerSecret || request.headers.get("Authorization") !== `Bearer ${schedulerSecret}`) {
    return new Response(null, { status: 401 });
  }
  const databaseUrl = Deno.env.get("SUPABASE_URL");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const notificationUrl = Deno.env.get("CRM_NOTIFICATION_URL");
  const notificationToken = Deno.env.get("CRM_NOTIFICATION_TOKEN");
  if (!databaseUrl || !serviceKey || !notificationUrl || !notificationToken) {
    return Response.json({ error: "Reminder configuration is incomplete" }, { status: 503 });
  }
  async function rpc(name: string, payload: unknown) {
    const response = await fetch(`${databaseUrl}/rest/v1/rpc/${name}`, {
      method: "POST",
      headers: { apikey: serviceKey!, Authorization: `Bearer ${serviceKey}`, "Content-Type": "application/json" },
      body: JSON.stringify(payload),
      signal: AbortSignal.timeout(10000),
    });
    if (!response.ok) throw new Error("Reminder database operation failed");
    return response.json();
  }
  try {
    return Response.json(await processReminders({
      lease: (input: unknown) => rpc("crm_lease_reminders", input),
      finish: (input: unknown) => rpc("crm_finish_reminder", input),
      async send({ staffId, idempotencyKey, notification }) {
        const response = await fetch(notificationUrl!, {
          method: "POST",
          headers: { Authorization: `Bearer ${notificationToken}`, "Content-Type": "application/json", "Idempotency-Key": idempotencyKey },
          body: JSON.stringify({ staffId, ...notification }),
          signal: AbortSignal.timeout(5000),
        });
        if (!response.ok) throw new Error("Reminder delivery failed");
      },
      advanceMinutes: Number(Deno.env.get("CRM_REMINDER_ADVANCE_MINUTES") ?? 15),
      overdueMinutes: Number(Deno.env.get("CRM_REMINDER_OVERDUE_MINUTES") ?? 60),
    }));
  } catch {
    return Response.json({ error: "Reminder processing failed" }, { status: 502 });
  }
});
