// Keeps the whole tool on the phone: it starts from this copy at once and works without the mini PC. Saved settings wait here until it is back.
const C='negatives-1',S='pending';const db=()=>caches.open(S),later=async(u,b)=>(await db()).put(u,new Response(b))
async function flush(){const c=await db();for(const q of await c.keys()){const u=new URL(q.url),b=await(await c.match(q)).arrayBuffer(),r=await fetch(u,{method:'POST',body:b});if(r.ok||r.status===400)await c.delete(q)}}
self.addEventListener('install',e=>e.waitUntil(self.skipWaiting()));self.addEventListener('activate',e=>e.waitUntil(self.clients.claim()))
const quick=(p,ms)=>Promise.race([p,new Promise((_,n)=>setTimeout(()=>n(Error('slow')),ms))])
self.addEventListener('fetch',e=>{const q=e.request,u=new URL(q.url);if(u.origin!==location.origin||/^\/(files\/|relay|log)/.test(u.pathname))return
  if(q.method==='POST'){if(!/^\/(state|own)$/.test(u.pathname))return;e.respondWith((async()=>{const b=await q.arrayBuffer();await later(q.url,b);if(u.pathname==='/state'){const c=await caches.open(C),o=await c.match('/state');if(o){const j=await o.json();j.prefs=new TextDecoder().decode(b);await c.put('/state',new Response(JSON.stringify(j)))}}try{await quick(flush(),4000)}catch{}return new Response('ok')})());return}
  if(q.method!=='GET')return
  e.respondWith((async()=>{const c=await caches.open(C),old=await c.match(q);const net=async()=>{if(u.pathname==='/state')await flush();const r=await fetch(q);if(r.ok)await c.put(q,r.clone());return r}
    if(u.pathname==='/state'){try{return await quick(net(),3000)}catch(x){if(old)return old;throw x}}
    if(old){e.waitUntil(net().catch(()=>{}));return old}return net()})())})
