// Minyan reminders. Runs in Supabase as the "minyan-push" function, called every 5 minutes on weekday mornings.
// Deploy with Verify JWT OFF: "due" only sends what is due, once, and "welcome" sends one notice per phone.
const SITE = 'https://sshirt1.github.io/minyan/';
const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};

const enc = new TextEncoder();
const b64u = (buf) => {
  const u8 = buf instanceof Uint8Array ? buf : new Uint8Array(buf);
  let s = '';
  for (const b of u8) s += String.fromCharCode(b);
  return btoa(s).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
};
const fromB64u = (s) => Uint8Array.from(atob(s.replace(/-/g, '+').replace(/_/g, '/') + '==='.slice((s.length + 3) % 4)), (c) => c.charCodeAt(0));
const concat = (...parts) => {
  const out = new Uint8Array(parts.reduce((t, p) => t + p.length, 0));
  let k = 0;
  for (const p of parts) { out.set(p, k); k += p.length; }
  return out;
};

export async function makeVapidKeys() {
  const kp = await crypto.subtle.generateKey({ name: 'ECDSA', namedCurve: 'P-256' }, true, ['sign', 'verify']);
  const jwk = await crypto.subtle.exportKey('jwk', kp.privateKey);
  const publicKey = b64u(concat(new Uint8Array([4]), fromB64u(jwk.x), fromB64u(jwk.y)));
  return { publicKey, privateJwk: { kty: 'EC', crv: 'P-256', x: jwk.x, y: jwk.y, d: jwk.d } };
}

async function vapidHeader(endpoint, keys) {
  const aud = new URL(endpoint).origin;
  const header = b64u(enc.encode(JSON.stringify({ typ: 'JWT', alg: 'ES256' })));
  const claims = b64u(enc.encode(JSON.stringify({ aud, exp: Math.floor(Date.now() / 1000) + 12 * 3600, sub: SITE })));
  const key = await crypto.subtle.importKey('jwk', { ...keys.privateJwk, ext: true }, { name: 'ECDSA', namedCurve: 'P-256' }, false, ['sign']);
  const sig = await crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, key, enc.encode(`${header}.${claims}`));
  return `vapid t=${header}.${claims}.${b64u(sig)}, k=${keys.publicKey}`;
}

async function hkdf(salt, ikm, info, bytes) {
  const key = await crypto.subtle.importKey('raw', ikm, 'HKDF', false, ['deriveBits']);
  return new Uint8Array(await crypto.subtle.deriveBits({ name: 'HKDF', hash: 'SHA-256', salt, info }, key, bytes * 8));
}

export async function encryptPayload(sub, text) {
  const uaPublic = fromB64u(sub.p256dh), authSecret = fromB64u(sub.auth);
  const local = await crypto.subtle.generateKey({ name: 'ECDH', namedCurve: 'P-256' }, true, ['deriveBits']);
  const asPublic = new Uint8Array(await crypto.subtle.exportKey('raw', local.publicKey));
  const uaKey = await crypto.subtle.importKey('raw', uaPublic, { name: 'ECDH', namedCurve: 'P-256' }, false, []);
  const shared = new Uint8Array(await crypto.subtle.deriveBits({ name: 'ECDH', public: uaKey }, local.privateKey, 256));
  const ikm = await hkdf(authSecret, shared, concat(enc.encode('WebPush: info\0'), uaPublic, asPublic), 32);
  const salt = crypto.getRandomValues(new Uint8Array(16));
  const cek = await hkdf(salt, ikm, enc.encode('Content-Encoding: aes128gcm\0'), 16);
  const nonce = await hkdf(salt, ikm, enc.encode('Content-Encoding: nonce\0'), 12);
  const aes = await crypto.subtle.importKey('raw', cek, 'AES-GCM', false, ['encrypt']);
  const cipher = new Uint8Array(await crypto.subtle.encrypt({ name: 'AES-GCM', iv: nonce }, aes, concat(enc.encode(text), new Uint8Array([2]))));
  const rs = new Uint8Array([0, 0, 16, 0]);
  return concat(salt, rs, new Uint8Array([asPublic.length]), asPublic, cipher);
}

export async function sendPush(sub, payload, keys, topic) {
  const body = await encryptPayload(sub, JSON.stringify(payload));
  const headers = {
    Authorization: await vapidHeader(sub.endpoint, keys),
    'Content-Encoding': 'aes128gcm', 'Content-Type': 'application/octet-stream', TTL: '7200', Urgency: 'high',
  };
  if (topic) headers.Topic = topic;
  const res = await fetch(sub.endpoint, { method: 'POST', headers, body });
  return res.status;
}

async function rpc(fn, body) {
  const D = globalThis.Deno.env;
  let key = D.get('SUPABASE_SERVICE_ROLE_KEY');
  if (!key) key = Object.values(JSON.parse(D.get('SUPABASE_SECRET_KEYS') || '{}'))[0];
  const headers = { apikey: key, 'Content-Type': 'application/json' };
  if (/^eyJ/.test(key)) headers.Authorization = `Bearer ${key}`;
  const res = await fetch(`${D.get('SUPABASE_URL')}/rest/v1/rpc/${fn}`, { method: 'POST', headers, body: JSON.stringify(body) });
  if (!res.ok) throw new Error(`${fn}: ${res.status}`);
  const t = await res.text();
  return t ? JSON.parse(t) : null;
}

export function message(total, welcome) {
  if (welcome) return { title: 'Minyan reminders are on', body: "You'll get one at your chosen time, Monday through Thursday." };
  const left = 10 - total;
  return { title: 'Can you make the 12:35 minyan?',
    body: left > 0 ? `${total} confirmed, ${left} more needed. Tap to sign up.` : `We have ${total} already. Tap if you're coming too.` };
}

globalThis.Deno?.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  const json = (o, status = 200) => new Response(JSON.stringify(o), { status, headers: { ...CORS, 'Content-Type': 'application/json' } });
  try {
    const { action, endpoint } = await req.json();
    if (action === 'setup') {
      const k = await makeVapidKeys();
      await rpc('minyan_push_setkey', { p_public: k.publicKey, p_private: k.privateJwk });
      return json({ ok: true });
    }
    if (action !== 'due' && !(action === 'welcome' && typeof endpoint === 'string')) return json({ error: 'unknown action' }, 400);
    const c = await rpc('minyan_push_claim', { p_endpoint: action === 'welcome' ? endpoint : null });
    let sent = 0;
    await Promise.all(c.subs.map(async (s) => {
      try {
        const status = await sendPush(s, message(c.total, action === 'welcome'), c.key, 'minyan');
        if (status === 404 || status === 410) await rpc('minyan_unremind', { p_endpoint: s.endpoint });
        else if (status < 300) sent++;
        else console.warn('push refused', status, new URL(s.endpoint).host);
      } catch (e) { console.warn('push failed', e.message); }
    }));
    return json({ sent });
  } catch (e) { console.error(e); return json({ error: 'failed' }, 500); }
});
