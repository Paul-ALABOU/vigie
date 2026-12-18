/* VIGIE back office installé comme une application.
   Seuls la page, le manifeste, les icônes et la police sont gardés pour s'ouvrir vite.
   Les données (comptes, catalogues, paiements) viennent toujours du serveur et ne sont jamais copiées ici. */
const P='vigie-admin-'+(self.registration.scope.includes('/apercu/')?'apercu':'site')+'-';
const V=P+'v1.49.0';
const SHELL=['./','./manifest.webmanifest','./icons/icon-192.png','./icons/icon-512.png'];
self.addEventListener('install',e=>{e.waitUntil(caches.open(V).then(c=>c.addAll(SHELL)).then(()=>self.skipWaiting()))});
self.addEventListener('activate',e=>{e.waitUntil(caches.keys().then(ks=>Promise.all(ks.filter(k=>k.startsWith(P)&&k!==V).map(k=>caches.delete(k)))).then(()=>self.clients.claim()))});
self.addEventListener('fetch',e=>{
  const r=e.request;if(r.method!=='GET')return;
  const url=new URL(r.url);
  if(url.origin!==location.origin)return;            // serveur des comptes : jamais de copie
  if(url.pathname.endsWith('.json'))return;          // manuel, numéro de version : toujours lus sur internet
  if(url.pathname.includes('/tutoriels/'))return;     // 1.46 vidéos tutoriels : jamais de copie (lues par morceaux)
  if(r.mode==='navigate'){                           // la page : internet d'abord (mises à jour), copie si hors connexion
    e.respondWith(fetch(r.url,{cache:'no-cache',credentials:'same-origin'}).then(res=>{if(res.ok&&!url.search&&!url.hash){const c=res.clone();caches.open(V).then(x=>x.put('./',c))}return res}).catch(()=>caches.match('./')));
    return;
  }
  if(url.pathname.endsWith('.webmanifest')){e.respondWith(fetch(r,{cache:'no-cache'}).then(res=>{if(res.ok){const c=res.clone();caches.open(V).then(x=>x.put(r,c))}return res}).catch(()=>caches.match(r)));return}
  e.respondWith(caches.match(r).then(hit=>hit||fetch(r).then(res=>{if(res&&res.ok&&res.type==='basic'){const c=res.clone();caches.open(V).then(x=>x.put(r,c))}return res})));
});
