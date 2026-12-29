// الشبكة أولًا، والنسخة المخزنة عند انقطاعها. لا يخزن أي طلب إلى Supabase.
const C="hifz-1";
self.addEventListener("install",()=>self.skipWaiting());
self.addEventListener("activate",e=>e.waitUntil(self.clients.claim()));
self.addEventListener("fetch",e=>{
  const u=new URL(e.request.url);
  const ok=u.href.startsWith(self.registration.scope)||["cdn.jsdelivr.net","fonts.googleapis.com","fonts.gstatic.com"].includes(u.hostname);
  if(e.request.method!=="GET"||!ok)return;
  e.respondWith(fetch(e.request).then(r=>{if(r.ok||r.type==="opaque"){const c=r.clone();e.waitUntil(caches.open(C).then(k=>k.put(e.request,c)))}return r}).catch(()=>caches.match(e.request).then(r=>r||Response.error())));
});
