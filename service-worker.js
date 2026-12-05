/* DAVIMART root-scoped service worker.
   Intentionally leaves marketplace pages and account data network-only. */
self.addEventListener("install", function () {
  self.skipWaiting();
});
self.addEventListener("activate", function (event) {
  event.waitUntil(self.clients.claim());
});
