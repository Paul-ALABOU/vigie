/* VIGIE – moteur hors ligne */
const VERSION='vigie-v1.57.1';
const SHELL=['./','./index.html','./manifest.webmanifest','./icons/icon-192.png','./icons/icon-512.png','./icons/apple-touch-icon.png','./fonts/manrope-latin.woff2','./fonts/manrope-latin-ext.woff2'];
const APP=new URL('./',location).pathname;
// 1.13.0 : la nouvelle version prend la main tout de suite (mise à jour automatique)
self.addEventListener('install',e=>{e.waitUntil(caches.open(VERSION).then(c=>c.addAll(SHELL)).then(()=>self.skipWaiting()))});
self.addEventListener('activate',e=>{e.waitUntil(caches.keys().then(ks=>Promise.all(ks.filter(k=>k!==VERSION).map(k=>caches.delete(k)))).then(()=>self.clients.claim()))});
self.addEventListener('message',e=>{if(e.data==='skipWaiting')self.skipWaiting()});
self.addEventListener('fetch',e=>{
  const r=e.request;if(r.method!=='GET')return;
  const url=new URL(r.url);
  // uniquement les fichiers de VIGIE : rien d'extérieur n'est mis en cache
  if(url.origin!==location.origin)return;
  // le fichier Android n'est jamais mis en cache
  if(url.pathname.endsWith('.apk')||url.pathname.endsWith('.mobileconfig'))return;
  // fichiers de données (numéro de version, liste des catalogues retirés...) : toujours lus sur internet
  if(url.pathname.endsWith('.json'))return;
  // 1.15 : serveur des comptes (connexion, données, photos) : jamais de copie locale
  if(r.headers.has('authorization')||/^\/(rest|auth|storage)\/v1\//.test(url.pathname))return;
  if(r.mode==='navigate'){
    const isApp=url.pathname===APP||url.pathname===APP+'index.html';
    // application : réseau d'abord (mises à jour), copie locale si hors ligne
    if(isApp){e.respondWith(fetch(url.href,{cache:'no-cache',credentials:'same-origin'}).then(res=>{if(res.ok){const c=res.clone();caches.open(VERSION).then(x=>x.put('./index.html',c))}return res}).catch(()=>caches.match('./index.html')));return}
    // autres pages (aide à l'installation) : réseau, sinon copie
    e.respondWith(fetch(r).then(res=>{if(res.ok){const c=res.clone();caches.open(VERSION).then(x=>x.put(r,c))}return res}).catch(()=>caches.match(r).then(h=>h||caches.match('./index.html'))));
    return;
  }
  // 1.25 : le manifeste (couleurs, icône) est toujours lu sur internet d'abord, pour qu'Android mette l'appli installée à jour
  if(url.pathname.endsWith('.webmanifest')){e.respondWith(fetch(r,{cache:'no-cache'}).then(res=>{if(res.ok){const c=res.clone();caches.open(VERSION).then(x=>x.put(r,c))}return res}).catch(()=>caches.match(r)));return}
  // autres fichiers (icônes, bibliothèque Excel) : cache d'abord, puis réseau
  e.respondWith(caches.match(r).then(hit=>hit||fetch(r).then(res=>{if(res&&res.ok){const c=res.clone();caches.open(VERSION).then(x=>x.put(r,c))}return res})));
});

// 1.57 : un appui sur la notification d'une annonce ouvre VIGIE sur cette annonce (le point de l'icône part avec)
self.addEventListener('notificationclick',e=>{const id=e.notification.data&&e.notification.data.ann;e.notification.close();
  e.waitUntil(self.clients.matchAll({type:'window',includeUncontrolled:true}).then(L=>{const c=L.find(x=>new URL(x.url).pathname.startsWith(APP));
    if(c){c.postMessage({ann:id});return c.focus()}return self.clients.openWindow(APP+(id!=null?'?ann='+encodeURIComponent(id):''))}))});
