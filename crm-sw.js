// Only shows CRM reminder notifications; it does not intercept any request.
self.addEventListener("notificationclick", (event) => {
  event.notification.close();
  event.waitUntil(self.clients.matchAll({ type: "window", includeUncontrolled: true }).then((list) => {
    const open = list.find((c) => c.url.includes("/crm.html"));
    if (open) return open.focus();
    return self.clients.openWindow("crm.html");
  }));
});
