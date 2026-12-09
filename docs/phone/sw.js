// Shows the messages DIT Monitor sends from the Mac. They arrive encrypted for this phone only;
// the browser decrypts them before this runs.
self.addEventListener("install", () => self.skipWaiting());
self.addEventListener("activate", event => event.waitUntil(self.clients.claim()));

self.addEventListener("push", event => {
  let message = {};
  try {
    message = event.data ? event.data.json() : {};
  } catch {
    message = { body: event.data ? event.data.text() : "" };
  }
  event.waitUntil(self.registration.showNotification(message.title || "DIT Monitor", {
    body: message.body || "",
    icon: "icon-192.png",
    timestamp: message.time ? message.time * 1000 : Date.now(),
    data: { url: self.registration.scope },
  }));
});

// A tap opens the page, or brings it forward when it is already open.
self.addEventListener("notificationclick", event => {
  event.notification.close();
  event.waitUntil(self.clients.matchAll({ type: "window", includeUncontrolled: true }).then(windows => {
    if (windows.length) return windows[0].focus();
    return self.clients.openWindow(event.notification.data.url);
  }));
});
