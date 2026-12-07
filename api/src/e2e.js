// Blind E2E envelope schema (Dollar Den budget v1, keep-cooking style).
// The server never decrypts: it validates routing shape only and stores the
// opaque (header, nonce, ciphertext) triple. kid/householdHash are derived
// client-side under domain "den-den-hh-v1"; the server only checks
// householdHash === :hash path param.
//
// Envelope JSON: {v:1, alg:"ChaChaPoly-256", kid, householdHash, id, entity:
// "outbox", updatedAt, deviceId, deleted, nonce (b64 12B), ciphertext
// (b64 >=16B)}. Batch cap 500. LWW per (household_hash, id) on updatedAt.

export const E2E_HASH_RE = /^[0-9a-f]{64}$/;

export const UUID_RE =
  /^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/;

export const UUID_V4_RE =
  /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

export const E2E_BATCH_CAP = 500;

function encodeB64(bytes) {
  let s = '';
  for (let i = 0; i < bytes.length; i++) s += String.fromCharCode(bytes[i]);
  return btoa(s);
}

// Strict standard-base64 decode: charset + padding shape + canonical
// re-encode check (rejects trailing-bit and non-canonical spellings).
// Returns the bytes, or null when invalid.
export function decodeB64Strict(s) {
  if (typeof s !== 'string' || s.length === 0 || s.length % 4 !== 0) {
    return null;
  }
  if (!/^[A-Za-z0-9+/]*={0,2}$/.test(s)) return null;
  const pad = s.endsWith('==') ? 2 : s.endsWith('=') ? 1 : 0;
  // Padding may only trail: `ab==` is fine, `ab=c` is not.
  if (pad > 0 && s.slice(0, s.length - pad).includes('=')) return null;
  let bin;
  try {
    bin = atob(s);
  } catch {
    return null;
  }
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  if (encodeB64(out) !== s) return null;
  return out;
}

// Decoded byte length of a strict std-b64 string, or -1 when invalid.
export function b64ByteLength(s) {
  const bytes = decodeB64Strict(s);
  return bytes ? bytes.length : -1;
}

function fail(message) {
  throw { status: 400, message };
}

// Canonical envelope timestamps: EXACT `YYYY-MM-DDTHH:mm:ss.sssZ` (regex +
// Date.parse validity + toISOString() round-trip equality, which also
// rejects rollover dates like Feb 30 and `+00:00`/missing-millis spellings).
// Bounded below at 2000-01-01 and above at now + 1h (far-future bound).
// iOS already sends this form.
const UPDATED_AT_RE = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$/;
const UPDATED_AT_MIN_MS = Date.UTC(2000, 0, 1);
const UPDATED_AT_FUTURE_SLOP_MS = 3_600_000;

function validateUpdatedAt(s) {
  if (typeof s !== 'string' || !UPDATED_AT_RE.test(s)) {
    fail('invalid-envelope');
  }
  const ms = Date.parse(s);
  if (Number.isNaN(ms)) fail('invalid-envelope');
  if (new Date(ms).toISOString() !== s) fail('invalid-envelope');
  if (ms < UPDATED_AT_MIN_MS) fail('invalid-envelope');
  if (ms > Date.now() + UPDATED_AT_FUTURE_SLOP_MS) fail('invalid-envelope');
}

// Throws {status:400} on any schema violation; returns the envelope as-is.
export function validateEnvelope(env) {
  if (!env || typeof env !== 'object' || Array.isArray(env)) {
    fail('invalid-envelope');
  }
  if (env.v !== 1) fail('invalid-envelope');
  if (env.alg !== 'ChaChaPoly-256') fail('invalid-envelope');
  if (typeof env.kid !== 'string' || env.kid.length < 1 || env.kid.length > 120) {
    fail('invalid-envelope');
  }
  if (typeof env.householdHash !== 'string' || !E2E_HASH_RE.test(env.householdHash)) {
    fail('invalid-envelope');
  }
  if (typeof env.id !== 'string' || !UUID_RE.test(env.id)) fail('invalid-envelope');
  if (env.entity !== 'outbox') fail('invalid-envelope');
  validateUpdatedAt(env.updatedAt);
  if (typeof env.deviceId !== 'string' || !UUID_RE.test(env.deviceId)) {
    fail('invalid-envelope');
  }
  if (typeof env.deleted !== 'boolean') fail('invalid-envelope');
  if (b64ByteLength(env.nonce) !== 12) fail('invalid-envelope');
  if (b64ByteLength(env.ciphertext) < 16) fail('invalid-envelope');
  return env;
}

// Validate a full PUT batch against the :hash path param before any write.
// Throws {status:400} (non-array, schema violation, hash mismatch) or
// {status:413} (over the 500-envelope cap). Returns the validated array.
export function validateE2EPushBatch(hash, raw) {
  if (!Array.isArray(raw)) throw { status: 400, message: 'invalid-payload' };
  if (raw.length > E2E_BATCH_CAP) {
    throw { status: 413, message: 'batch-too-large' };
  }
  for (const env of raw) {
    validateEnvelope(env);
    if (env.householdHash !== hash) throw { status: 400, message: 'hash-mismatch' };
  }
  return raw;
}
