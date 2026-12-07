// Ed25519 device enrollment bound to households via server invite codes,
// plus signed self-revocation and invite minting.
// Response shapes mirror worker.js ok()/err() so the v2 routes blend in.
//
// Threat model (see api/README.md "Blind E2E sync"): enrollment used to be
// open and PUTs were gated only by "any enrolled device", so any enrolled
// device that learned a 64-hex household hash could write that household.
// Devices are now bound to exactly one household at enrollment time
// (device_households.household_hash, migration 0004 -- logically
// devices.household_hash), and PUT rejects a signed device whose binding
// != the :hash path param (403 household-mismatch). DELETE is gone (410),
// so it needs no binding check.
//
// Enrollment rules (POST /v2/devices {deviceId, publicKey, displayName?,
// householdHash, inviteCode?}):
//   new device, household empty (no active bound device) -> bind openly, 201
//     (first claim; there is no one to mint an invite yet).
//   new device, household occupied -> valid invite required: missing -> 403
//     invite-required; unknown/used/expired/wrong-household -> 403
//     invite-invalid. Invite is consumed single-use on success, 201.
//   known deviceId, same key, same household -> 200 (idempotent rejoin; the
//     "same deviceId rejoins today" story needs no invite).
//   known deviceId, same key, legacy unbound (enrolled pre-0004) -> treated
//     like a new join for the target household (invite iff occupied), 200.
//   known deviceId, same key, different household -> household switch: valid
//     invite for the NEW household required (else 403 invite-required /
//     invite-invalid), binding is rebound, 200.
//   revoked -> 410, key mismatch -> 409 (both before any household logic).

import { consumeRateLimit, tooManyRequests } from './auth.js';
import { authenticateDevice } from './deviceAuth.js';
import { decodeB64Strict, E2E_HASH_RE, UUID_V4_RE } from './e2e.js';

const MAX_JSON_BYTES = 1024 * 1024;

// Cap on live (unused, unexpired) invites per household: one bound device
// cannot inflate household_invites without bound. 20 leaves generous room
// for family fleets while keeping the table trivially small.
const MAX_ACTIVE_INVITES = 20;

// Server invite codes: 128-bit entropy, 32 lowercase hex chars, single-use,
// 24h expiry. Distinct from the client-side kc3 file-key invites (which wrap
// the ChaChaPoly file key); these authorize SERVER enrollment only and carry
// no key material.
export const INVITE_CODE_RE = /^[0-9a-f]{32}$/;
const INVITE_TTL_SECONDS = 86400;

function json(data, status = 200) {
  return new Response(JSON.stringify(data), {
    status,
    headers: { 'Content-Type': 'application/json' },
  });
}

const ok = data => json({ status: 'ok', data });
const err = (reason, status = 400) =>
  json({ status: 'error', reason }, status);

function clientIp(req) {
  return (
    req.headers.get('cf-connecting-ip') ||
    req.headers.get('x-forwarded-for')?.split(',')[0]?.trim() ||
    'unknown'
  );
}

async function readJsonObject(req) {
  let text;
  try {
    text = await req.text();
  } catch {
    return { invalid: true };
  }
  if (text.length > MAX_JSON_BYTES) return { invalid: true };
  if (!text) return { body: {} };
  try {
    const body = JSON.parse(text);
    if (!body || typeof body !== 'object' || Array.isArray(body)) {
      return { invalid: true };
    }
    return { body };
  } catch {
    return { invalid: true };
  }
}

function randomInviteCode() {
  const bytes = crypto.getRandomValues(new Uint8Array(16));
  let out = '';
  for (let i = 0; i < bytes.length; i++) {
    out += bytes[i].toString(16).padStart(2, '0');
  }
  return out;
}

// Logical devices.household_hash (physical table per the replay-everything
// deploy rule -- see 0004_household_binding.sql). Null when the device
// enrolled before 0004 and never re-enrolled.
export async function getBinding(db, deviceId) {
  const row = await db
    .prepare('SELECT household_hash FROM device_households WHERE device_id = ?')
    .bind(deviceId)
    .first();
  return row ? row.household_hash : null;
}

async function countActiveHouseholdDevices(db, householdHash) {
  const row = await db
    .prepare(
      `SELECT COUNT(*) AS n FROM device_households h
       JOIN devices d ON d.device_id = h.device_id
       WHERE h.household_hash = ? AND d.revoked_at IS NULL`,
    )
    .bind(householdHash)
    .first();
  return row?.n ?? 0;
}

