// Ed25519 device authentication (WebCrypto only -- Workers and node>=22
// both expose SubtleCrypto Ed25519; no node:crypto fallback).
//
// Signed requests carry:
//   x-device-id  device UUID (D1 devices.device_id)
//   x-device-ts  unix seconds; |now - ts| <= 300 or the request is rejected
//   x-device-sig std-b64 Ed25519 signature over deviceCanonicalString()
//     METHOD\npath+query\nts\nhex(SHA256(body))
// path+query is the routed path (one leading /api segment stripped, same as
// the worker router) plus the query string, so /api/v2/... and /v2/...
// forms verify identically.

import { decodeB64Strict } from './e2e.js';

const textEncoder = new TextEncoder();

const SKEW_SECONDS = 300;

async function sha256Hex(bytes) {
  const digest = new Uint8Array(await crypto.subtle.digest('SHA-256', bytes));
  let out = '';
  for (let i = 0; i < digest.length; i++) {
    out += digest[i].toString(16).padStart(2, '0');
  }
  return out;
}

export async function deviceCanonicalString(
  method,
  pathAndQuery,
  ts,
  bodyBytes,
) {
  return `${method}\n${pathAndQuery}\n${ts}\n${await sha256Hex(bodyBytes)}`;
}

function routedPath(url) {
  let p = url.pathname.replace(/\/+$/, '') || '/';
  if (p === '/api' || p.startsWith('/api/')) p = p.slice(4) || '/';
  return p;
}

// Returns { deviceId, row } on success, null on any failure (missing
// headers, clock skew, unknown/revoked device, bad key, bad signature).
// Callers map null to 401 without distinguishing (no oracle).
export async function authenticateDevice(req, env) {
  const deviceId = req.headers.get('x-device-id');
  const ts = req.headers.get('x-device-ts');
  const sigB64 = req.headers.get('x-device-sig');
  if (!deviceId || !ts || !sigB64) return null;
  if (!/^[0-9]+$/.test(ts)) return null;
  const tsNum = Number(ts);
  if (!Number.isSafeInteger(tsNum)) return null;
  const now = Math.floor(Date.now() / 1000);
  if (Math.abs(now - tsNum) > SKEW_SECONDS) return null;

  const sig = decodeB64Strict(sigB64);
  if (!sig || sig.length !== 64) return null;

  const row = await env.DB.prepare(
    'SELECT device_id, public_key, revoked_at FROM devices WHERE device_id = ?',
  )
    .bind(deviceId)
    .first();
  if (!row || row.revoked_at !== null) return null;

  const pub = decodeB64Strict(row.public_key);
  if (!pub || pub.length !== 32) return null;
  let key;
  try {
    key = await crypto.subtle.importKey(
      'raw',
      pub,
      { name: 'Ed25519' },
      false,
      ['verify'],
    );
  } catch {
    return null;
  }

  const url = new URL(req.url);
  const pathAndQuery = routedPath(url) + url.search;
  // clone(): reading the body here must not consume it for the handler.
  const bodyBytes = new Uint8Array(await req.clone().arrayBuffer());
  const canonical = await deviceCanonicalString(
    req.method.toUpperCase(),
    pathAndQuery,
    ts,
    bodyBytes,
  );
  let ok = false;
  try {
    ok = await crypto.subtle.verify(
      { name: 'Ed25519' },
      key,
      sig,
      textEncoder.encode(canonical),
    );
  } catch {
    return null;
  }
  if (!ok) return null;
  return { deviceId, row };
}
