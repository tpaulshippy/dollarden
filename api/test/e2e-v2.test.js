// Blind E2E sync (v2) + Ed25519 device enrollment tests.
// Covers: hash guard 400, enroll 201 -> 200 idempotent -> 409 conflict ->
// 410 revoked, PUT 401 unsigned -> 200 signed ({stored}), GET ?since
// filtering, LWW (older ignored, newer wins), DELETE wipe, batch cap 413,
// malformed envelope 400, revoke ordering (404 -> 401 -> 403 -> 200).
// Requests are signed in-test with node:crypto Ed25519 over the same
// deviceCanonicalString() the server verifies (keep-cooking pattern).

import assert from 'node:assert/strict';
import { generateKeyPairSync, sign as nodeSign } from 'node:crypto';
import { describe, it } from 'node:test';

import { deviceCanonicalString } from '../src/deviceAuth.js';
import { handleRequest } from '../src/worker.js';

import { makeEnv, url } from './helpers.js';

const HASH_A = 'ab'.repeat(32);
const HASH_BAD = 'not-a-hash';

function b64UrlToB64(s) {
  return s.replace(/-/g, '+').replace(/_/g, '/') + '='.repeat((4 - (s.length % 4)) % 4);
}

function makeDevice(displayName = 'test-phone') {
  const { publicKey, privateKey } = generateKeyPairSync('ed25519');
  const rawB64 = b64UrlToB64(publicKey.export({ format: 'jwk' }).x);
  return { deviceId: crypto.randomUUID(), publicKey: rawB64, privateKey, displayName };
}

async function signedRequest(env, method, path, device, bodyText = '') {
  const ts = String(Math.floor(Date.now() / 1000));
  const canonical = await deviceCanonicalString(
    method,
    path,
    ts,
    new TextEncoder().encode(bodyText),
  );
  const sig = nodeSign(null, Buffer.from(canonical, 'utf8'), device.privateKey).toString('base64');
  return handleRequest(
    new Request(url(path), {
      method,
      headers: {
        'Content-Type': 'application/json',
        'x-device-id': device.deviceId,
        'x-device-ts': ts,
        'x-device-sig': sig,
      },
      ...(bodyText ? { body: bodyText } : {}),
    }),
    env,
  );
}

function makeEnvelope(overrides = {}) {
  return {
    v: 1,
    alg: 'ChaChaPoly-256',
    kid: 'den-den-hh-v1:test',
    householdHash: HASH_A,
    id: crypto.randomUUID(),
    entity: 'outbox',
    updatedAt: '2026-01-01T00:00:00.000Z',
    deviceId: crypto.randomUUID(),
    deleted: false,
    nonce: Buffer.alloc(12, 7).toString('base64'),
    ciphertext: Buffer.alloc(32, 9).toString('base64'),
    ...overrides,
  };
}

async function enroll(env, device, extra = {}) {
  return handleRequest(
    new Request(url('/v2/devices'), {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        deviceId: device.deviceId,
        publicKey: device.publicKey,
        displayName: device.displayName,
        ...extra,
      }),
    }),
    env,
  );
}

