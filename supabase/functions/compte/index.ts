// VIGIE 1.27 : fonction serveur « compte » (sans frais : aucun SMS)
// Création de boutique, connexion numéro + code vérifiée par le serveur (blocage après 5 erreurs),
// double vérification sur un nouvel appareil : empreinte, clé de secours (montrée à la création)
// ou code de déblocage donné par l'administrateur ; empreintes (3 au plus par boutique) ;
// vérification gratuite du numéro par un message WhatsApp envoyé depuis ce numéro ;
// ajout d'un membre de l'équipe du back office par le chef d'agence ;
// 1.27 : changement du numéro de la boutique (code actuel + clé de secours, empreinte ou code de déblocage).
// 1.31 : état du compte (numéro vérifié), horaires d'ouverture et rendez-vous des salons.
// 1.38 : code personnel oublié (clé de secours ou code de déblocage envoyé par WhatsApp), anciennes données mises de côté 90 jours.
// 1.70 : commandes validées dans le catalogue, lues et traitées par la boutique connectée.
//
// Secret facultatif (Edge Functions > Secrets) :
//   GRACE_JUSQU (ex. 2026-12-20) : jusqu'à cette date, un appareil déjà relié devient
//   « de confiance » à sa première connexion (le temps que les appareils passent en 1.25).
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
// 1.27 : le code d'erreur passe toujours en dernier (avant, le « faux » renvoyé par la base remplaçait « secours_faux »)
const err = (code: string, s = 400, extra: Record<string, unknown> = {}) => rep({ ...extra, err: code }, s);
const inactif = async (id: string) => (await rpc<string>('vg_statut', { p_compte: id })) === 'inactif';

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

