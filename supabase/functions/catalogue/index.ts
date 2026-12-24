// VIGIE 1.28 : fonction serveur « catalogue » (1.25 + catalogues payants + mise en page figée + validité 30 jours)
// Seule une boutique connectée peut mettre un catalogue en ligne. Le serveur réserve l'identifiant
// du catalogue au nom de la boutique (et de son numéro vérifié), puis signe l'envoi vers Cloudinary.
// Le lecteur (livre/) affiche le numéro enregistré ici, jamais celui écrit dans le fichier.
//
// Secrets : CLOUDINARY_API_KEY, CLOUDINARY_API_SECRET (Cloudinary > Settings > API Keys).
// Côté Cloudinary : passer le preset « vigie_livre » en mode signé (ou le supprimer) pour fermer l'envoi libre.
// 1.26 : chaque catalogue a un numéro de série (VC-…) et un prix selon ses pages d'articles (tarifs réglés au back office).
// Les pages au-delà de celles débloquées (gratuites ou payées et confirmées par la direction) ne sont jamais signées.
// 1.30 : photos des produits hors catalogue (b001…b200) signées seulement si le catalogue a l'onglet Boutique ;
//        compte test (prive.comptes_test) : débloquer une formule sans Wave, avec le mot de passe choisi par le titulaire ;
//        demandes au service client (prive.demandes, numéro SC-…) : enregistrées ici avant l'ouverture de WhatsApp,
//        elles arrivent dans la rubrique « Tâches » du back office.
// 1.34 : un seul catalogue gratuit par vendeuse (décidé dans vg_catalogue_devis ; historique par numéro depuis la 1.66) ; « tarifs » dit s'il est encore libre.
// 1.50 : b.v (« version » tirée par l'appli) : un catalogue PAYÉ, encore valable, se remet en ligne modifié avec le même lien.
//        Les nouvelles pages vont dans vigie/<id>/<v>/ (jamais écrasées) ; seul catalogue.json est remplacé (overwrite + invalidate).
//        Refusé pour un catalogue non payé (1.66 : le gratuit ouvert est accepté).
// 1.66 (Paul, 24 déc.) : « Modifier » pour toutes les formules : le gratuit ouvert se remet aussi en ligne avec le même lien.
//        Un catalogue expiré se rouvre pendant 7 jours par « devis » puis paiement (articles inchangés) ; archivé 30 jours, seul le chef d'agence le rouvre ; l'envoi des pages n'est signé qu'une fois rouvert.
//        Pages d'un catalogue fermé : retirées d'internet chez Cloudinary (type « authenticated », même nom), rendues à la réouverture.
//        Trois formules (Découverte, Essentiel, Pro) comptées en articles ; « renouveler » dès 7 jours avant la fin ; « duree » : 1 ou 3 mois.
//        Les 30 jours partent quand catalogue.json est vu en ligne (action « en_ligne », ou constaté par le réveil de chaque minute, action « acces »).
// Déploiement : supabase functions deploy catalogue --no-verify-jwt   (la session est vérifiée ici)
import { createClient } from 'npm:@supabase/supabase-js@2';

const admin = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, {
  auth: { persistSession: false, autoRefreshToken: false },
});
const CLOUD = 'eu6xveed';
const CORS = {
  'Access-Control-Allow-Origin': 'https://paul-alabou.github.io',
  'Access-Control-Allow-Headers': 'authorization, apikey, content-type, x-client-info',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
  'Vary': 'Origin',
};
const rep = (o: unknown, s = 200) => new Response(JSON.stringify(o), { status: s, headers: { ...CORS, 'Content-Type': 'application/json' } });
const idOk = (s: unknown): s is string => typeof s === 'string' && /^[a-z0-9]{12}$/.test(s);
const digits = (s: string) => s.replace(/\D/g, '');

async function sha1hex(t: string) {
  const b = await crypto.subtle.digest('SHA-1', new TextEncoder().encode(t));
  return [...new Uint8Array(b)].map((x) => x.toString(16).padStart(2, '0')).join('');
}
// Signature Cloudinary : paramètres triés « a=1&b=2 » suivis du secret, en SHA-1.
export async function signer(params: Record<string, string>, secret: string) {
  const s = Object.keys(params).sort().map((k) => `${k}=${params[k]}`).join('&');
  return sha1hex(s + secret);
}

