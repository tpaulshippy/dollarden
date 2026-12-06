// Auth: password bootstrap/login + JWT session tokens.
// Upstream actual-server uses opaque uuid session tokens with argon2id/bcrypt
// password hashes (see sync-server/src/accounts/password.js). Argon2/bcrypt
// cost 50-300ms of CPU -- fatal under the Workers Free 10ms CPU budget -- so
// this shim deliberately differs (documented in README.md):
//   * password hashing: single salted SHA-256 via WebCrypto (sub-ms) + unique
//     16-byte salt per password, with a versioned format so a future
//     argon2/bcrypt migration can re-hash on next login;
//   * sessions: stateless JWT (HS256, verified per request, sub-ms) backed by
//     a D1 `sessions` row so logout/expiry revokes immediately.
// Expensive work happens at login only; every other request is one HMAC
// verify + one indexed D1 lookup.

const textEncoder = new TextEncoder();

const HASH_VERSION = 'nn1';
export const TOKEN_TTL_SECONDS_DEFAULT = 31536000; // 1 year (upstream default: never expires)

function toB64Url(bytes) {
  let s = '';
  for (let i = 0; i < bytes.length; i++) s += String.fromCharCode(bytes[i]);
  return btoa(s).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

function fromB64Url(s) {
  const padded = s.replace(/-/g, '+').replace(/_/g, '/');
  const bin = atob(padded + '='.repeat((4 - (padded.length % 4)) % 4));
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

async function sha256Bytes(data) {
  return new Uint8Array(await crypto.subtle.digest('SHA-256', data));
}

function concatBytes(a, b) {
  const out = new Uint8Array(a.length + b.length);
  out.set(a, 0);
  out.set(b, a.length);
  return out;
}

export function isValidPassword(password) {
  return typeof password === 'string' && password.length > 0;
}

// Stored format: `nn1$<salt-b64url>$<sha256(salt || password)-b64url>`
export async function hashPassword(password) {
  if (!isValidPassword(password)) throw new TypeError('invalid-password');
  const salt = crypto.getRandomValues(new Uint8Array(16));
  const digest = await sha256Bytes(
    concatBytes(salt, textEncoder.encode(password)),
  );
  return `${HASH_VERSION}$${toB64Url(salt)}$${toB64Url(digest)}`;
}

export async function verifyPassword(password, stored) {
  if (!isValidPassword(password) || typeof stored !== 'string') return false;
  const parts = stored.split('$');
  if (parts.length !== 3 || parts[0] !== HASH_VERSION) return false;
  let salt, expected;
  try {
    salt = fromB64Url(parts[1]);
    expected = fromB64Url(parts[2]);
  } catch {
    return false;
  }
  const digest = await sha256Bytes(
    concatBytes(salt, textEncoder.encode(password)),
  );
  if (digest.length !== expected.length) return false;
  let diff = 0;
  for (let i = 0; i < digest.length; i++) diff |= digest[i] ^ expected[i];
  return diff === 0;
}

// --- JWT (HS256) ---

const keyCache = new Map();

async function hmacKey(secret) {
  let key = keyCache.get(secret);
  if (!key) {
    key = await crypto.subtle.importKey(
      'raw',
      textEncoder.encode(secret),
      { name: 'HMAC', hash: 'SHA-256' },
      false,
      ['sign', 'verify'],
    );
    keyCache.set(secret, key);
  }
  return key;
}

function b64UrlJson(obj) {
  return toB64Url(textEncoder.encode(JSON.stringify(obj)));
}

export async function signToken({ secret, userId, ttlSeconds }) {
  const now = Math.floor(Date.now() / 1000);
  const header = b64UrlJson({ alg: 'HS256', typ: 'JWT' });
  const payload = b64UrlJson({
    sub: userId,
    // Random id so two logins in the same second mint distinct tokens
    // (sessions.token is the primary key).
    jti: crypto.randomUUID(),
    iat: now,
    exp: now + ttlSeconds,
  });
  const data = `${header}.${payload}`;
  const sig = new Uint8Array(
    await crypto.subtle.sign(
      'HMAC',
      await hmacKey(secret),
      textEncoder.encode(data),
    ),
  );
  return `${data}.${toB64Url(sig)}`;
}

// Returns the payload on success, null on any failure (bad shape, bad
// signature, expired). Revocation (logout) is checked against D1 by callers.
export async function verifyTokenSignature(secret, token) {
  if (typeof token !== 'string') return null;
  const parts = token.split('.');
  if (parts.length !== 3) return null;
  const [headerB64, payloadB64, sigB64] = parts;
  let payload;
  try {
    payload = JSON.parse(new TextDecoder().decode(fromB64Url(payloadB64)));
  } catch {
    return null;
  }
  // `JSON.parse` accepts `null`, so a crafted token whose payload segment
  // is `null` must be rejected here -- not crash on `payload.exp` below
  // (which turned an unauthenticated request into a 500 + error log).
  if (!payload || typeof payload !== 'object') return null;
  if (typeof payload.exp !== 'number' || typeof payload.sub !== 'string') {
    return null;
  }
  if (payload.exp * 1000 <= Date.now()) return null;
  let sig;
  try {
    sig = fromB64Url(sigB64);
  } catch {
    return null;
  }
  const ok = await crypto.subtle.verify(
    'HMAC',
    await hmacKey(secret),
    sig,
    textEncoder.encode(`${headerB64}.${payloadB64}`),
  );
  if (!ok) return null;
  void headerB64;
  return payload;
}

// --- Request helpers ---

export function getRequestToken(req) {
  // Mirrors upstream validateSession's header path: X-ACTUAL-TOKEN.
  // (JSON-body `token` values are extracted by callers -- see extractToken
  // in worker.js -- this function never reads a parsed body.)
  return req.headers.get('x-actual-token');
}

// Session check: valid JWT signature + unexpired + live D1 session row for
// a user that is still enabled. Returns { user_id } or null.
export async function getSession(db, secret, token) {
  const payload = await verifyTokenSignature(secret, token);
  if (!payload) return null;
  const row = await db
    .prepare(
      `SELECT sessions.token, sessions.expires_at, sessions.user_id
       FROM sessions JOIN users ON users.id = sessions.user_id
       WHERE sessions.token = ? AND users.enabled = 1`,
    )
    .bind(token)
    .first();
  if (!row) return null;
  if (row.expires_at !== -1 && row.expires_at * 1000 <= Date.now()) return null;
  return { user_id: row.user_id };
}

// --- Login rate limiting (upstream: 5 attempts / 15 min, successes reset) ---

const attempts = new Map(); // key -> { count, resetAt }
const WINDOW_MS = 15 * 60 * 1000;
const MAX_ATTEMPTS = 5;
// Cap distinct keys so invalid-login traffic from many IPs cannot grow the
// map without bound (isolate memory). When full, sweep expired entries,
// then evict the oldest key (Maps iterate in insertion order).
const MAX_RATE_LIMIT_KEYS = 2000;

function pruneRateLimits(now) {
  for (const [key, entry] of attempts) {
    if (entry.resetAt <= now) attempts.delete(key);
  }
}

function setRateLimit(key, entry) {
  if (!attempts.has(key) && attempts.size >= MAX_RATE_LIMIT_KEYS) {
    pruneRateLimits(Date.now());
    if (attempts.size >= MAX_RATE_LIMIT_KEYS) {
      attempts.delete(attempts.keys().next().value);
    }
  }
  attempts.set(key, entry);
}

// Atomically checks the attempt budget AND consumes one slot, with no await
// in between: concurrent requests from one IP cannot all slip past the
// limit before their async login work starts. Returns false when over the
// limit (nothing consumed); call recordAuthSuccess after a successful login
// to reset the key (upstream: successes reset the counter).
export function consumeRateLimit(key) {
  const now = Date.now();
  let entry = attempts.get(key);
  if (entry && entry.resetAt <= now) {
    attempts.delete(key);
    entry = undefined;
  }
  if (entry && entry.count >= MAX_ATTEMPTS) return false;
  if (entry) {
    entry.count += 1;
  } else {
    setRateLimit(key, { count: 1, resetAt: now + WINDOW_MS });
  }
  return true;
}

export function recordAuthSuccess(key) {
  attempts.delete(key);
}

export function resetRateLimits() {
  attempts.clear();
}

export function tooManyRequests() {
  return new Response(
    JSON.stringify({ status: 'error', reason: 'too-many-requests' }),
    {
      status: 429,
      headers: { 'Content-Type': 'application/json' },
    },
  );
}
