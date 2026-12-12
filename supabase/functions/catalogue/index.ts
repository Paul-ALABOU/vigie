// VIGIE 1.25 : fonction serveur « catalogue »
// Seule une boutique connectée peut mettre un catalogue en ligne. Le serveur réserve l'identifiant
// du catalogue au nom de la boutique (et de son numéro vérifié), puis signe l'envoi vers Cloudinary.
// Le lecteur (livre/) affiche le numéro enregistré ici, jamais celui écrit dans le fichier.
//
// Secrets : CLOUDINARY_API_KEY, CLOUDINARY_API_SECRET (Cloudinary > Settings > API Keys).
// Côté Cloudinary : passer le preset « vigie_livre » en mode signé (ou le supprimer) pour fermer l'envoi libre.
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
    if (b.action === 'signer') {
      // b.id : identifiant tiré par l'appli ; b.pages : nombre de pages (60 au plus)
      const n = Math.floor(Number(b.pages));
      if (!idOk(b.id) || !(n >= 1 && n <= 60)) return rep({ err: 'donnees' }, 400);
      const { data: ok, error } = await admin.rpc('vg_catalogue_reserver', { p_compte: u.id, p_id: b.id });
      if (error) throw error;
      if (!ok) return rep({ err: 'identifiant' }, 409);
      const key = Deno.env.get('CLOUDINARY_API_KEY')!, sec = Deno.env.get('CLOUDINARY_API_SECRET')!;
      const ts = String(Math.floor(Date.now() / 1000));
      const noms = [...Array(n)].map((_, i) => 'p' + String(i + 1).padStart(2, '0')).concat('catalogue.json');
      const sig: Record<string, string> = {};
      for (const nm of noms) sig[nm] = await signer({ overwrite: 'false', public_id: `vigie/${b.id}/${nm}`, timestamp: ts }, sec);
      return rep({ cle: key, ts, sig });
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
