// VIGIE : envoi d'une notification « push » sans bibliothèque extérieure (Web Push, RFC 8291 + VAPID RFC 8292)
// Chiffrement aes128gcm avec WebCrypto, signature ES256 du jeton VAPID.
const enc = new TextEncoder();
type B = BufferSource;
export const b64u = (u: Uint8Array) => btoa(String.fromCharCode(...u)).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
export const unb64u = (s: string) => { s = s.replace(/-/g, '+').replace(/_/g, '/'); while (s.length % 4) s += '='; return Uint8Array.from(atob(s), (c) => c.charCodeAt(0)); };
const cat = (...a: Uint8Array[]) => { const o = new Uint8Array(a.reduce((n, x) => n + x.length, 0)); let i = 0; for (const x of a) { o.set(x, i); i += x.length; } return o; };

async function hkdf(salt: Uint8Array, ikm: Uint8Array, info: Uint8Array, len: number) {
  const k = await crypto.subtle.importKey('raw', ikm as B, 'HKDF', false, ['deriveBits']);
  return new Uint8Array(await crypto.subtle.deriveBits({ name: 'HKDF', hash: 'SHA-256', salt: salt as B, info: info as B }, k, len * 8));
}

// clé VAPID : publique (65 octets, base64url) + privée (32 octets, base64url)
export async function vapidKey(pub: string, priv: string) {
  const p = unb64u(pub);
  const jwk = { kty: 'EC', crv: 'P-256', x: b64u(p.slice(1, 33)), y: b64u(p.slice(33, 65)), d: priv, ext: true };
  return await crypto.subtle.importKey('jwk', jwk, { name: 'ECDSA', namedCurve: 'P-256' }, false, ['sign']);
}

async function vapidJwt(endpoint: string, key: CryptoKey, sujet: string) {
  const aud = new URL(endpoint).origin;
  const h = b64u(enc.encode(JSON.stringify({ typ: 'JWT', alg: 'ES256' })));
  const c = b64u(enc.encode(JSON.stringify({ aud, exp: Math.floor(Date.now() / 1000) + 12 * 3600, sub: sujet })));
  const sig = new Uint8Array(await crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, key, enc.encode(h + '.' + c) as B));
  return h + '.' + c + '.' + b64u(sig);
}

async function chiffrer(p256dh: string, auth: string, texte: Uint8Array) {
  const ua = unb64u(p256dh), sec = unb64u(auth);
  const as = await crypto.subtle.generateKey({ name: 'ECDH', namedCurve: 'P-256' }, true, ['deriveBits']) as CryptoKeyPair;
  const asPub = new Uint8Array(await crypto.subtle.exportKey('raw', as.publicKey));
  const uaKey = await crypto.subtle.importKey('raw', ua as B, { name: 'ECDH', namedCurve: 'P-256' }, false, []);
  const ecdh = new Uint8Array(await crypto.subtle.deriveBits({ name: 'ECDH', public: uaKey }, as.privateKey, 256));
  const ikm = await hkdf(sec, ecdh, cat(enc.encode('WebPush: info\0'), ua, asPub), 32);
  const salt = crypto.getRandomValues(new Uint8Array(16));
  const cek = await hkdf(salt, ikm, enc.encode('Content-Encoding: aes128gcm\0'), 16);
  const nonce = await hkdf(salt, ikm, enc.encode('Content-Encoding: nonce\0'), 12);
  const k = await crypto.subtle.importKey('raw', cek as B, 'AES-GCM', false, ['encrypt']);
  const ct = new Uint8Array(await crypto.subtle.encrypt({ name: 'AES-GCM', iv: nonce as B }, k, cat(texte, new Uint8Array([2])) as B));
  const rs = new Uint8Array([0, 0, 16, 0]); // 4096
  return cat(salt, rs, new Uint8Array([asPub.length]), asPub, ct);
}

export type Abo = { endpoint: string; p256dh: string; auth: string };
// renvoie le code HTTP du service push (201 = accepté, 404/410 = adresse morte)
export async function envoyer(a: Abo, charge: unknown, vapidPub: string, key: CryptoKey, sujet: string, topic?: string) {
  const corps = await chiffrer(a.p256dh, a.auth, enc.encode(JSON.stringify(charge)));
  const jwt = await vapidJwt(a.endpoint, key, sujet);
  const h: Record<string, string> = {
    'Content-Encoding': 'aes128gcm', 'Content-Type': 'application/octet-stream', 'TTL': String(4 * 24 * 3600), 'Urgency': 'normal',
    'Authorization': `vapid t=${jwt}, k=${vapidPub}`,
  };
  if (topic) h['Topic'] = topic.replace(/[^A-Za-z0-9_-]/g, '').slice(0, 32);
  const r = await fetch(a.endpoint, { method: 'POST', headers: h, body: corps as B, signal: AbortSignal.timeout(15000) });
  try { await r.arrayBuffer(); } catch (_) { /* rien */ }
  return r.status;
}
