const ASSET_CACHE = 'snaglist-install-v1';
const INSTALL_ASSETS = ['/snaglist-180.png', '/snaglist-192.png', '/snaglist-512.png'];

self.addEventListener('install', event => {
  event.waitUntil(caches.open(ASSET_CACHE).then(cache => cache.addAll(INSTALL_ASSETS)));
  self.skipWaiting();
});

self.addEventListener('activate', event => {
  event.waitUntil(
    caches.keys().then(keys => Promise.all(keys
      .filter(key => key.startsWith('snaglist-install-') && key !== ASSET_CACHE)
      .map(key => caches.delete(key))))
      .then(() => self.clients.claim())
  );
});

self.addEventListener('fetch', event => {
  const request = event.request;
  const url = new URL(request.url);
  if (request.method !== 'GET' || url.origin !== self.location.origin) return;

  if (request.mode === 'navigate') {
    event.respondWith(fetch(request).catch(() => new Response(
      '<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>SnagList is offline</title><body style="font:17px system-ui;padding:24px;background:#f6f3ed;color:#313131"><h1>SnagList is offline</h1><p>Reconnect to load your projects.</p><button onclick="location.reload()">Try again</button></body></html>',
      {status:503,headers:{'Content-Type':'text/html; charset=utf-8','Cache-Control':'no-store'}}
    )));
    return;
  }

  if (INSTALL_ASSETS.includes(url.pathname)) {
    event.respondWith(caches.match(request).then(cached => cached || fetch(request)));
  }
});