// 1.32 : niveau de connexion lu dans le jeton déjà vérifié par getUser (aal2 = code de l'appli d'authentification donné)
function niveauAal(req: Request) {
  try {
    const t = (req.headers.get('Authorization') || '').slice(7).split('.')[1] || '';
    return JSON.parse(atob(t.replace(/-/g, '+').replace(/_/g, '/').padEnd(Math.ceil(t.length / 4) * 4, '='))).aal || '';
  } catch { return ''; }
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
  // 1.32 : adresse posée par Cloudflare (le client ne peut pas la changer) ; x-forwarded-for n'est plus lu car sa 1re valeur se falsifie
  const ip = req.headers.get('cf-connecting-ip') || req.headers.get('x-real-ip') || null;
  const nomApp = typeof b.appareil === 'string' ? b.appareil.slice(0, 60) : '';
  try {
    switch (b.action) {
      // 1. Création : numéro + code de la boutique -> compte, appareil de confiance, clé de secours, session
      case 'creer': {
        if (!telOk(b.tel) || !pwOk(b.pw)) return err('donnees');
        // 1.27 : numéro quitté il y a moins de 90 jours par une autre boutique : gardé pour elle
        if (await rpc<boolean>('vg_tel_reserve', { p_tel: b.tel })) return err('existe');
        const lim = await rpc<string>('vg_creation_ok', { p_ip: ip });
        if (lim !== 'ok') return err(lim, 429);
        const secret = crypto.getRandomValues(new Uint8Array(32));
        const { data, error } = await admin.auth.admin.createUser({
          email: mail(b.tel), password: b64(secret), email_confirm: true, user_metadata: { tel: b.tel },
        });
        if (error || !data.user) return err(/already|exists|registered/i.test(error?.message || '') ? 'existe' : 'creation', 400);
        await rpc('vg_acces_creer', { p_compte: data.user.id, p_tel: b.tel, p_pw: b.pw });
        const jeton = await rpc<string>('vg_appareil_nouveau', { p_compte: data.user.id, p_nom: nomApp });
        const secours = await rpc<string>('vg_secours_nouvelle', { p_compte: data.user.id });
        return rep({ ...(await session(data.user.id, b.tel)), jeton, secours });
      }
      // 2. Connexion : numéro + code, puis empreinte, clé de secours ou code de déblocage si l'appareil est nouveau
      case 'connexion': {
        if (!telOk(b.tel) || !pwOk(b.pw)) return err('donnees');
        const r = await rpc<{ err?: string; compte?: string; confiance?: boolean; secours?: boolean; verifie?: boolean; empreintes?: number; reste?: number; echecs?: number }>(
          'vg_connexion', { p_tel: b.tel, p_pw: b.pw, p_jeton: typeof b.jeton === 'string' ? b.jeton : null });
        if (r.err === 'inconnu') {
          // 1.27 : ancien numéro d'une boutique qui en a changé : avec le bon code, l'appareil apprend le nouveau numéro
          const o = await rpc<{ err?: string; nouveau?: string; reste?: number; echecs?: number }>('vg_tel_ancien', { p_tel: b.tel, p_pw: b.pw });
          if (o.nouveau) return err('numero_change', 409, { nouveau: o.nouveau });
          if (o.err && o.err !== 'inconnu') return err(o.err, o.err === 'bloque' ? 429 : 401, o);
        }
        if (r.err) return err(r.err, r.err === 'bloque' ? 429 : 401, r);
        const uid = r.compte!;
        // 1.30 : boutique mise en « Inactif » par le chef d'agence : connexion refusée, rien n'est effacé
        if (await inactif(uid)) return err('inactif', 403);
        // compte sans clé de secours (créé avant la 1.25, ou clé utilisée) : une nouvelle clé est remise une fois
        const cle = async (forcer: boolean) => (forcer || !r.secours) ? { secours: await rpc<string>('vg_secours_nouvelle', { p_compte: uid }) } : {};
        if (r.confiance) return rep({ ...(await session(uid, b.tel)), jeton: b.jeton, verifie: r.verifie, ...(await cle(false)) });
        let verifie = false, cleUsee = false;
        if (b.etape === 'empreinte' && typeof b.defi === 'string' && b.reponse) {
          verifie = await verifierEmpreinte(uid, b.defi, b.reponse);
          if (!verifie) return err('empreinte', 401);
        } else if (b.etape === 'secours' && typeof b.cle === 'string') {
          const v = await rpc<{ ok?: boolean; err?: string; reste?: number; echecs?: number }>('vg_secours_verif', { p_compte: uid, p_cle: b.cle });
          if (!v.ok) return v.reste ? err('bloque', 429, v) : err('secours_faux', 401, v);
          verifie = cleUsee = true;
        } else if (b.etape === 'deblocage' && typeof b.code === 'string') {
          const v = await rpc<{ ok?: boolean; err?: string; reste?: number; echecs?: number }>('vg_deblocage_verif', { p_compte: uid, p_code: b.code });
          if (!v.ok) return v.reste ? err('bloque', 429, v) : err('deblocage_faux', 401, v);
          verifie = true;
        } else if (enGrace()) verifie = true;
        // 1.26 : boutique créée avant la 1.25 (aucun appareil reconnu, aucune clé de secours, aucune empreinte) :
        // le numéro + le bon code suffisent UNE fois, comme avant la 1.25. vg_premier_appareil vérifie tout cela
        // et inscrit l'appareil dans la même transaction (deux essais en même temps ne passent pas tous les deux).
        // Cet appareil reçoit la première clé de secours ; les appareils suivants devront la donner.
        if (!verifie && !r.secours && (r.empreintes || 0) === 0) {
          const j1 = await rpc<string | null>('vg_premier_appareil', { p_compte: uid, p_nom: nomApp });
          if (j1) {
            await rpc('vg_succes', { p_compte: uid });
            return rep({ ...(await session(uid, b.tel)), jeton: j1, verifie: r.verifie, premier: true, ...(await cle(false)) });
          }
        }
        if (!verifie) {
          const o = (r.empreintes || 0) > 0 ? await optionsConnexion(uid) : null;
          return rep({ etape: 'verif', empreinte: o, secours: !!r.secours });
        }
        await rpc('vg_succes', { p_compte: uid });
        const jeton = await rpc<string>('vg_appareil_nouveau', { p_compte: uid, p_nom: nomApp });
        return rep({ ...(await session(uid, b.tel)), jeton, verifie: r.verifie, ...(await cle(cleUsee)) });
      }
      // 3. Clé de secours : en remettre une nouvelle (l'ancienne ne marche plus)
      case 'secours_nouvelle': {
        const u = await utilisateur(req); if (!u) return err('session', 401); if (await inactif(u.id)) return err('inactif', 403);
        return rep({ secours: await rpc<string>('vg_secours_nouvelle', { p_compte: u.id }) });
      }
      // 1.27 : changer le numéro de la boutique sans la perdre. Deux preuves : le code actuel (mêmes erreurs et même
      // blocage que la connexion) PUIS la clé de secours, l'empreinte ou un code de déblocage donné par VIGIE.
      // b.pw : sha256('vigie|numéro actuel|code') ; b.pw2 : sha256('vigie|nouveau numéro|code'), calculés par l'appli.
      case 'tel_changer': {
        const u = await utilisateur(req); if (!u) return err('session', 401); if (await inactif(u.id)) return err('inactif', 403);
        if (!telOk(b.nouveau) || !pwOk(b.pw) || !pwOk(b.pw2)) return err('donnees');
        const actuel = await rpc<string | null>('vg_tel', { p_compte: u.id });
        if (!actuel) return err('compte', 403);
        const libre = await rpc<string>('vg_tel_libre', { p_compte: u.id, p_tel: b.nouveau });
        if (libre !== 'ok') return err(libre, libre === 'existe' ? 409 : libre === 'limite' ? 429 : 400);
        const r = await rpc<{ err?: string; compte?: string; secours?: boolean; empreintes?: number; reste?: number; echecs?: number }>(
          'vg_connexion', { p_tel: actuel, p_pw: b.pw, p_jeton: null });
        if (r.err) return err(r.err === 'inconnu' ? 'faux' : r.err, r.err === 'bloque' ? 429 : 401, r);
        if (r.compte !== u.id) return err('compte', 403);
        let moyen = '';
        if (b.etape === 'empreinte' && typeof b.defi === 'string' && b.reponse) {
          if (!(await verifierEmpreinte(u.id, b.defi, b.reponse))) return err('empreinte', 401);
          moyen = 'empreinte';
        } else if (b.etape === 'secours' && typeof b.cle === 'string') {
          const v = await rpc<{ ok?: boolean; reste?: number; echecs?: number }>('vg_secours_verif', { p_compte: u.id, p_cle: b.cle });
          if (!v.ok) return v.reste ? err('bloque', 429, v) : err('secours_faux', 401, v);
          moyen = 'secours';
        } else if (b.etape === 'deblocage' && typeof b.code === 'string') {
          const v = await rpc<{ ok?: boolean; reste?: number; echecs?: number }>('vg_deblocage_verif', { p_compte: u.id, p_code: b.code });
          if (!v.ok) return v.reste ? err('bloque', 429, v) : err('deblocage_faux', 401, v);
          moyen = 'deblocage';
        } else {
          const o = (r.empreintes || 0) > 0 ? await optionsConnexion(u.id) : null;
          return rep({ etape: 'verif', empreinte: o, secours: !!r.secours });
        }
        // la clé de secours utilisée ne marche plus : une nouvelle est remise, même si la suite échoue
        const cle = moyen === 'secours' ? { secours: await rpc<string>('vg_secours_nouvelle', { p_compte: u.id }) } : {};
        const { error: eu } = await admin.auth.admin.updateUserById(u.id, { email: mail(b.nouveau), email_confirm: true, user_metadata: { tel: b.nouveau } });
        if (eu) return err(/already|exists|registered/i.test(eu.message || '') ? 'existe' : 'serveur', /already|exists|registered/i.test(eu.message || '') ? 409 : 500, cle);
        try {
          await rpc('vg_tel_changer', { p_compte: u.id, p_nouveau: b.nouveau, p_pw: b.pw2, p_moyen: moyen });
        } catch (e) {
          await admin.auth.admin.updateUserById(u.id, { email: mail(actuel), email_confirm: true, user_metadata: { tel: actuel } });
          const c = /existe|limite|meme|donnees/.exec(String(e))?.[0];
          return err(c || 'serveur', c ? 409 : 500, cle);
        }
        await rpc('vg_succes', { p_compte: u.id });
        return rep({ ...(await session(u.id, b.nouveau)), tel: b.nouveau, ancien: actuel, ...cle });
      }
      // 1.38 : code personnel oublié. Demande d'un code de déblocage à VIGIE (sans être connecté) :
      // la demande arrive dans Tâches ; la réponse est toujours la même, que le numéro ait une boutique ou non.
      case 'oubli_demande': {
        if (!telOk(b.tel)) return err('donnees');
        const r = await rpc<string>('vg_oubli_demande', { p_tel: b.tel, p_ip: ip });
        if (r === 'trop') return err('trop_oubli', 429);
        if (r !== 'ok') return err(r);
        return rep({ ok: true });
      }
      // 1.38 : nouveau code avec une preuve (clé de secours, ou code de déblocage envoyé par VIGIE sur WhatsApp).
      // b.pw : sha256('vigie|numéro|nouveau code'), calculé par l'appli. Tout est vérifié par vg_code_oublie
      // (blocage après 5 erreurs, preuve à usage unique, appareils et sessions retirés, ancienne donnée mise de côté).
      case 'code_oublie': {
        if (!telOk(b.tel) || !pwOk(b.pw)) return err('donnees');
        const etape = b.etape === 'secours' || b.etape === 'deblocage' ? b.etape : '';
        const preuve = etape === 'secours' ? b.cle : b.code;
        if (!etape || typeof preuve !== 'string' || preuve.length > 20) return err('donnees');
        const r = await rpc<{ ok?: boolean; err?: string; compte?: string; donnees?: boolean; reste?: number; echecs?: number }>(
          'vg_code_oublie', { p_tel: b.tel, p_etape: etape, p_preuve: preuve, p_pw: b.pw, p_ip: ip });
        // numéro sans boutique : même réponse qu'une mauvaise preuve (on ne révèle pas quels numéros ont un compte)
        if (r.err === 'inconnu') return err(etape === 'secours' ? 'secours_faux' : 'deblocage_faux', 401);
        if (r.err) return err(r.err, r.err === 'bloque' ? 429 : r.err === 'inactif' ? 403 : 401, r);
        const uid = r.compte!;
        const jeton = await rpc<string>('vg_appareil_nouveau', { p_compte: uid, p_nom: nomApp });
        const secours = await rpc<string>('vg_secours_nouvelle', { p_compte: uid });
        const verifie = (await rpc<{ verifie?: boolean }>('vg_etat', { p_compte: uid }).catch(() => ({} as { verifie?: boolean }))).verifie;
        return rep({ ...(await session(uid, b.tel)), jeton, secours, donnees: !!r.donnees, ...(typeof verifie === 'boolean' ? { verifie } : {}) });
      }
      // Vérification du numéro par WhatsApp (gratuite) : code à envoyer depuis le numéro de la boutique
      case 'verif_demande': {
        const u = await utilisateur(req); if (!u) return err('session', 401); if (await inactif(u.id)) return err('inactif', 403);
        return rep(await rpc('vg_verif_demande', { p_compte: u.id }));
      }
      // 4. Empreintes de la boutique connectée (3 au plus)
      case 'empreinte_options': {
        const u = await utilisateur(req); if (!u) return err('session', 401); if (await inactif(u.id)) return err('inactif', 403);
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
        const u = await utilisateur(req); if (!u) return err('session', 401); if (await inactif(u.id)) return err('inactif', 403);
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
        const u = await utilisateur(req); if (!u) return err('session', 401); if (await inactif(u.id)) return err('inactif', 403);
        const l = await rpc<Array<{ id: string; nom: string; cree_le: string; vu_le: string }>>('vg_empreintes', { p_compte: u.id });
        return rep({ liste: l.map((e) => ({ id: e.id, nom: e.nom, cree_le: e.cree_le, vu_le: e.vu_le })) });
      }
      case 'empreinte_retirer': {
        const u = await utilisateur(req); if (!u) return err('session', 401); if (await inactif(u.id)) return err('inactif', 403);
        return rep({ ok: await rpc<boolean>('vg_empreinte_retirer', { p_id: String(b.id || ''), p_compte: u.id }) });
      }
      // Back office : le chef d'agence ajoute un membre de l'équipe par son e-mail (niveau agent, manager ou chef).
      // Le membre entre ensuite avec « Recevoir un lien de connexion » sur la page admin.
      case 'equipe_inviter': {
        // Chef d'agence : ajoute un manager ou un agent ; Manager : ajoute un agent.
        // Tout est vérifié par vg_equipe_peut AVANT de créer le compte (niveau, cible, limite du jour).
        const u = await utilisateur(req); if (!u) return err('session', 401); if (await inactif(u.id)) return err('inactif', 403);
        // 1.32 : inviter un membre exige la 2e étape du back office (code de l'appli d'authentification)
        if (niveauAal(req) !== 'aal2') return err('aal2', 403);
        const email = String(b.email || '').trim().toLowerCase();
        const role = String(b.role || '');
        if (!/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(email) || email.length > 120 || email.endsWith('@comptes.vigie.app')) return err('email');
        if (!['agent', 'manager', 'chef'].includes(role)) return err('role');
        const refus = await rpc<string | null>('vg_equipe_peut', { p_par: u.id, p_email: email, p_role: role });
        if (refus) return err(refus, refus === 'niveau' ? 403 : refus === 'limite' ? 429 : 400);
        let uid = await rpc<string | null>('vg_uid_email', { p_email: email });
        if (!uid) {
          const { data, error } = await admin.auth.admin.createUser({ email, email_confirm: true });
          if (error || !data?.user) throw new Error('membre : ' + (error?.message || '?'));
          uid = data.user.id;
        }
        await rpc('vg_equipe_ajouter', { p_par: u.id, p_uid: uid, p_role: role, p_nom: String(b.nom || '') });
        return rep({ ok: true });
      }
      // 1.31 : état du compte (numéro vérifié par VIGIE, rendez-vous en attente) pour l'appli
      case 'etat': {
        const u = await utilisateur(req); if (!u) return err('session', 401); if (await inactif(u.id)) return err('inactif', 403);
        return rep(await rpc('vg_etat', { p_compte: u.id }));
      }
      // 1.31 : horaires d'ouverture et rendez-vous des salons (coiffure, couture)
      case 'horaires': {
        const u = await utilisateur(req); if (!u) return err('session', 401); if (await inactif(u.id)) return err('inactif', 403);
        return rep(await rpc('vg_horaires', { p_compte: u.id }));
      }
      case 'horaires_set': {
        const u = await utilisateur(req); if (!u) return err('session', 401); if (await inactif(u.id)) return err('inactif', 403);
        if (!b.jours || typeof b.jours !== 'object' || Array.isArray(b.jours)) return err('donnees');
        const j = await rpc<Record<string, unknown>>('vg_horaires_set', { p_compte: u.id, p_jours: b.jours });
        return rep(j, j?.err ? 400 : 200);
      }
      case 'rdv_liste': {
        const u = await utilisateur(req); if (!u) return err('session', 401); if (await inactif(u.id)) return err('inactif', 403);
        return rep({ liste: await rpc('vg_rdv_liste', { p_compte: u.id }) });
      }
      case 'rdv_confirmer': {
        const u = await utilisateur(req); if (!u) return err('session', 401); if (await inactif(u.id)) return err('inactif', 403);
        const ref = String(b.ref || ''), jour = String(b.jour || ''), heure = String(b.heure || ''), duree = Math.floor(Number(b.duree));
        if (!/^RDV-\d{6,}$/.test(ref) || !/^\d{4}-\d{2}-\d{2}$/.test(jour) || !/^\d{2}:\d{2}$/.test(heure) || !(duree >= 10 && duree <= 480)) return err('donnees');
        const j = await rpc<Record<string, unknown>>('vg_rdv_confirmer', { p_compte: u.id, p_ref: ref, p_jour: jour, p_heure: heure, p_duree: duree });
        return rep(j, j?.err ? 409 : 200);
      }
      case 'rdv_refuser': {
        const u = await utilisateur(req); if (!u) return err('session', 401); if (await inactif(u.id)) return err('inactif', 403);
        const ref = String(b.ref || ''); if (!/^RDV-\d{6,}$/.test(ref)) return err('donnees');
        const j = await rpc<Record<string, unknown>>('vg_rdv_refuser', { p_compte: u.id, p_ref: ref });
        return rep(j, j?.err ? 409 : 200);
      }
      // 1.70 : commandes validées dans le catalogue, avec le numéro du client, pour la boutique connectée seulement
      case 'cmd_liste': {
        const u = await utilisateur(req); if (!u) return err('session', 401); if (await inactif(u.id)) return err('inactif', 403);
        return rep({ liste: await rpc('vg_cmd_liste', { p_compte: u.id }) });
      }
      case 'cmd_traiter': {
        const u = await utilisateur(req); if (!u) return err('session', 401); if (await inactif(u.id)) return err('inactif', 403);
        const id = Math.floor(Number(b.id)), etat = String(b.etat || '');
        if (!(id > 0) || !['acceptee', 'retiree', 'fausse'].includes(etat)) return err('donnees');
        const j = await rpc<Record<string, unknown>>('vg_cmd_traiter', { p_compte: u.id, p_id: id, p_etat: etat, p_num: String(b.num || '').slice(0, 20) });
        return rep(j, j?.err ? 404 : 200);
      }
      default: return err('action');
    }
  } catch (e) {
    console.error(e);
    return err('serveur', 500);
  }
});