async function bindDevice(db, deviceId, householdHash) {
  await db
    .prepare(
      `INSERT INTO device_households (device_id, household_hash, bound_at)
       VALUES (?, ?, unixepoch())
       ON CONFLICT (device_id) DO UPDATE SET
         household_hash = excluded.household_hash, bound_at = unixepoch()`,
    )
    .bind(deviceId, householdHash)
    .run();
}

// POST /v2/devices (household-bound): {deviceId UUIDv4, publicKey b64-32B,
// displayName? <=64, householdHash 64-hex, inviteCode? 32-hex} ->
// 201 bound / 200 idempotent-or-switched / 409 different-key / 410 revoked /
// 403 invite-required|invite-invalid / 400 invalid.
export async function enrollDevice(req, env) {
  // Open D1-writing endpoint like bootstrap/login: per-IP budget first, so
  // one caller cannot inflate devices/device_households without bound.
  if (!consumeRateLimit(`enroll:${clientIp(req)}`)) return tooManyRequests();
  const { body, invalid } = await readJsonObject(req);
  if (invalid) return err('invalid-payload');
  const {
    deviceId,
    publicKey,
    displayName = '',
    householdHash,
    inviteCode,
  } = body;
  if (typeof deviceId !== 'string' || !UUID_V4_RE.test(deviceId)) {
    return err('invalid-payload');
  }
  const pub = decodeB64Strict(publicKey);
  if (!pub || pub.length !== 32) return err('invalid-payload');
  if (typeof displayName !== 'string' || displayName.length > 64) {
    return err('invalid-payload');
  }
  if (typeof householdHash !== 'string' || !E2E_HASH_RE.test(householdHash)) {
    return err('invalid-payload');
  }
  if (
    inviteCode !== undefined &&
    (typeof inviteCode !== 'string' || !INVITE_CODE_RE.test(inviteCode))
  ) {
    return err('invalid-payload');
  }

  let existing = await env.DB.prepare(
    'SELECT device_id, public_key, revoked_at FROM devices WHERE device_id = ?',
  )
    .bind(deviceId)
    .first();
  let isNew = false;
  if (!existing) {
    // Atomic claim: concurrent enrolls of the same device each attempt the
    // INSERT, but only the first row wins -- SELECT-then-INSERT would race
    // and fault the loser on the PK. ON CONFLICT ... DO NOTHING turns the
    // loser into a 0-change write; re-read the winner's row below and apply
    // the usual 200/409/410 rules to it.
    const claimed = await env.DB.prepare(
      `INSERT INTO devices (device_id, public_key, display_name)
       VALUES (?, ?, ?) ON CONFLICT(device_id) DO NOTHING`,
    )
      .bind(deviceId, publicKey, displayName)
      .run();
    if ((claimed.meta?.changes ?? 0) === 1) {
      isNew = true;
    } else {
      // Lost the race (or the row appeared between our read and our write):
      // re-read the winner instead of dereferencing the stale null.
      existing = await env.DB.prepare(
        'SELECT device_id, public_key, revoked_at FROM devices WHERE device_id = ?',
      )
        .bind(deviceId)
        .first();
      if (!existing) {
        // Unreachable: there is no delete path, so a 0-change insert implies
        // a row exists. Retry once rather than misreporting.
        await env.DB.prepare(
          'INSERT INTO devices (device_id, public_key, display_name) VALUES (?, ?, ?)',
        )
          .bind(deviceId, publicKey, displayName)
          .run();
        isNew = true;
      }
    }
  }
  if (existing) {
    if (existing.revoked_at !== null) return err('device-revoked', 410);
    if (existing.public_key !== publicKey) {
      return err('device-key-mismatch', 409);
    }
  }

  const binding = await getBinding(env.DB, deviceId);
  if (binding === householdHash) {
    // Idempotent rejoin (same deviceId, same household): no invite needed.
    return json({ status: 'ok', data: { deviceId } }, isNew ? 201 : 200);
  }

  // New join, legacy bind, or household switch: the target household decides.
  // Empty (no active bound device) claims openly -- first device bootstraps
  // the household, and full-household recovery (all devices revoked/lost)
  // re-opens the claim. Occupied households require a single-use invite.
  const occupied = (await countActiveHouseholdDevices(env.DB, householdHash)) > 0;
  if (!occupied) {
    await bindDevice(env.DB, deviceId, householdHash);
    return json({ status: 'ok', data: { deviceId } }, isNew ? 201 : 200);
  }
  if (inviteCode === undefined) return err('invite-required', 403);
  // Fail closed, sequentially: consume first, bind only on success. The
  // single conditional UPDATE is atomic, so exactly one concurrent consumer
  // wins a raced code (losers get changes === 0 -> invite-invalid AND no
  // binding). This must NOT be a batch: D1 batch() runs statements
  // sequentially without rollback, so a batched unconditional bind would
  // write the binding even when the conditional consume matched nothing --
  // voiding the invite gate while reporting invite-invalid.
  const consumed = await env.DB.prepare(
    `UPDATE household_invites SET used_at = unixepoch(), used_by = ?
     WHERE code = ? AND household_hash = ?
       AND used_at IS NULL AND expires_at > unixepoch()`,
  )
    .bind(deviceId, inviteCode, householdHash)
    .run();
  if ((consumed.meta?.changes ?? 0) !== 1) return err('invite-invalid', 403);
  // A crash between consume and bind burns the invite without binding (fail
  // closed); the host mints another. The reverse order would be worse: a
  // crash between bind and consume would grant access on a still-live code.
  await bindDevice(env.DB, deviceId, householdHash);
  return json({ status: 'ok', data: { deviceId } }, isNew ? 201 : 200);
}