const API = `https://api.cloudinary.com/v1_1/${CLOUD}`;
function cles() {
  const key = Deno.env.get('CLOUDINARY_API_KEY'), sec = Deno.env.get('CLOUDINARY_API_SECRET');
  return key && sec ? { key, sec, auth: 'Basic ' + btoa(`${key}:${sec}`) } : null;
}
// 1.32 : effacement des pages Cloudinary d'un catalogue ; vrai seulement si tout a répondu (1.66 : pages retirées comprises, au-delà de 1 000 fichiers)
async function effacerPages(id: string) {
  const k = cles();
  if (!k) return false;
  let ok = true;
  for (const t of ['image', 'raw']) for (const ty of ['upload', 'authenticated']) {
    try {
      let suite = '';
      for (let n = 0; n < 10; n++) {
        const r = await fetch(`${API}/resources/${t}/${ty}?prefix=${encodeURIComponent(`vigie/${id}/`)}&invalidate=true${suite ? '&next_cursor=' + encodeURIComponent(suite) : ''}`,
          { method: 'DELETE', headers: { Authorization: k.auth } });
        if (!r.ok) { ok = false; break; }
        const j = await r.json().catch(() => ({}));
        if (!j?.partial || !j?.next_cursor) break;
        suite = String(j.next_cursor);
      }
    } catch (e) { ok = false; console.warn('cloudinary', id, t, ty, e); }
  }
  return ok;
}
// 1.66 : fichiers d'un catalogue, dans un état (« upload » = public, « authenticated » = refusé à tout le monde)
async function lister(k: { auth: string }, t: string, ty: string, id: string) {
  const L: string[] = [];
  let suite = '';
  for (let n = 0; n < 10; n++) {
    const r = await fetch(`${API}/resources/${t}/${ty}?prefix=${encodeURIComponent(`vigie/${id}/`)}&max_results=500${suite ? '&next_cursor=' + encodeURIComponent(suite) : ''}`,
      { headers: { Authorization: k.auth } });
    if (!r.ok) throw new Error('liste ' + r.status);
    const j = await r.json();
    for (const x of j.resources || []) if (String(x.public_id).startsWith(`vigie/${id}/`)) L.push(String(x.public_id));
    if (!j.next_cursor) break;
    suite = String(j.next_cursor);
  }
  return L;
}
// retire (ferme = true) ou rend les pages : chaque fichier garde son nom et change d'état ; les copies de Cloudinary sont vidées (invalidate).
// catalogue.json passe en premier à la fermeture, en dernier à la réouverture. Recommencer est sans danger.
async function changerAcces(id: string, ferme: boolean) {
  const k = cles();
  if (!k) return false;
  const de = ferme ? 'upload' : 'authenticated', a = ferme ? 'authenticated' : 'upload';
  const passer = async (t: string) => {
    const L = await lister(k, t, de, id);
    let ok = true;
    const un = async () => {
      for (let p = L.shift(); p; p = L.shift()) {
        // à la réouverture, un fichier déjà renvoyé par la vendeuse n'est jamais remplacé par l'ancien
        const q: Record<string, string> = { from_public_id: p, invalidate: 'true', overwrite: ferme ? 'true' : 'false', timestamp: String(Math.floor(Date.now() / 1000)), to_public_id: p, to_type: a, type: de };
        const f = new FormData();
        for (const [c, v] of Object.entries(q)) f.append(c, v);
        f.append('api_key', k.key);
        f.append('signature', await signer(q, k.sec));
        const r = await fetch(`${API}/${t}/rename`, { method: 'POST', body: f });
        if (r.ok) continue;
        const m = await r.text();
        if (r.status === 404 || (!ferme && /already exists/i.test(m))) continue;
        ok = false;
        console.warn('acces', id, r.status, m.slice(0, 200));
      }
    };
    await Promise.all(Array.from({ length: 10 }, un));
    return ok;
  };
  const r1 = await passer(ferme ? 'raw' : 'image');
  const r2 = await passer(ferme ? 'image' : 'raw');
  if (r1 && r2) await admin.rpc('vg_acces_fait', { p_id: id, p_ferme: ferme });
  return r1 && r2;
}
// 1.66 : catalogue.json est-il en ligne, et depuis quand ? (null : pas encore)
async function enLigneDepuis(id: string) {
  const k = cles();
  if (!k) return null;
  const r = await fetch(`${API}/resources/raw/upload/${encodeURIComponent(`vigie/${id}/catalogue.json`)}`, { headers: { Authorization: k.auth } });
  if (r.status === 404) return null;
  if (!r.ok) throw new Error('fichier ' + r.status);
  const j = await r.json();
  const d = Date.parse(j?.created_at || '');
  return new Date(Number.isFinite(d) ? d : Date.now()).toISOString();
}
async function accesAuto() {
  try {
    const { data } = await admin.rpc('vg_acces_lot', { p_n: 5 });
    for (const x of (data as { id: string; quoi: string }[] | null) || []) {
      if (!idOk(x.id)) continue;
      try {
        if (x.quoi === 'constater') {
          const d = await enLigneDepuis(x.id);
          await (d ? admin.rpc('vg_catalogue_en_ligne', { p_id: x.id, p_quand: d }) : admin.rpc('vg_catalogue_pas_en_ligne', { p_id: x.id }));
        } else await changerAcces(x.id, x.quoi === 'fermer');
      } catch (e) { console.warn('acces', x.id, x.quoi, e); }
    }
  } catch (e) { console.warn('acces', e); }
}
// 1.32 : purge automatique, quelle que soit la boutique : quelques catalogues expirés à chaque passage,
// même si leur boutique n'ouvre plus jamais l'appli. Un échec remet le catalogue dans la file.
async function purgeAuto() {
  try {
    const { data: ids } = await admin.rpc('vg_purge_lot', { p_n: 3 });
    for (const id of (ids as string[] | null) || []) {
      if (!idOk(id)) continue;
      if (!(await effacerPages(id))) await admin.rpc('vg_purge_rate', { p_id: id });
    }
  } catch (e) { console.warn('purge', e); }
}
function enFond(p: Promise<unknown>) {
  const er = (globalThis as any).EdgeRuntime;
  if (er?.waitUntil) er.waitUntil(p); else p.catch(() => {});
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  if (req.method !== 'POST') return rep({ err: 'methode' }, 405);
  // 1.66 : réveil de chaque minute (pg_cron, secret partagé, jamais dans l'appli)
  const auto = req.headers.get('x-vigie-auto');
  if (auto !== null) {
    const { data: okSec } = await admin.rpc('push_auto_verifier', { p_secret: auto });
    if (okSec !== true) return rep({ err: 'secret' }, 403);
    enFond((async () => { await accesAuto(); await purgeAuto(); })());
    return rep({ ok: true });
  }
  const h = req.headers.get('Authorization') || '';
  const { data } = await admin.auth.getUser(h.startsWith('Bearer ') ? h.slice(7) : '');
  const u = data?.user;
  if (!u) return rep({ err: 'session' }, 401);
  let b: Record<string, any>;
  try { b = await req.json(); } catch { return rep({ err: 'json' }, 400); }
  // 1.30 : boutique « Inactif » : plus de catalogue ni d'envoi ; elle peut encore écrire au service client
  if (b.action !== 'aide' && b.action !== 'aides') {
    const { data: st } = await admin.rpc('vg_statut', { p_compte: u.id });
    if (st === 'inactif') return rep({ err: 'inactif' }, 403);
  }
  try {
    if (b.action === 'devis') {
      enFond(purgeAuto().then(accesAuto));
      // b.pages : pages d'articles (couverture, sommaire, coups de cœur et dernière page sont offerts)
      const n = Math.floor(Number(b.pages));
      // 1.28 : plus de plafond à 20 pages ; plafond technique 120 pages d'articles (un catalogue garde 120 articles au plus)
      if (!idOk(b.id) || !(n >= 1 && n <= 120)) return rep({ err: 'donnees' }, 400);
      // 1.27 : mise en page (1, 2 ou 4 photos par page), figée par le serveur pour chaque catalogue ; appli 1.26 : sans mise en page
      const dsp = b.disposition === undefined ? null : Number(b.disposition);
      if (dsp !== null && ![1, 2, 4].includes(dsp)) return rep({ err: 'donnees' }, 400);
      // 1.66 : nombre exact d'articles (« pages » compte des tranches de 4 articles, quelle que soit la mise en page) ; absent dans une appli plus ancienne
      const art = b.articles === undefined ? null : Math.floor(Number(b.articles));
      if (art !== null && !(art >= 1 && art <= 480)) return rep({ err: 'donnees' }, 400);
      const { data: e, error } = dsp === null
        ? await admin.rpc('vg_catalogue_devis', { p_compte: u.id, p_id: b.id, p_pages: n, p_titre: String(b.titre || '').slice(0, 60) })
        : await admin.rpc('vg_catalogue_devis', { p_compte: u.id, p_id: b.id, p_pages: n, p_titre: String(b.titre || '').slice(0, 60), p_disposition: dsp, ...(art === null ? {} : { p_articles: art }) });
      if (error) throw error;
      return rep(e, (e as any)?.err ? 409 : 200);
    }
    if (b.action === 'tarifs') {
      // 1.27 : tarifs à jour (prix par tranche de pages), demandés par l'appli à l'ouverture du catalogue
      const { data: e, error } = await admin.rpc('vg_catalogue_tarifs');
      if (error) throw error;
      // 1.34 : un seul catalogue gratuit par boutique ; l'appli sait s'il est encore disponible (et lequel l'a pris)
      const { data: g, error: eg } = await admin.rpc('vg_gratuit_info', { p_compte: u.id });
      if (eg) throw eg;
      return rep(e && typeof e === 'object' && !Array.isArray(e) ? { ...(e as Record<string, unknown>), gratuit: g } : e);
    }
    if (b.action === 'renouveler') {
      // 1.66 : payer avant la fin (dès 7 jours avant) : le catalogue reste ouvert, les jours restants sont gardés
      if (!idOk(b.id)) return rep({ err: 'donnees' }, 400);
      const { data: e, error } = await admin.rpc('vg_catalogue_renouveler', { p_compte: u.id, p_id: b.id });
      if (error) throw error;
      return rep(e, (e as any)?.err ? 409 : 200);
    }
    if (b.action === 'duree') {
      // 1.66 : 1 mois ou 3 mois, avant l'annonce du paiement ; le prix vient du serveur
      const m = Math.floor(Number(b.mois));
      if (!idOk(b.id) || ![1, 3].includes(m)) return rep({ err: 'donnees' }, 400);
      const { data: e, error } = await admin.rpc('vg_catalogue_mois', { p_compte: u.id, p_id: b.id, p_mois: m });
      if (error) throw error;
      return rep(e, (e as any)?.err ? 409 : 200);
    }
    if (b.action === 'declarer') {
      if (!idOk(b.id)) return rep({ err: 'donnees' }, 400);
      const { data: e, error } = await admin.rpc('vg_catalogue_declarer', { p_compte: u.id, p_id: b.id, p_ref: String(b.ref || '').slice(0, 60) });
      if (error) throw error;
      return rep(e, (e as any)?.err ? 409 : 200);
    }
    if (b.action === 'etat') {
      enFond(purgeAuto().then(accesAuto));
      const ids: unknown[] = Array.isArray(b.ids) ? b.ids.slice(0, 30) : [b.id];
      if (!ids.length || !ids.every(idOk)) return rep({ err: 'donnees' }, 400);
      const out: Record<string, unknown> = {};
      for (const id of ids as string[]) {
        const { data: e, error } = await admin.rpc('vg_catalogue_etat', { p_compte: u.id, p_id: id });
        if (error) throw error;
        out[id] = e;
      }
      return rep({ etats: out });
    }
    if (b.action === 'signer') {
      // b.id : identifiant tiré par l'appli ; b.pages : nombre total d'images (124 au plus : 120 pages d'articles + 3 ou 4 offertes)
      const n = Math.floor(Number(b.pages));
      if (!idOk(b.id) || !(n >= 1 && n <= 124)) return rep({ err: 'donnees' }, 400);
      let { data: ok, error } = await admin.rpc('vg_catalogue_signable', { p_compte: u.id, p_id: b.id, p_total: n });
      if (error) throw error;
      if (!ok) {
        // Appli 1.25 (sans devis) : on fait le devis ici ; seuls les catalogues gratuits passent.
        const { data: e, error: e2 } = await admin.rpc('vg_catalogue_devis', { p_compte: u.id, p_id: b.id, p_pages: Math.max(1, n - 3), p_titre: '' });
        if (e2) throw e2;
        if ((e as any)?.err) return rep(e, 409);
        ({ data: ok, error } = await admin.rpc('vg_catalogue_signable', { p_compte: u.id, p_id: b.id, p_total: n }));
        if (error) throw error;
        if (!ok) return rep({ err: 'paiement', etat: e }, 402);
      }
      // 1.66 : remise en ligne d'un catalogue modifié (même lien) : gratuit ou payé, jamais un achat en attente
      const ver = typeof b.v === 'string' ? b.v : '';
      if (ver) {
        if (!/^[a-z0-9]{6,10}$/.test(ver)) return rep({ err: 'donnees' }, 400);
        // lu par une fonction : le rôle du serveur n'a pas le droit de lire la table directement (« en pause » est déjà refusé par vg_catalogue_signable)
        const { data: cr, error: e4 } = await admin.rpc('vg_catalogue_etat', { p_compte: u.id, p_id: b.id });
        if (e4) throw e4;
        if (!cr || (cr as any).err || !(['paye', 'gratuit'].includes((cr as any).statut) || (cr as any).achat === 'renouvellement')) return rep({ err: 'modif' }, 403);
      }
      const pre = ver ? ver + '/' : '';
      const key = Deno.env.get('CLOUDINARY_API_KEY'), sec = Deno.env.get('CLOUDINARY_API_SECRET');
      if (!key || !sec) return rep({ err: 'config' }, 503);
      const ts = String(Math.floor(Date.now() / 1000));
      const noms = [...Array(n)].map((_, i) => 'p' + String(i + 1).padStart(2, '0')).concat('catalogue.json');
      // 1.30 : b.produits = photos des produits hors catalogue. 1.66 : plus autorisées dans aucune formule (vg_catalogue_boutique répond non) ;
      //        une appli plus ancienne qui les demande n'obtient pas de signature et met son catalogue en ligne normalement
      const k = Math.floor(Number(b.produits) || 0);
      if (k > 0) {
        if (k > 200) return rep({ err: 'donnees' }, 400);
        const { data: bq, error: e3 } = await admin.rpc('vg_catalogue_boutique', { p_compte: u.id, p_id: b.id });
        if (e3) throw e3;
        if (bq) for (let i = 1; i <= k; i++) noms.push('b' + String(i).padStart(3, '0'));
      }
      const sig: Record<string, string> = {};
      const ow: Record<string, number> = {};
      for (const nm of noms) {
        if (ver && nm === 'catalogue.json') {
          sig[nm] = await signer({ invalidate: 'true', overwrite: 'true', public_id: `vigie/${b.id}/catalogue.json`, timestamp: ts }, sec);
          ow[nm] = 1;
        } else sig[nm] = await signer({ overwrite: 'false', public_id: `vigie/${b.id}/${nm === 'catalogue.json' ? '' : pre}${nm}`, timestamp: ts }, sec);
      }
      // 1.66 : catalogue rouvert à l'instant : ses pages sont rendues sans attendre le réveil
      const { data: retire } = await admin.rpc('vg_acces_ferme', { p_id: b.id });
      if (retire) enFond(changerAcces(b.id, false));
      // 1.66 : la mise en ligne sera constatée même si l'appli se ferme juste après l'envoi
      await admin.rpc('vg_catalogue_signe', { p_id: b.id });
      return rep(ver ? { cle: key, ts, sig, ow, v: ver } : { cle: key, ts, sig });
    }
    if (b.action === 'en_ligne') {
      // 1.66 : l'appli vient d'envoyer catalogue.json ; on le vérifie chez Cloudinary, puis les 30 jours partent (une seule fois)
      if (!idOk(b.id)) return rep({ err: 'donnees' }, 400);
      const { data: mien } = await admin.rpc('vg_catalogue_etat', { p_compte: u.id, p_id: b.id });
      if (!mien || (mien as any).err) return rep({ err: 'identifiant' }, 404);
      const d = await enLigneDepuis(b.id);
      if (!d) return rep({ err: 'pas_en_ligne' }, 409);
      const { data: e, error } = await admin.rpc('vg_catalogue_en_ligne', { p_id: b.id, p_quand: d });
      if (error) throw error;
      return rep(e, (e as any)?.err ? 409 : 200);
    }
    if (b.action === 'test_info') {
      const { data: e, error } = await admin.rpc('vg_test_info', { p_compte: u.id });
      if (error) throw error;
      return rep(e);
    }
    if (b.action === 'test_mdp') {
      // mot de passe du compte test : choisi par le titulaire dans l'appli, haché sur le serveur (jamais gardé en clair)
      const m = typeof b.mdp === 'string' ? b.mdp : '', a = typeof b.ancien === 'string' ? b.ancien : null;
      if (m.length < 8 || m.length > 72 || (a !== null && a.length > 72)) return rep({ err: 'court' }, 400);
      const { data: e, error } = await admin.rpc('vg_test_mdp', { p_compte: u.id, p_ancien: a, p_mdp: m });
      if (error) throw error;
      return rep(e, (e as any)?.err ? 409 : 200);
    }
    if (b.action === 'test_formule') {
      const f = Math.floor(Number(b.formule)), m = typeof b.mdp === 'string' ? b.mdp.slice(0, 72) : '';
      if (!idOk(b.id) || !(f >= 1 && f <= 10) || !m) return rep({ err: 'donnees' }, 400);
      const { data: e, error } = await admin.rpc('vg_test_formule', { p_compte: u.id, p_id: b.id, p_mdp: m, p_formule: f });
      if (error) throw error;
      return rep(e, (e as any)?.err ? 409 : 200);
    }
    if (b.action === 'aide') {
      // demande au service client : l'objet est choisi dans une liste fermée, le message est limité à 600 caractères
      const r = typeof b.rubrique === 'string' ? b.rubrique : '', m = typeof b.message === 'string' ? b.message.slice(0, 600) : '';
      if (!/^(acces|numero|catalogue|paiement|technique|autre)$/.test(r) || m.trim().length < 3) return rep({ err: 'donnees' }, 400);
      const { data: e, error } = await admin.rpc('vg_demande_creer', { p_compte: u.id, p_rubrique: r, p_message: m });
      if (error) throw error;
      return rep(e, (e as any)?.err ? 409 : 200);
    }
    if (b.action === 'aides') {
      const { data: e, error } = await admin.rpc('vg_demandes', { p_compte: u.id });
      if (error) throw error;
      return rep(e);
    }
    if (b.action === 'purger') {
      // 1.28 : catalogues dont la validité (30 jours), les 7 jours pour réactiver et les 30 jours d'archive sont passés : marqués supprimés,
      // puis leurs pages en ligne effacées chez Cloudinary (si les clés sont posées). Seulement ceux de la boutique connectée.
      const ids: unknown[] = Array.isArray(b.ids) ? b.ids.slice(0, 30) : [];
      if (!ids.length || !ids.every(idOk)) return rep({ err: 'donnees' }, 400);
      const key = Deno.env.get('CLOUDINARY_API_KEY'), sec = Deno.env.get('CLOUDINARY_API_SECRET');
      const faits: string[] = [];
      for (const id of ids as string[]) {
        const { data: ok, error } = await admin.rpc('vg_catalogue_supprimer', { p_compte: u.id, p_id: id });
        if (error) throw error;
        if (!ok) continue;
        faits.push(id);
        if (await effacerPages(id)) await admin.rpc('vg_pages_effacees', { p_id: id });
      }
      return rep({ supprimes: faits, pages_effacees: !!(key && sec) });
    }
    if (b.action === 'ancien') {
      // Catalogue publié avant la 1.25 : on l'enregistre seulement si le numéro qu'il porte est celui de la boutique.
      if (!idOk(b.id)) return rep({ err: 'donnees' }, 400);
      const { data: tel } = await admin.rpc('vg_tel', { p_compte: u.id });
      if (!tel) return rep({ err: 'compte' }, 403);
      const r = await fetch(`https://res.cloudinary.com/${CLOUD}/raw/upload/vigie/${b.id}/catalogue.json`);
      if (!r.ok) return rep({ err: 'introuvable' }, 404);
      const j = await r.json().catch(() => ({}));
      const wa = digits(String(j?.wa || '').match(/^https:\/\/wa\.me\/(\d{8,15})/)?.[1] || '');
      if (!wa || wa.slice(-10) !== String(tel).slice(-10)) return rep({ err: 'autre_numero' }, 403);
      const { data: ok, error } = await admin.rpc('vg_catalogue_reserver', { p_compte: u.id, p_id: b.id });
      if (error) throw error;
      return ok ? rep({ ok: true }) : rep({ err: 'identifiant' }, 409);
    }
    return rep({ err: 'action' }, 400);
  } catch (e) {
    console.error(e);
    return rep({ err: 'serveur' }, 500);
  }
});
