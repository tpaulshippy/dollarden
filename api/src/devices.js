// Ed25519 device enrollment + self-revocation (open enroll, signed revoke).
// Response shapes mirror worker.js ok()/err() so the v2 routes blend in.

import { authenticateDevice } from './deviceAuth.js';
import { decodeB64Strict, UUID_V4_RE } from './e2e.js';

const MAX_JSON_BYTES = 1024 * 1024;

function json(data, status = 200) {
  return new Response(JSON.stringify(data), {
    status,
    headers: { 'Content-Type': 'application/json' },
  });
}

const ok = data => json({ status: 'ok', data });
const err = (reason, status = 400) =>
  json({ status: 'error', reason }, status);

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

// POST /v2/devices (open): {deviceId UUIDv4, publicKey b64-32B,
// displayName? <=64} -> 201 first / 200 idempotent same-key / 409
// different-key / 410 revoked / 400 invalid.
export async function enrollDevice(req, env) {
  const { body, invalid } = await readJsonObject(req);
  if (invalid) return err('invalid-payload');
  const { deviceId, publicKey, displayName = '' } = body;
  if (typeof deviceId !== 'string' || !UUID_V4_RE.test(deviceId)) {
    return err('invalid-payload');
  }
  const pub = decodeB64Strict(publicKey);
  if (!pub || pub.length !== 32) return err('invalid-payload');
  if (typeof displayName !== 'string' || displayName.length > 64) {
    return err('invalid-payload');
  }

  let existing = await env.DB.prepare(
    'SELECT device_id, public_key, revoked_at FROM devices WHERE device_id = ?',
  )
    .bind(deviceId)
    .first();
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
      return json({ status: 'ok', data: { deviceId } }, 201);
    }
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
      return json({ status: 'ok', data: { deviceId } }, 201);
    }
  }
  if (existing.revoked_at !== null) return err('device-revoked', 410);
  if (existing.public_key !== publicKey) return err('device-key-mismatch', 409);
  return ok({ deviceId });
}

// POST /v2/devices/:id/revoke (signed): 404 unknown -> 401 bad sig ->
// 403 signer != target -> 200. The target lookup runs before auth so
// unknown ids 404 without a signature oracle.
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
