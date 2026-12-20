// يحفظ صفحة الحضور في الموبايل لتفتح حتى بلا نت. طلبات Supabase لا تُخزَّن أبداً.
// ومن إصدار 64: يرسل التسجيلات المحفوظة بلا نت وحده عند رجوع النت، حتى لو الصفحة مقفولة (أندرويد/Chrome: Background Sync).
const CACHE = 'att-v2';
const FILES = ['./', './index.html', './manifest.json'];
const SUPABASE_URL = 'https://bgvvlzyuflkcvzynzygq.supabase.co';
const SUPABASE_KEY = 'sb_publishable_I2P_pxog0x3KQF475FgySA_WfYCHMKK';   // المفتاح العام فقط
self.addEventListener('install', e => { e.waitUntil(caches.open(CACHE).then(c => c.addAll(FILES))); self.skipWaiting(); });
self.addEventListener('activate', e => { e.waitUntil(caches.keys().then(ks => Promise.all(ks.filter(k => k !== CACHE).map(k => caches.delete(k))))); self.clients.claim(); });
self.addEventListener('fetch', e => {
  const u = new URL(e.request.url);
  if (e.request.method !== 'GET' || u.origin !== location.origin) return;   // supabase وغيرها: مباشرة للشبكة
  // الشبكة أولاً (لتصل التحديثات)، والنسخة المحفوظة عند انقطاع النت
  e.respondWith(fetch(e.request).then(r => { const c = r.clone(); caches.open(CACHE).then(x => x.put(e.request, c)); return r; })
    .catch(() => caches.match(e.request).then(r => r || caches.match('./index.html'))));
});

// ── الطابور المشترك مع الصفحة (IndexedDB: الصفحة تكتب، والعامل الخلفي يرسل ويحذف) ──
function idb() {
  return new Promise((ok, fail) => { const r = indexedDB.open('att', 1);
    r.onupgradeneeded = () => r.result.createObjectStore('q');
    r.onsuccess = () => ok(r.result); r.onerror = () => fail(r.error); });
}
function tx(db, mode, fn) {
  return new Promise((ok, fail) => { const t = db.transaction('q', mode), st = t.objectStore('q'); const out = fn(st);
    t.oncomplete = () => ok(out && out.result); t.onerror = () => fail(t.error); });
}
async function flushIdb() {
  const db = await idb();
  const keys = await tx(db, 'readonly', st => st.getAllKeys()), items = await tx(db, 'readonly', st => st.getAll());
  let sent = 0, failed = false;
  for (let i = 0; i < items.length; i++) {
    try {
      const r = await fetch(`${SUPABASE_URL}/rest/v1/rpc/att_checkin`, { method: 'POST',
        headers: { 'apikey': SUPABASE_KEY, 'Authorization': 'Bearer ' + SUPABASE_KEY, 'Content-Type': 'application/json' }, body: JSON.stringify(items[i]) });
      if (!r.ok) { failed = true; continue; }
      await r.json();                                          // قُبل، أو «وصل من قبل»، أو رُفض نهائياً: لا يُعاد
      await tx(db, 'readwrite', st => st.delete(keys[i])); sent++;
    } catch (e) { failed = true; }
  }
  if (sent) (await self.clients.matchAll({ type: 'window' })).forEach(c => c.postMessage({ type: 'att-sent', n: sent }));
  if (failed) throw new Error('retry');                        // المتصفح يعيد المحاولة لاحقاً
}
self.addEventListener('sync', e => { if (e.tag === 'att-flush') e.waitUntil(flushIdb()); });
self.addEventListener('message', e => { if (e.data === 'att-flush') e.waitUntil(flushIdb().catch(() => {})); });
