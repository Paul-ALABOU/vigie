// VIGIE 1.25 : fonction serveur « compte »
// Création de boutique avec code SMS, connexion numéro + code vérifiée par le serveur
// (blocage après 5 erreurs), double vérification sur un nouvel appareil (empreinte ou SMS),
// gestion des empreintes (3 au plus par boutique).
//
// Secrets à régler dans Supabase (Edge Functions > Secrets), jamais dans l'appli :
//   ORANGE_CLIENT_ID, ORANGE_CLIENT_SECRET, ORANGE_EXPEDITEUR (ex. 2250700000000), ORANGE_NOM (facultatif, nom approuvé)
//   ou TWILIO_SID, TWILIO_TOKEN, TWILIO_FROM
//   GRACE_JUSQU (facultatif, ex. 2026-12-20) : jusqu'à cette date, un appareil déjà relié devient
//   « de confiance » à sa première connexion sans SMS (le temps que les appareils passent en 1.25).
// Déploiement : supabase functions deploy compte --no-verify-jwt
import { createClient } from 'npm:@supabase/supabase-js@2';
import {
  generateAuthenticationOptions, generateRegistrationOptions,
  verifyAuthenticationResponse, verifyRegistrationResponse,
} from 'npm:@simplewebauthn/server@13';

const URL_ = Deno.env.get('SUPABASE_URL')!;
const SERVICE = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;
const ANON = Deno.env.get('SUPABASE_ANON_KEY')!;
const RP_ID = 'paul-alabou.github.io';
const ORIGINES = ['https://paul-alabou.github.io'];
const admin = createClient(URL_, SERVICE, { auth: { persistSession: false, autoRefreshToken: false } });

const CORS = {
  'Access-Control-Allow-Origin': 'https://paul-alabou.github.io',
  'Access-Control-Allow-Headers': 'authorization, apikey, content-type, x-client-info',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
  'Vary': 'Origin',
};
const rep = (o: unknown, s = 200) => new Response(JSON.stringify(o), { status: s, headers: { ...CORS, 'Content-Type': 'application/json' } });
const err = (code: string, s = 400, extra: Record<string, unknown> = {}) => rep({ err: code, ...extra }, s);

const mail = (tel: string) => `t${tel}@comptes.vigie.app`;
const telOk = (t: unknown): t is string => typeof t === 'string' && /^225\d{10}$/.test(t);
const pwOk = (p: unknown): p is string => typeof p === 'string' && /^[0-9a-f]{64}$/.test(p);
const b64 = (u: Uint8Array) => btoa(String.fromCharCode(...u));
const unb64 = (s: string) => Uint8Array.from(atob(s), (c) => c.charCodeAt(0));
const enGrace = () => { const g = Deno.env.get('GRACE_JUSQU'); return !!g && Date.now() < Date.parse(g + 'T23:59:59Z'); };

async function rpc<T = unknown>(fn: string, args: Record<string, unknown>): Promise<T> {
  const { data, error } = await admin.rpc(fn, args);
  if (error) throw new Error(fn + ' : ' + error.message);
  return data as T;
}