// POST /v2/sync/:hash/invites (signed): mint a single-use 24h invite code
// for :hash. The signer must be an active device bound to :hash (401 bad
// sig/revoked, 403 household-mismatch otherwise) -> 201 {code, expiresAt}
// (expiresAt is canonical millis ISO, like envelope updatedAt). Per-IP
// rate-limited and capped at MAX_ACTIVE_INVITES live codes per household.
export async function createInvite(req, env, hash) {
  if (!consumeRateLimit(`invite:${clientIp(req)}`)) return tooManyRequests();
  const auth = await authenticateDevice(req, env);
  if (!auth) return err('unauthorized', 401);
  if ((await getBinding(env.DB, auth.deviceId)) !== hash) {
    // Legacy unbound devices cannot mint: bind (re-enroll) first.
    return err('household-mismatch', 403);
  }
  const active = await env.DB.prepare(
    `SELECT COUNT(*) AS n FROM household_invites
     WHERE household_hash = ? AND used_at IS NULL AND expires_at > unixepoch()`,
  )
    .bind(hash)
    .first();
  if ((active?.n ?? 0) >= MAX_ACTIVE_INVITES) return tooManyRequests();
  for (let attempt = 0; attempt < 3; attempt++) {
    const code = randomInviteCode();
    const expiresAt = new Date(Date.now() + INVITE_TTL_SECONDS * 1000);
    const claimed = await env.DB.prepare(
      `INSERT INTO household_invites
         (code, household_hash, created_by, expires_at)
       VALUES (?, ?, ?, unixepoch() + ${INVITE_TTL_SECONDS})
       ON CONFLICT(code) DO NOTHING`,
    )
      .bind(code, hash, auth.deviceId)
      .run();
    if ((claimed.meta?.changes ?? 0) === 1) {
      return json(
        { status: 'ok', data: { code, expiresAt: expiresAt.toISOString() } },
        201,
      );
    }
  }
  return err('internal-error', 500);
}

// POST /v2/devices/:id/revoke (signed): 404 unknown -> 401 bad sig ->
// 403 signer != target -> 200. The target lookup runs before auth so
// unknown ids 404 without a signature oracle. Revocation keeps the
// household binding row (history/audit); a revoked device re-enrolling gets
// 410 even with a fresh invite -- recovery means a NEW deviceId. When the
// last active device of a household is revoked, the household claim
// re-opens (see enrollDevice).
export async function revokeDevice(req, env, targetId) {
  const target = await env.DB.prepare(
    'SELECT device_id, revoked_at FROM devices WHERE device_id = ?',
  )
    .bind(targetId)
    .first();
  if (!target) return err('device-not-found', 404);
  const auth = await authenticateDevice(req, env);
  if (!auth) return err('unauthorized', 401);
  if (auth.deviceId !== targetId) return err('forbidden', 403);
  if (target.revoked_at === null) {
    await env.DB.prepare(
      'UPDATE devices SET revoked_at = unixepoch() WHERE device_id = ?',
    )
      .bind(targetId)
      .run();
  }
  return ok({ revoked: true });
}
