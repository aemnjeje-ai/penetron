// يحفظ صفحة الحضور في الموبايل لتفتح حتى بلا نت. طلبات Supabase لا تُخزَّن أبداً.
const CACHE = 'att-v1';
const FILES = ['./', './index.html', './manifest.json'];
self.addEventListener('install', e => { e.waitUntil(caches.open(CACHE).then(c => c.addAll(FILES))); self.skipWaiting(); });
self.addEventListener('activate', e => { e.waitUntil(caches.keys().then(ks => Promise.all(ks.filter(k => k !== CACHE).map(k => caches.delete(k))))); self.clients.claim(); });
self.addEventListener('fetch', e => {
  const u = new URL(e.request.url);
  if (e.request.method !== 'GET' || u.origin !== location.origin) return;   // supabase وغيرها: مباشرة للشبكة
  // الشبكة أولاً (لتصل التحديثات)، والنسخة المحفوظة عند انقطاع النت
  e.respondWith(fetch(e.request).then(r => { const c = r.clone(); caches.open(CACHE).then(x => x.put(e.request, c)); return r; })
    .catch(() => caches.match(e.request).then(r => r || caches.match('./index.html'))));
});