describe('v2 blind E2E sync + device enrollment', () => {
  it('hash guard rejects non-64-hex before auth', async () => {
    const env = makeEnv();
    const get = await handleRequest(new Request(url('/v2/sync/' + HASH_BAD)), env);
    assert.equal(get.status, 400);
    const put = await handleRequest(
      new Request(url('/v2/sync/' + HASH_BAD), { method: 'PUT', body: '[]' }),
      env,
    );
    assert.equal(put.status, 400);
    const del = await handleRequest(
      new Request(url('/v2/sync/' + HASH_BAD), { method: 'DELETE' }),
      env,
    );
    assert.equal(del.status, 400);
  });

  it('since parsing rejects garbage', async () => {
    const env = makeEnv();
    const res = await handleRequest(
      new Request(url(`/v2/sync/${HASH_A}?since=not-a-date`)),
      env,
    );
    assert.equal(res.status, 400);
  });

  it('enroll 201 -> 200 idempotent -> 409 conflict -> 410 revoked', async () => {
    const env = makeEnv();
    const device = makeDevice();

    let res = await enroll(env, device);
    assert.equal(res.status, 201);
    assert.equal((await res.json()).data.deviceId, device.deviceId);

    res = await enroll(env, device);
    assert.equal(res.status, 200);

    const otherKey = makeDevice();
    res = await enroll(env, device, { publicKey: otherKey.publicKey });
    assert.equal(res.status, 409);

    // Self-revoke then re-enroll is rejected as revoked.
    res = await signedRequest(env, 'POST', `/v2/devices/${device.deviceId}/revoke`, device);
    assert.equal(res.status, 200);
    res = await enroll(env, device);
    assert.equal(res.status, 410);
  });

  it('enroll validates payload shape', async () => {
    const env = makeEnv();
    const device = makeDevice();
    assert.equal((await enroll(env, device, { deviceId: 'nope' })).status, 400);
    assert.equal((await enroll(env, device, { publicKey: '!!!' })).status, 400);
    assert.equal(
      (await enroll(env, device, { displayName: 'x'.repeat(65) })).status,
      400,
    );
  });

  it('revoke ordering: 404 unknown -> 401 bad sig -> 403 cross-device -> 200', async () => {
    const env = makeEnv();
    const a = makeDevice('a');
    const b = makeDevice('b');
    assert.equal((await enroll(env, a)).status, 201);
    assert.equal((await enroll(env, b)).status, 201);

    // Unknown target 404s even with a valid signature.
    const unknown = await signedRequest(
      env, 'POST', `/v2/devices/${crypto.randomUUID()}/revoke`, a,
    );
    assert.equal(unknown.status, 404);

    // Signature from another key claimed as the target -> 401.
    const forgedTs = String(Math.floor(Date.now() / 1000));
    const forgedPath = `/v2/devices/${a.deviceId}/revoke`;
    const forgedCanonical = await deviceCanonicalString(
      'POST', forgedPath, forgedTs, new Uint8Array(0),
    );
    const forgedSig = nodeSign(
      null, Buffer.from(forgedCanonical, 'utf8'), b.privateKey,
    ).toString('base64');
    const forged = await handleRequest(
      new Request(url(forgedPath), {
        method: 'POST',
        headers: {
          'x-device-id': a.deviceId,
          'x-device-ts': forgedTs,
          'x-device-sig': forgedSig,
        },
      }),
      env,
    );
    assert.equal(forged.status, 401);

    // Valid sig from another device -> 403.
    const crossBody = '';
    const ts = String(Math.floor(Date.now() / 1000));
    const canonical = await deviceCanonicalString(
      'POST', `/v2/devices/${a.deviceId}/revoke`, ts, new TextEncoder().encode(crossBody),
    );
    const crossSig = nodeSign(null, Buffer.from(canonical, 'utf8'), b.privateKey).toString('base64');
    const cross = await handleRequest(
      new Request(url(`/v2/devices/${a.deviceId}/revoke`), {
        method: 'POST',
        headers: {
          'x-device-id': b.deviceId,
          'x-device-ts': ts,
          'x-device-sig': crossSig,
        },
      }),
      env,
    );
    assert.equal(cross.status, 403);

    const self = await signedRequest(env, 'POST', `/v2/devices/${a.deviceId}/revoke`, a);
    assert.equal(self.status, 200);
  });

  it('PUT 401 unsigned -> 200 signed ({stored}); GET returns full envelopes', async () => {
    const env = makeEnv();
    const device = makeDevice();
    assert.equal((await enroll(env, device)).status, 201);

    const batch = [
      makeEnvelope({ updatedAt: '2026-01-01T00:00:00.000Z' }),
      makeEnvelope({ updatedAt: '2026-01-02T00:00:00.000Z' }),
    ];
    const bodyText = JSON.stringify(batch);

    const unsigned = await handleRequest(
      new Request(url(`/v2/sync/${HASH_A}`), {
        method: 'PUT',
        headers: { 'Content-Type': 'application/json' },
        body: bodyText,
      }),
      env,
    );
    assert.equal(unsigned.status, 401);

    const signed = await signedRequest(env, 'PUT', `/v2/sync/${HASH_A}`, device, bodyText);
    assert.equal(signed.status, 200);
    assert.deepEqual((await signed.json()).data.stored, batch.map(e => e.id));

    const get = await handleRequest(new Request(url(`/v2/sync/${HASH_A}`)), env);
    assert.equal(get.status, 200);
    const envelopes = (await get.json()).data;
    assert.equal(envelopes.length, 2);
    // Full envelope objects reconstructed from (header + nonce + ciphertext),
    // ordered by updatedAt.
    assert.deepEqual(envelopes.map(e => e.id), batch.map(e => e.id));
    assert.deepEqual(envelopes[0], batch[0]);
  });

  it('GET ?since filters to updatedAt > since', async () => {
    const env = makeEnv();
    const device = makeDevice();
    assert.equal((await enroll(env, device)).status, 201);
    const batch = [
      makeEnvelope({ updatedAt: '2026-01-01T00:00:00.000Z' }),
      makeEnvelope({ updatedAt: '2026-02-01T00:00:00.000Z' }),
      makeEnvelope({ updatedAt: '2026-03-01T00:00:00.000Z' }),
    ];
    const bodyText = JSON.stringify(batch);
    assert.equal(
      (await signedRequest(env, 'PUT', `/v2/sync/${HASH_A}`, device, bodyText)).status,
      200,
    );
    const res = await handleRequest(
      new Request(url(`/v2/sync/${HASH_A}?since=2026-01-15T00:00:00.000Z`)),
      env,
    );
    assert.equal(res.status, 200);
    assert.deepEqual(
      (await res.json()).data.map(e => e.id),
      [batch[1].id, batch[2].id],
    );
  });

  it('LWW: older write ignored, newer wins', async () => {
    const env = makeEnv();
    const device = makeDevice();
    assert.equal((await enroll(env, device)).status, 201);
    const id = crypto.randomUUID();
    const newer = makeEnvelope({ id, updatedAt: '2026-02-01T00:00:00.000Z' });
    const older = {
      ...makeEnvelope({ id, updatedAt: '2026-01-01T00:00:00.000Z' }),
      ciphertext: Buffer.alloc(32, 1).toString('base64'),
    };
    const newest = {
      ...makeEnvelope({ id, updatedAt: '2026-03-01T00:00:00.000Z' }),
      ciphertext: Buffer.alloc(32, 2).toString('base64'),
    };

    for (const env_ of [newer, older, newer, newest]) {
      const bodyText = JSON.stringify([env_]);
      const res = await signedRequest(env, 'PUT', `/v2/sync/${HASH_A}`, device, bodyText);
      assert.equal(res.status, 200);
    }
    const get = await handleRequest(new Request(url(`/v2/sync/${HASH_A}`)), env);
    const envelopes = (await get.json()).data;
    assert.equal(envelopes.length, 1);
    assert.equal(envelopes[0].updatedAt, '2026-03-01T00:00:00.000Z');
    assert.equal(envelopes[0].ciphertext, newest.ciphertext);
  });

  it('DELETE wipes the bucket', async () => {
    const env = makeEnv();
    const device = makeDevice();
    assert.equal((await enroll(env, device)).status, 201);
    const bodyText = JSON.stringify([makeEnvelope()]);
    assert.equal(
      (await signedRequest(env, 'PUT', `/v2/sync/${HASH_A}`, device, bodyText)).status,
      200,
    );
    assert.equal(
      (await handleRequest(new Request(url(`/v2/sync/${HASH_A}`)), env)).status,
      200,
    );
    const unsigned = await handleRequest(
      new Request(url(`/v2/sync/${HASH_A}`), { method: 'DELETE' }),
      env,
    );
    assert.equal(unsigned.status, 401);
    const del = await signedRequest(env, 'DELETE', `/v2/sync/${HASH_A}`, device);
    assert.equal(del.status, 200);
    assert.equal((await del.json()).data.wiped, 1);
    const after = await handleRequest(new Request(url(`/v2/sync/${HASH_A}`)), env);
    assert.deepEqual((await after.json()).data, []);
  });

  it('batch cap 413; malformed envelope and hash mismatch 400', async () => {
    const env = makeEnv();
    const device = makeDevice();
    assert.equal((await enroll(env, device)).status, 201);

    const big = Array.from({ length: 501 }, () => makeEnvelope());
    const bigText = JSON.stringify(big);
    assert.equal(
      (await signedRequest(env, 'PUT', `/v2/sync/${HASH_A}`, device, bigText)).status,
      413,
    );

    const badNonce = [makeEnvelope({ nonce: Buffer.alloc(5).toString('base64') })];
    const badText = JSON.stringify(badNonce);
    assert.equal(
      (await signedRequest(env, 'PUT', `/v2/sync/${HASH_A}`, device, badText)).status,
      400,
    );

    const mismatch = [makeEnvelope({ householdHash: 'cd'.repeat(32) })];
    const mismatchText = JSON.stringify(mismatch);
    assert.equal(
      (await signedRequest(env, 'PUT', `/v2/sync/${HASH_A}`, device, mismatchText)).status,
      400,
    );

    const nonArray = await signedRequest(env, 'PUT', `/v2/sync/${HASH_A}`, device, '{"v":1}');
    assert.equal(nonArray.status, 400);

    // Nothing from the rejected batches was stored.
    const get = await handleRequest(new Request(url(`/v2/sync/${HASH_A}`)), env);
    assert.deepEqual((await get.json()).data, []);
  });

  it('revoked device signatures stop verifying; /api prefix matches', async () => {
    const env = makeEnv();
    const device = makeDevice();
    assert.equal((await enroll(env, device)).status, 201);
    assert.equal(
      (await signedRequest(env, 'POST', `/v2/devices/${device.deviceId}/revoke`, device)).status,
      200,
    );
    const bodyText = JSON.stringify([makeEnvelope()]);
    assert.equal(
      (await signedRequest(env, 'PUT', `/v2/sync/${HASH_A}`, device, bodyText)).status,
      401,
    );
    const prefixed = await handleRequest(new Request(url(`/api/v2/sync/${HASH_A}`)), env);
    assert.equal(prefixed.status, 200);
    assert.deepEqual((await prefixed.json()).data, []);
  });
});
