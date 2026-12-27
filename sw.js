/* VIGIE – moteur hors ligne */
const VERSION='vigie-v1.67.2';
const SHELL=['./','./index.html','./manifest.webmanifest','./icons/icon-192.png','./icons/icon-512.png','./icons/app-apple-180.png','./icons/badge-96.png','./fonts/manrope-latin.woff2','./fonts/manrope-latin-ext.woff2','./habillage/fond.webp','./habillage/mode.webp','./habillage/sacs.webp','./habillage/bijoux.webp','./habillage/chaussures.webp'];
const APP=new URL('./',location).pathname;
// 1.13.0 : la nouvelle version prend la main tout de suite (mise à jour automatique)
self.addEventListener('install',e=>{e.waitUntil(caches.open(VERSION).then(c=>c.addAll(SHELL)).then(()=>self.skipWaiting()))});
self.addEventListener('activate',e=>{e.waitUntil(caches.keys().then(ks=>Promise.all(ks.filter(k=>k!==VERSION&&k!=='vigie-push').map(k=>caches.delete(k)))).then(()=>self.clients.claim()))});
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
self.addEventListener('notificationclick',e=>{e.notification.close();if(e.notification.data&&e.notification.data.au!=null)return;const id=e.notification.data&&e.notification.data.ann;
  e.waitUntil(self.clients.matchAll({type:'window',includeUncontrolled:true}).then(L=>{const c=L.find(x=>new URL(x.url).pathname.startsWith(APP));
    if(c){c.postMessage({ann:id});return c.focus()}return self.clients.openWindow(APP+(id!=null?'?ann='+encodeURIComponent(id):''))}))});

/* Notifications « push » (Paul, 22 déc.) : une annonce envoyée du back office arrive même appli fermée.
   Le message est gardé ici (cache « vigie-push ») pour que l'appli puisse l'ouvrir, même sur un appareil sans boutique. */
const PUSH_SB={url:'https://efuflqmlyeyfuwxzpcpq.supabase.co',key:'sb_publishable_hQVUt9uNdQf7fn_d3HyToQ_bB8_qcmN'};
/* 1.64.1 : pastille de l'icône : +1 par message reçu appli fermée ; l'appli remet le vrai nombre quand elle est ouverte */
let BADGE=Promise.resolve();
function badgePlus(){return BADGE=BADGE.then(async()=>{const c=await caches.open('vigie-push'),r=await c.match(APP+'__nb'),n=(r?parseInt(await r.text(),10)||0:0)+1;
  await c.put(APP+'__nb',new Response(String(n)));if(self.navigator&&self.navigator.setAppBadge)await self.navigator.setAppBadge(n)}).catch(()=>{})}
const prevenir=()=>self.clients.matchAll({type:'window'}).then(L=>L.forEach(c=>c.postMessage({push:'recu'}))).catch(()=>{});
self.addEventListener('push',e=>{let d={};try{d=e.data?e.data.json():{}}catch(_){d={b:e.data?e.data.text():''}}
  if(d.au!=null){const t=String(d.t||'VIGIE').slice(0,80),b=String(d.b||'').slice(0,600),tag='vigie-auto-'+(d.g==='commande'?'cmd':String(d.au));
    // un message qui remplace celui déjà affiché ne compte pas deux fois
    e.waitUntil(self.registration.getNotifications({tag}).catch(()=>[]).then(A=>Promise.all([
      self.registration.showNotification(t,{body:b.length>180?b.slice(0,178)+'…':b,tag,renotify:d.g==='commande',icon:'icons/icon-192.png',badge:'icons/badge-96.png',data:{au:d.au,v:d.v}}),
      A.length?null:badgePlus()])).then(prevenir));return}
  const t=String(d.t||'VIGIE').slice(0,80),b=String(d.b||'').slice(0,600),id=d.ann!=null?String(d.ann):'x',cle=APP+'__push/'+encodeURIComponent(id);
  e.waitUntil(Promise.all([
    caches.open('vigie-push').then(async c=>{const deja=await c.match(cle);
      await c.put(cle,new Response(JSON.stringify({id:d.ann,titre:t,texte:b,imp:!!d.imp,e:d.e,le:new Date().toISOString()}),{headers:{'Content-Type':'application/json'}}));
      if(!deja)await badgePlus()}).catch(()=>{}),
    self.registration.showNotification(t,{body:b.length>180?b.slice(0,178)+'…':b,tag:'vigie-ann-'+id,icon:'icons/icon-192.png',badge:'icons/badge-96.png',data:{ann:d.ann,e:d.e}})
  ]).then(prevenir))});
/* appui sur la notification : comptée « ouverte » au back office */
self.addEventListener('notificationclick',e=>{const d=e.notification.data||{};if(d.e==null)return;
  e.waitUntil(self.registration.pushManager.getSubscription().then(s=>s&&fetch(PUSH_SB.url+'/rest/v1/rpc/vigie_push_ouvert',{method:'POST',headers:{apikey:PUSH_SB.key,'Content-Type':'application/json'},body:JSON.stringify({p_envoi:d.e,p_endpoint:s.endpoint})})).catch(()=>{}))});
/* le navigateur a changé l'adresse de notification : l'appli la renverra à sa prochaine ouverture */
self.addEventListener('pushsubscriptionchange',e=>{e.waitUntil(self.clients.matchAll({type:'window'}).then(L=>L.forEach(c=>c.postMessage({push:'change'}))))});

/* 1.59 : messages automatiques de la boutique (commande, fin de catalogue, gratuit, bilan, fêtes) : un appui ouvre le bon écran */
const AUTO_EC=['catalogue','bilan','commandes','credits','dash'];
self.addEventListener('notificationclick',e=>{const d=e.notification.data||{};if(d.au==null)return;
  const v=AUTO_EC.includes(d.v)?d.v:'dash';
  e.waitUntil(Promise.all([
    self.clients.matchAll({type:'window',includeUncontrolled:true}).then(L=>{const c=L.find(x=>new URL(x.url).pathname.startsWith(APP));
      if(c){c.postMessage({ecran:v});return c.focus()}return self.clients.openWindow(APP+'?ecran='+v)}),
    self.registration.pushManager.getSubscription().then(s=>s&&fetch(PUSH_SB.url+'/rest/v1/rpc/vigie_push_auto_ouvert',{method:'POST',headers:{apikey:PUSH_SB.key,'Content-Type':'application/json'},body:JSON.stringify({p_auto:d.au,p_endpoint:s.endpoint})})).catch(()=>{})
  ]))});
