// LEGENDS_STYLE — service worker
// يخلّي الموقع قابل للتثبيت كتطبيق، ويفتح آخر نسخة دائماً (الشبكة أولاً).
// ما يخزّن بيانات المنتجات ولا الطلبات؛ الصور يتكفّل فيها كاش المتصفح العادي.
const CACHE = "legends-shell-v1";

self.addEventListener("install", () => self.skipWaiting());

self.addEventListener("activate", event => {
  event.waitUntil((async () => {
    for (const key of await caches.keys()) if (key !== CACHE) await caches.delete(key);
    await self.clients.claim();
  })());
});

self.addEventListener("fetch", event => {
  const req = event.request;
  if (req.method !== "GET" || req.mode !== "navigate") return;
  event.respondWith((async () => {
    try {
      const fresh = await fetch(req);
      if (fresh.ok) (await caches.open(CACHE)).put("./", fresh.clone());
      return fresh;
    } catch {
      return (await caches.match("./")) || Response.error();
    }
  })());
});