// ---------- SMS ----------
const smsPret = () => !!(Deno.env.get('ORANGE_CLIENT_ID') || Deno.env.get('TWILIO_SID'));
async function envoyerSms(tel: string, code: string) {
  const texte = `VIGIE : votre code est ${code}. Il expire dans 10 minutes. Ne le donnez a personne, meme a quelqu'un qui dit venir de VIGIE.`;
  if (Deno.env.get('ORANGE_CLIENT_ID')) {
    const id = Deno.env.get('ORANGE_CLIENT_ID')!, sec = Deno.env.get('ORANGE_CLIENT_SECRET')!, exp = Deno.env.get('ORANGE_EXPEDITEUR')!;
    const t = await fetch('https://api.orange.com/oauth/v3/token', {
      method: 'POST',
      headers: { Authorization: 'Basic ' + btoa(id + ':' + sec), 'Content-Type': 'application/x-www-form-urlencoded', Accept: 'application/json' },
      body: 'grant_type=client_credentials',
    }).then((r) => r.json());
    if (!t.access_token) throw new Error('orange_jeton');
    const corps: Record<string, unknown> = {
      address: 'tel:+' + tel, senderAddress: 'tel:+' + exp, outboundSMSTextMessage: { message: texte },
    };
    const nom = Deno.env.get('ORANGE_NOM'); if (nom) corps.senderName = nom;
    const r = await fetch(`https://api.orange.com/smsmessaging/v1/outbound/${encodeURIComponent('tel:+' + exp)}/requests`, {
      method: 'POST', headers: { Authorization: 'Bearer ' + t.access_token, 'Content-Type': 'application/json' },
      body: JSON.stringify({ outboundSMSMessageRequest: corps }),
    });
    if (!r.ok) throw new Error('orange_envoi ' + r.status);
    return;
  }
  if (Deno.env.get('TWILIO_SID')) {
    const sid = Deno.env.get('TWILIO_SID')!, tok = Deno.env.get('TWILIO_TOKEN')!;
    const r = await fetch(`https://api.twilio.com/2010-04-01/Accounts/${sid}/Messages.json`, {
      method: 'POST', headers: { Authorization: 'Basic ' + btoa(sid + ':' + tok), 'Content-Type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({ To: '+' + tel, From: Deno.env.get('TWILIO_FROM')!, Body: texte }),
    });
    if (!r.ok) throw new Error('twilio_envoi ' + r.status);
    return;
  }
  throw new Error('sms_non_configure');
}
async function demanderSms(tel: string, but: 'creer' | 'appareil', ip: string | null) {
  if (!smsPret()) return { err: 'sms_indisponible' };
  const r = await rpc<{ code?: string; err?: string; reste?: number }>('vg_sms_demande', { p_tel: tel, p_but: but, p_ip: ip });
  if (!r.code) return r;
  await envoyerSms(tel, r.code);
  return { ok: true };
}

// ---------- session Supabase pour un compte, sans mot de passe ----------
async function session(uid: string, tel: string) {
  const { data, error } = await admin.auth.admin.generateLink({ type: 'magiclink', email: mail(tel) });
  if (error || !data?.properties?.hashed_token) throw new Error('lien : ' + (error?.message || '?'));
  if (data.user?.id !== uid) throw new Error('compte');
  const pub = createClient(URL_, ANON, { auth: { persistSession: false, autoRefreshToken: false } });
  const v = await pub.auth.verifyOtp({ token_hash: data.properties.hashed_token, type: 'magiclink' });
  if (v.error || !v.data.session) throw new Error('session : ' + (v.error?.message || '?'));
  return { tok: v.data.session.access_token, expire: v.data.session.expires_in, uid };
}

// ---------- utilisateur connecté (pour les empreintes) ----------
async function utilisateur(req: Request) {
  const h = req.headers.get('Authorization') || '';
  const t = h.startsWith('Bearer ') ? h.slice(7) : '';
  if (!t) return null;
  const { data } = await admin.auth.getUser(t);
  return data?.user || null;
}

async function optionsConnexion(uid: string) {
  const liste = await rpc<Array<{ id: string; transports: string[] | null }>>('vg_empreintes', { p_compte: uid });
  if (!liste.length) return null;
  const o = await generateAuthenticationOptions({
    rpID: RP_ID, userVerification: 'required',
    allowCredentials: liste.map((e) => ({ id: e.id, transports: (e.transports || undefined) as never })),
  });
  const defi = await rpc<string>('vg_defi_creer', { p_compte: uid, p_defi: o.challenge, p_but: 'connexion' });
  return { options: o, defi };
}

async function verifierEmpreinte(uid: string, defi: string, reponse: { id?: string }) {
  const attendu = await rpc<string | null>('vg_defi_prendre', { p_id: defi, p_compte: uid, p_but: 'connexion' });
  if (!attendu) return false;
  const liste = await rpc<Array<{ id: string; cle: string; compteur: number; transports: string[] | null }>>('vg_empreintes', { p_compte: uid });
  const e = liste.find((x) => x.id === reponse?.id);
  if (!e) return false;
  try {
    const v = await verifyAuthenticationResponse({
      response: reponse as never, expectedChallenge: attendu, expectedOrigin: ORIGINES, expectedRPID: RP_ID,
      requireUserVerification: true,
      credential: { id: e.id, publicKey: unb64(e.cle), counter: Number(e.compteur), transports: (e.transports || undefined) as never },
    });
    if (!v.verified) return false;
    await rpc('vg_empreinte_vue', { p_id: e.id, p_compte: uid, p_compteur: v.authenticationInfo.newCounter });
    return true;
  } catch { return false; }
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  if (req.method !== 'POST') return err('methode', 405);
  let b: Record<string, any>;
  try { b = await req.json(); } catch { return err('json'); }
  const ip = (req.headers.get('x-forwarded-for') || '').split(',')[0].trim() || null;
  const nomApp = typeof b.appareil === 'string' ? b.appareil.slice(0, 60) : '';
  try {
    switch (b.action) {
      // 1. Création : envoi du code SMS au numéro
      case 'sms_creer': {
        if (!telOk(b.tel)) return err('numero');
        const r = await demanderSms(b.tel, 'creer', ip);
        return 'err' in r && r.err ? err(r.err, 400, r) : rep({ ok: true });
      }
      // 2. Création : code SMS + code de la boutique -> compte, appareil de confiance, session
      case 'creer': {
        if (!telOk(b.tel) || !pwOk(b.pw)) return err('donnees');
        const v = await rpc<string>('vg_sms_verif', { p_tel: b.tel, p_but: 'creer', p_code: String(b.sms || '') });
        if (v !== 'ok') return err('sms_' + v);
        const secret = crypto.getRandomValues(new Uint8Array(32));
        const { data, error } = await admin.auth.admin.createUser({
          email: mail(b.tel), password: b64(secret), email_confirm: true, user_metadata: { tel: b.tel },
        });
        if (error || !data.user) return err(/already|exists|registered/i.test(error?.message || '') ? 'existe' : 'creation', 400);
        await rpc('vg_acces_creer', { p_compte: data.user.id, p_tel: b.tel, p_pw: b.pw });
        const jeton = await rpc<string>('vg_appareil_nouveau', { p_compte: data.user.id, p_nom: nomApp });
        return rep({ ...(await session(data.user.id, b.tel)), jeton });
      }
      // 3. Connexion : numéro + code, puis empreinte ou SMS si l'appareil n'est pas encore de confiance
      case 'connexion': {
        if (!telOk(b.tel) || !pwOk(b.pw)) return err('donnees');
        const r = await rpc<{ err?: string; compte?: string; confiance?: boolean; empreintes?: number; reste?: number; echecs?: number }>(
          'vg_connexion', { p_tel: b.tel, p_pw: b.pw, p_jeton: typeof b.jeton === 'string' ? b.jeton : null });
        if (r.err) return err(r.err, r.err === 'bloque' ? 429 : 401, r);
        const uid = r.compte!;
        if (r.confiance) return rep({ ...(await session(uid, b.tel)), jeton: b.jeton });
        let verifie = false;
        if (b.etape === 'empreinte' && typeof b.defi === 'string' && b.reponse) verifie = await verifierEmpreinte(uid, b.defi, b.reponse);
        else if (b.etape === 'sms' && typeof b.sms === 'string') {
          const v = await rpc<string>('vg_sms_verif', { p_tel: b.tel, p_but: 'appareil', p_code: b.sms });
          if (v !== 'ok') return err('sms_' + v);
          verifie = true;
        } else if (b.etape === 'sms_envoyer') {
          const s = await demanderSms(b.tel, 'appareil', ip);
          return 'err' in s && s.err ? err(s.err, 400, s) : rep({ etape: 'sms' });
        } else if (enGrace()) verifie = true;
        if (b.etape === 'empreinte' && !verifie) return err('empreinte', 401);
        if (!verifie) {
          const o = (r.empreintes || 0) > 0 ? await optionsConnexion(uid) : null;
          return rep({ etape: 'verif', empreinte: o, sms: smsPret() });
        }
        const jeton = await rpc<string>('vg_appareil_nouveau', { p_compte: uid, p_nom: nomApp });
        return rep({ ...(await session(uid, b.tel)), jeton });
      }
      // 4. Empreintes de la boutique connectée (3 au plus)
      case 'empreinte_options': {
        const u = await utilisateur(req); if (!u) return err('session', 401);
        const liste = await rpc<Array<{ id: string; transports: string[] | null }>>('vg_empreintes', { p_compte: u.id });
        if (liste.length >= 3) return err('max_empreintes');
        const tel = String(u.user_metadata?.tel || u.email?.slice(1, 14) || '');
        const o = await generateRegistrationOptions({
          rpName: 'VIGIE', rpID: RP_ID, userID: new TextEncoder().encode(u.id), userName: '+' + tel, userDisplayName: 'VIGIE ' + tel.slice(3),
          attestationType: 'none', excludeCredentials: liste.map((e) => ({ id: e.id, transports: (e.transports || undefined) as never })),
          authenticatorSelection: { authenticatorAttachment: 'platform', residentKey: 'preferred', userVerification: 'required' },
          supportedAlgorithmIDs: [-7, -257],
        });
        const defi = await rpc<string>('vg_defi_creer', { p_compte: u.id, p_defi: o.challenge, p_but: 'ajout' });
        return rep({ options: o, defi });
      }
      case 'empreinte_ajout': {
        const u = await utilisateur(req); if (!u) return err('session', 401);
        const attendu = await rpc<string | null>('vg_defi_prendre', { p_id: String(b.defi || ''), p_compte: u.id, p_but: 'ajout' });
        if (!attendu) return err('defi');
        const v = await verifyRegistrationResponse({
          response: b.reponse, expectedChallenge: attendu, expectedOrigin: ORIGINES, expectedRPID: RP_ID, requireUserVerification: true,
        });
        if (!v.verified || !v.registrationInfo) return err('empreinte');
        const c = v.registrationInfo.credential;
        try {
          await rpc('vg_empreinte_ajouter', {
            p_compte: u.id, p_id: c.id, p_cle: b64(c.publicKey), p_compteur: c.counter,
            p_transports: c.transports || null, p_nom: typeof b.nom === 'string' ? b.nom : nomApp,
          });
        } catch (e) { return err(/max_empreintes/.test(String(e)) ? 'max_empreintes' : 'enregistrement'); }
        return rep({ ok: true });
      }
      case 'empreintes': {
        const u = await utilisateur(req); if (!u) return err('session', 401);
        const l = await rpc<Array<{ id: string; nom: string; cree_le: string; vu_le: string }>>('vg_empreintes', { p_compte: u.id });
        return rep({ liste: l.map((e) => ({ id: e.id, nom: e.nom, cree_le: e.cree_le, vu_le: e.vu_le })) });
      }
      case 'empreinte_retirer': {
        const u = await utilisateur(req); if (!u) return err('session', 401);
        return rep({ ok: await rpc<boolean>('vg_empreinte_retirer', { p_id: String(b.id || ''), p_compte: u.id }) });
      }
      default: return err('action');
    }
  } catch (e) {
    console.error(e);
    return err('serveur', 500);
  }
});
