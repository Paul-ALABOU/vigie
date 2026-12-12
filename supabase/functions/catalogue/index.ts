// VIGIE 1.28 : fonction serveur « catalogue » (1.25 + catalogues payants + mise en page figée + validité 30 jours)
// Seule une boutique connectée peut mettre un catalogue en ligne. Le serveur réserve l'identifiant
// du catalogue au nom de la boutique (et de son numéro vérifié), puis signe l'envoi vers Cloudinary.
// Le lecteur (livre/) affiche le numéro enregistré ici, jamais celui écrit dans le fichier.
//
// Secrets : CLOUDINARY_API_KEY, CLOUDINARY_API_SECRET (Cloudinary > Settings > API Keys).
// Côté Cloudinary : passer le preset « vigie_livre » en mode signé (ou le supprimer) pour fermer l'envoi libre.
// 1.26 : chaque catalogue a un numéro de série (VC-…) et un prix selon ses pages d'articles (tarifs réglés au back office).
// Les pages au-delà de celles débloquées (gratuites ou payées et confirmées par la direction) ne sont jamais signées.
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

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  if (req.method !== 'POST') return rep({ err: 'methode' }, 405);
  const h = req.headers.get('Authorization') || '';
  const { data } = await admin.auth.getUser(h.startsWith('Bearer ') ? h.slice(7) : '');
  const u = data?.user;
  if (!u) return rep({ err: 'session' }, 401);
  let b: Record<string, any>;
  try { b = await req.json(); } catch { return rep({ err: 'json' }, 400); }
  try {
    if (b.action === 'devis') {
      // b.pages : pages d'articles (couverture, sommaire, coups de cœur et dernière page sont offerts)
      const n = Math.floor(Number(b.pages));
      // 1.28 : plus de plafond à 20 pages ; plafond technique 120 pages d'articles (un catalogue garde 120 articles au plus)
      if (!idOk(b.id) || !(n >= 1 && n <= 120)) return rep({ err: 'donnees' }, 400);
      // 1.27 : mise en page (1, 2 ou 4 photos par page), figée par le serveur pour chaque catalogue ; appli 1.26 : sans mise en page
      const dsp = b.disposition === undefined ? null : Number(b.disposition);
      if (dsp !== null && ![1, 2, 4].includes(dsp)) return rep({ err: 'donnees' }, 400);
      const { data: e, error } = dsp === null
        ? await admin.rpc('vg_catalogue_devis', { p_compte: u.id, p_id: b.id, p_pages: n, p_titre: String(b.titre || '').slice(0, 60) })
        : await admin.rpc('vg_catalogue_devis', { p_compte: u.id, p_id: b.id, p_pages: n, p_titre: String(b.titre || '').slice(0, 60), p_disposition: dsp });
      if (error) throw error;
      return rep(e, (e as any)?.err ? 409 : 200);
    }
    if (b.action === 'tarifs') {
      // 1.27 : tarifs à jour (prix par tranche de pages), demandés par l'appli à l'ouverture du catalogue
      const { data: e, error } = await admin.rpc('vg_catalogue_tarifs');
      if (error) throw error;
      return rep(e);
    }
    if (b.action === 'declarer') {
      if (!idOk(b.id)) return rep({ err: 'donnees' }, 400);
      const { data: e, error } = await admin.rpc('vg_catalogue_declarer', { p_compte: u.id, p_id: b.id, p_ref: String(b.ref || '').slice(0, 60) });
      if (error) throw error;
      return rep(e, (e as any)?.err ? 409 : 200);
    }
    if (b.action === 'etat') {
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
      const key = Deno.env.get('CLOUDINARY_API_KEY'), sec = Deno.env.get('CLOUDINARY_API_SECRET');
      if (!key || !sec) return rep({ err: 'config' }, 503);
      const ts = String(Math.floor(Date.now() / 1000));
      const noms = [...Array(n)].map((_, i) => 'p' + String(i + 1).padStart(2, '0')).concat('catalogue.json');
      const sig: Record<string, string> = {};
      for (const nm of noms) sig[nm] = await signer({ overwrite: 'false', public_id: `vigie/${b.id}/${nm}`, timestamp: ts }, sec);
      return rep({ cle: key, ts, sig });
    }
    if (b.action === 'purger') {
      // 1.28 : catalogues dont la validité (30 jours) et le verrouillage (3 jours) sont passés : marqués supprimés,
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
        if (key && sec) {
          const auth = 'Basic ' + btoa(`${key}:${sec}`);
          for (const t of ['image', 'raw']) {
            try {
              await fetch(`https://api.cloudinary.com/v1_1/${CLOUD}/resources/${t}/upload?prefix=${encodeURIComponent(`vigie/${id}/`)}`,
                { method: 'DELETE', headers: { Authorization: auth } });
            } catch (e) { console.warn('cloudinary', id, t, e); }
          }
        }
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
