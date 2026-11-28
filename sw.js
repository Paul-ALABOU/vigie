/* VIGIE – moteur hors ligne */
const VERSION='vigie-v1.3.2';
const SHELL=['./','./index.html','./manifest.webmanifest','./xlsx.full.min.js','./icons/icon-192.png','./icons/icon-512.png','./icons/apple-touch-icon.png'];
self.addEventListener('install',e=>{e.waitUntil(caches.open(VERSION).then(c=>c.addAll(SHELL)))});
self.addEventListener('activate',e=>{e.waitUntil(caches.keys().then(ks=>Promise.all(ks.filter(k=>k!==VERSION).map(k=>caches.delete(k)))).then(()=>self.clients.claim()))});
self.addEventListener('message',e=>{if(e.data==='skipWaiting')self.skipWaiting()});
self.addEventListener('fetch',e=>{
  const r=e.request;if(r.method!=='GET')return;
  const url=new URL(r.url);
  // uniquement les fichiers de VIGIE : rien d'extérieur n'est mis en cache
  if(url.origin!==location.origin)return;
  // pages : réseau d'abord (pour recevoir les mises à jour), cache si hors ligne
  if(r.mode==='navigate'){
    e.respondWith(fetch(r).then(res=>{if(res.ok){const c=res.clone();caches.open(VERSION).then(x=>x.put('./index.html',c))}return res}).catch(()=>caches.match('./index.html')));
    return;
  }
  // autres fichiers (icônes, bibliothèque Excel) : cache d'abord, puis réseau
  e.respondWith(caches.match(r).then(hit=>hit||fetch(r).then(res=>{if(res&&res.ok){const c=res.clone();caches.open(VERSION).then(x=>x.put(r,c))}return res})));
});
