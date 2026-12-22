// VIGIE : fonction serveur « notif » (Paul, 22 déc.) : envoie une annonce en notification sur les téléphones abonnés.
// Gratuit : passe par les services de notifications des navigateurs (Google, Apple, Mozilla). Aucun SMS.
// Seul le chef d'agence connecté avec son code (aal2) peut envoyer une annonce. Une annonce ne part jamais deux fois au même appareil.
// 1.59 : action « auto » = messages automatiques de la boutique (commande, fin de catalogue, gratuit, bilan, fêtes).
// Clés de notification de VIGIE (VAPID) : dans la base (prive.push_cles, lue par push_cles, clé de service seulement),
// ou à défaut dans les secrets VAPID_PUBLIC et VAPID_PRIVATE.
import { createClient } from 'npm:@supabase/supabase-js@2';
import { type Abo, b64u, envoyer, vapidKey } from './webpush.ts';

const URL_ = Deno.env.get('SUPABASE_URL')!;
const SERVICE = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;
const ANON = Deno.env.get('SUPABASE_ANON_KEY')!;
let VPUB = Deno.env.get('VAPID_PUBLIC') || '';
let VPRIV = Deno.env.get('VAPID_PRIVATE') || '';
const SUJET = 'https://paul-alabou.github.io/vigie/';
const admin = createClient(URL_, SERVICE, { auth: { persistSession: false, autoRefreshToken: false } });

const CORS = {
  'Access-Control-Allow-Origin': 'https://paul-alabou.github.io',
  'Access-Control-Allow-Headers': 'authorization, apikey, content-type, x-client-info',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
  'Vary': 'Origin',
};
const rep = (o: unknown, s = 200) => new Response(JSON.stringify(o), { status: s, headers: { ...CORS, 'Content-Type': 'application/json' } });

// clés de notification : lues dans la base ; à la toute première fois, créées ici (la clé privée ne quitte jamais le serveur)
async function chargerCles() {
  let { data: k } = await admin.rpc('push_cles');
  if (!k?.pub) {
    const p = await crypto.subtle.generateKey({ name: 'ECDSA', namedCurve: 'P-256' }, true, ['sign', 'verify']) as CryptoKeyPair;
    const pub = b64u(new Uint8Array(await crypto.subtle.exportKey('raw', p.publicKey)));
    const priv = (await crypto.subtle.exportKey('jwk', p.privateKey)).d!;
    const r = await admin.rpc('push_cles_creer', { p_pub: pub, p_priv: priv });
    k = r.data;
  }
  if (k?.pub && k?.priv) { VPUB = k.pub; VPRIV = k.priv; }
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response(null, { headers: CORS });
  if (req.method !== 'POST') return rep({ err: 'methode' }, 405);
  try {
    const b = await req.json().catch(() => ({}));
    if (!VPUB || !VPRIV) await chargerCles();
    if (!VPUB || !VPRIV) return rep({ err: 'cles' }, 500);
    // clé publique (la même pour tous) : l'appli s'en sert pour s'abonner
    if (b.action === 'cle') return rep({ cle: VPUB });
    // 1.59 : messages automatiques de la boutique, réveillés par pg_cron (secret partagé, jamais dans l'appli)
    if (b.action === 'auto') {
      const sec = req.headers.get('x-vigie-auto') || '';
      const { data: okSec } = await admin.rpc('push_auto_verifier', { p_secret: sec });
      if (okSec !== true) return rep({ err: 'secret' }, 403);
      const { data: M, error: me } = await admin.rpc('push_auto_preparer');
      if (me) return rep({ err: 'preparer', detail: (me.message || '').slice(0, 120) }, 500);
      const key = await vapidKey(VPUB, VPRIV);
      let nOk = 0, nKo = 0;
      for (const m of (M || []) as { id: number; genre: string; t: string; b: string; v: string; liste: Abo[] }[]) {
        const charge = { t: String(m.t).slice(0, 80), b: String(m.b).slice(0, 600), v: m.v, au: m.id, g: m.genre };
        const ok: string[] = [], echec: string[] = [], morts: string[] = [];
        await Promise.all((m.liste || []).map(async (a) => {
          try {
            const s = await envoyer(a, charge, VPUB, key, SUJET, 'auto' + m.id);
            if (s >= 200 && s < 300) ok.push(a.endpoint); else if (s === 404 || s === 410) morts.push(a.endpoint); else echec.push(a.endpoint);
          } catch (_) { echec.push(a.endpoint); }
        }));
        nOk += ok.length; nKo += echec.length + morts.length;
        await admin.rpc('push_auto_resultat', { p_id: m.id, p_ok: ok, p_echec: echec, p_morts: morts });
      }
      return rep({ messages: (M || []).length, ok: nOk, echecs: nKo });
    }
    const tok = (req.headers.get('authorization') || '').replace(/^Bearer\s+/i, '');
    if (!tok) return rep({ err: 'connexion' }, 401);
    // qui appelle : le chef d'agence, connecté avec son code (le niveau est lu avec SON jeton)
    const moi = createClient(URL_, ANON, { global: { headers: { Authorization: 'Bearer ' + tok } }, auth: { persistSession: false, autoRefreshToken: false } });
    const { data: u, error: ue } = await admin.auth.getUser(tok);
    if (ue || !u?.user) return rep({ err: 'connexion' }, 401);
    const { data: niv, error: ne } = await moi.rpc('admin_niveau');
    if (ne || niv !== 3) return rep({ err: 'niveau' }, 403);

    if (b.action !== 'envoyer') return rep({ err: 'action' }, 400);
    const annonce = Number(b.annonce), jours = b.jours == null ? null : Number(b.jours);
    if (!Number.isInteger(annonce) || annonce < 1) return rep({ err: 'annonce' }, 400);
    const { data: p, error: pe } = await admin.rpc('push_preparer', { p_annonce: annonce, p_cible: String(b.cible || ''), p_jours: jours, p_par: u.user.id });
    if (pe) return rep({ err: (pe.message || '').replace(/^.*?:\s*/, '') || 'preparer' }, 400);

    const key = await vapidKey(VPUB, VPRIV);
    const charge = { t: String(p.titre).slice(0, 80), b: String(p.texte).slice(0, 600), ann: p.annonce, e: p.envoi, imp: !!p.important };
    const L: Abo[] = p.liste || [];
    const ok: string[] = [], echec: string[] = [], morts: string[] = [];
    // par paquets de 25 en même temps
    for (let i = 0; i < L.length; i += 25) {
      await Promise.all(L.slice(i, i + 25).map(async (a) => {
        try {
          const s = await envoyer(a, charge, VPUB, key, SUJET, 'ann' + p.annonce);
          if (s >= 200 && s < 300) ok.push(a.endpoint); else if (s === 404 || s === 410) morts.push(a.endpoint); else echec.push(a.endpoint);
        } catch (_) { echec.push(a.endpoint); }
      }));
    }
    const { data: r, error: re } = await admin.rpc('push_resultat', { p_envoi: p.envoi, p_ok: ok, p_echec: echec, p_morts: morts });
    if (re) return rep({ err: 'resultat', envoi: p.envoi, ok: ok.length }, 500);
    return rep({ envoi: p.envoi, cible: p.cible, vises: L.length, ok: ok.length, echecs: echec.length, morts: morts.length, fini: !!r });
  } catch (e) {
    return rep({ err: 'serveur', detail: String((e as Error)?.message || e).slice(0, 120) }, 500);
  }
});
