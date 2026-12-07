// Blind E2E sync (v2) + Ed25519 device enrollment tests.
// Covers: hash guard 400, enroll 201 -> 200 idempotent -> 409 conflict ->
// 410 revoked, PUT 401 unsigned -> 200 signed ({stored}), GET ?since
// filtering + ?afterSeq/?limit pagination ({envelopes, lastSeq, hasMore}),
// LWW (older ignored, newer wins, stale writes unstored), canonical
// updatedAt enforcement (offset/no-millis/far-future/pre-2000 rejected),
// millis skew accept/reject, same-ts and future-ts replay 401, DELETE gone
// 410 (no one-call wipe; tombstone via PUT), batch cap 413,
// oversized body 413, malformed envelope 400, revoke ordering
// (404 -> 401 -> 403 -> 200).
// Requests are signed in-test with node:crypto Ed25519 over the same
// deviceCanonicalString() the server verifies (keep-cooking pattern).

import assert from 'node:assert/strict';
import { generateKeyPairSync, sign as nodeSign } from 'node:crypto';
import { beforeEach, describe, it } from 'node:test';

import { resetRateLimits } from '../src/auth.js';

import { deviceCanonicalString } from '../src/deviceAuth.js';
import { handleRequest } from '../src/worker.js';

import { makeEnv, url } from './helpers.js';

const HASH_A = 'ab'.repeat(32);
const HASH_B = 'cd'.repeat(32);
const HASH_BAD = 'not-a-hash';

function b64UrlToB64(s) {
  return s.replace(/-/g, '+').replace(/_/g, '/') + '='.repeat((4 - (s.length % 4)) % 4);
}

function makeDevice(displayName = 'test-phone') {
  const { publicKey, privateKey } = generateKeyPairSync('ed25519');
  const rawB64 = b64UrlToB64(publicKey.export({ format: 'jwk' }).x);
  return { deviceId: crypto.randomUUID(), publicKey: rawB64, privateKey, displayName };
}

// Device timestamps are UNIX MILLIS. Monotonic per device: two test requests
// issued within the same millisecond must still present strictly increasing
// ts values or the replay guard (correctly) 401s the second one.
const lastTsByDevice = new Map();
function nextTs(device) {
  const now = Date.now();
  const last = lastTsByDevice.get(device.deviceId) ?? 0;
  const ts = Math.max(now, last + 1);
  lastTsByDevice.set(device.deviceId, ts);
  return String(ts);
}

async function signedRequest(env, method, path, device, bodyText = '') {
  const ts = nextTs(device);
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

// Sign with an explicit ts (skew/replay tests). Records the ts so later
// auto-signed requests for the device stay strictly above it.
async function signedRequestWithTs(env, method, path, device, ts, bodyText = '') {
  lastTsByDevice.set(device.deviceId, Math.max(lastTsByDevice.get(device.deviceId) ?? 0, Number(ts)));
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
        householdHash: HASH_A,
        ...extra,
      }),
    }),
    env,
  );
}

beforeEach(() => {
  resetRateLimits();
});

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
    // Separate household: cross-device revoke is about signer != target,
    // not shared membership.
    assert.equal((await enroll(env, b, { householdHash: HASH_B })).status, 201);

    // Unknown target 404s even with a valid signature.
    const unknown = await signedRequest(
      env, 'POST', `/v2/devices/${crypto.randomUUID()}/revoke`, a,
    );
    assert.equal(unknown.status, 404);

    // Signature from another key claimed as the target -> 401.
    const forgedTs = nextTs(a);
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
    const ts = nextTs(b);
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

  it('device timestamps are unix millis: skew accept/reject', async () => {
    const env = makeEnv();
    const putOne = (device, ts) =>
      signedRequestWithTs(
        env, 'PUT', `/v2/sync/${HASH_A}`, device, ts, JSON.stringify([makeEnvelope()]),
      );

    // Far past / far future (well beyond the 300s window -- a 100s margin
    // so test/server clock elapsed time can never flip the boundary) ...
    // All three devices share HASH_A, so the 2nd/3rd join via invites minted
    // by the first (households are invite-gated once occupied).
    const pastDevice = makeDevice();
    assert.equal((await enroll(env, pastDevice)).status, 201);
    async function inviteJoin(device) {
      const minted = await signedRequest(env, 'POST', `/v2/sync/${HASH_A}/invites`, pastDevice);
      assert.equal(minted.status, 201);
      const { code } = (await minted.json()).data;
      const res = await enroll(env, device, { inviteCode: code });
      assert.equal(res.status, 201);
    }
    assert.equal((await putOne(pastDevice, String(Date.now() - 400_000))).status, 401);
    const futureDevice = makeDevice();
    await inviteJoin(futureDevice);
    assert.equal((await putOne(futureDevice, String(Date.now() + 400_000))).status, 401);
    // ... as is the legacy seconds form (10 digits: ~1e9, far outside the
    // millis window around ~1.7e12).
    const secondsDevice = makeDevice();
    await inviteJoin(secondsDevice);
    assert.equal(
      (await putOne(secondsDevice, String(Math.floor(Date.now() / 1000)))).status,
      401,
    );
    // Rejections advance nothing: a fresh millis ts still verifies.
    const fresh = await signedRequest(
      env, 'PUT', `/v2/sync/${HASH_A}`, pastDevice, JSON.stringify([makeEnvelope()]),
    );
    assert.equal(fresh.status, 200);
  });

  it('fast device clock advances the high-water mark (no cap, no replay)', async () => {
    const env = makeEnv();
    const device = makeDevice();
    assert.equal((await enroll(env, device)).status, 201);

    // ts up to +5min is within the skew window: accepted ...
    const skew = 240_000; // 4min: inside the 5min window with margin for elapsed time
    const futureTs = String(Date.now() + skew);
    const firstBody = JSON.stringify([makeEnvelope()]);
    const first = await signedRequestWithTs(
      env, 'PUT', `/v2/sync/${HASH_A}`, device, futureTs, firstBody,
    );
    assert.equal(first.status, 200);

    // ... and the stored high-water mark IS the presented ts (uncapped), so
    // the exact same signed request cannot be replayed (Ed25519 is
    // deterministic, so re-signing identical bytes yields identical headers).
    const row = env.DB.prepare(
      'SELECT last_seen_ts FROM devices WHERE device_id = ?',
    ).bind(device.deviceId).first();
    assert.equal(row.last_seen_ts, Number(futureTs));

    const identicalReplay = await signedRequestWithTs(
      env, 'PUT', `/v2/sync/${HASH_A}`, device, futureTs, firstBody,
    );
    assert.equal(identicalReplay.status, 401);

    // A different body reusing the consumed ts 401s too (ts guard, not sig).
    const replay = await signedRequestWithTs(
      env, 'PUT', `/v2/sync/${HASH_A}`, device, futureTs, JSON.stringify([makeEnvelope()]),
    );
    assert.equal(replay.status, 401);

    // After the clock corrects backward, a fresh true-time ts falls below the
    // stored future mark and 401s (stranded at most the skew window until the
    // clock passes the mark). The client retries with a fresh increasing ts.
    // Unconditional: futureTs is now+240s, so a present-millis ts is below it
    // (assert the precondition so a clock jump can never silently vacate this).
    const correctedTs = String(Date.now());
    assert.ok(Number(correctedTs) <= row.last_seen_ts);
    const corrected = await signedRequestWithTs(
      env, 'PUT', `/v2/sync/${HASH_A}`, device,
      correctedTs, JSON.stringify([makeEnvelope()]),
    );
    assert.equal(corrected.status, 401);
  });

  it('same-ts replay: second write gets 401, fresh ts succeeds', async () => {
    const env = makeEnv();
    const device = makeDevice();
    assert.equal((await enroll(env, device)).status, 201);
    const ts = String(Date.now());
    const first = await signedRequestWithTs(
      env, 'PUT', `/v2/sync/${HASH_A}`, device, ts, JSON.stringify([makeEnvelope()]),
    );
    assert.equal(first.status, 200);
    // Identical ts, different body, valid signature -- still a replay.
    const replay = await signedRequestWithTs(
      env, 'PUT', `/v2/sync/${HASH_A}`, device, ts, JSON.stringify([makeEnvelope()]),
    );
    assert.equal(replay.status, 401);
    // Fresh ts works again.
    const retry = await signedRequest(
      env, 'PUT', `/v2/sync/${HASH_A}`, device, JSON.stringify([makeEnvelope()]),
    );
    assert.equal(retry.status, 200);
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
    const page = await get.json();
    const envelopes = page.data.envelopes;
    assert.equal(envelopes.length, 2);
    // Full envelope objects reconstructed from (header + nonce + ciphertext),
    // ordered by rowid; lastSeq is the max rowid, hasMore false under limit.
    assert.deepEqual(envelopes.map(e => e.id), batch.map(e => e.id));
    assert.deepEqual(envelopes[0], batch[0]);
    assert.ok(page.data.lastSeq > 0);
    assert.equal(page.data.hasMore, false);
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
      (await res.json()).data.envelopes.map(e => e.id),
      [batch[1].id, batch[2].id],
    );
  });

  it('GET ?afterSeq paginates by rowid with lastSeq/hasMore/limit', async () => {
    const env = makeEnv();
    const device = makeDevice();
    assert.equal((await enroll(env, device)).status, 201);
    const batch = [
      makeEnvelope({ updatedAt: '2026-01-01T00:00:00.000Z' }),
      makeEnvelope({ updatedAt: '2026-02-01T00:00:00.000Z' }),
      makeEnvelope({ updatedAt: '2026-03-01T00:00:00.000Z' }),
    ];
    assert.equal(
      (await signedRequest(env, 'PUT', `/v2/sync/${HASH_A}`, device, JSON.stringify(batch))).status,
      200,
    );

    const firstPage = await (
      await handleRequest(new Request(url(`/v2/sync/${HASH_A}?limit=1`)), env)
    ).json();
    assert.equal(firstPage.data.envelopes.length, 1);
    assert.equal(firstPage.data.envelopes[0].id, batch[0].id);
    assert.equal(firstPage.data.hasMore, true);
    const seq1 = firstPage.data.lastSeq;
    assert.ok(seq1 > 0);

    const rest = await (
      await handleRequest(new Request(url(`/v2/sync/${HASH_A}?afterSeq=${seq1}`)), env)
    ).json();
    assert.deepEqual(rest.data.envelopes.map(e => e.id), [batch[1].id, batch[2].id]);
    assert.equal(rest.data.hasMore, false);
    const seq3 = rest.data.lastSeq;
    assert.ok(seq3 > seq1);

    // afterSeq=0 returns everything; past-the-end preserves the cursor.
    const all = await (
      await handleRequest(new Request(url(`/v2/sync/${HASH_A}?afterSeq=0`)), env)
    ).json();
    assert.deepEqual(all.data.envelopes.map(e => e.id), batch.map(e => e.id));
    assert.equal(all.data.lastSeq, seq3);
    const empty = await (
      await handleRequest(new Request(url(`/v2/sync/${HASH_A}?afterSeq=${seq3}`)), env)
    ).json();
    assert.deepEqual(empty.data.envelopes, []);
    assert.equal(empty.data.lastSeq, seq3);
    assert.equal(empty.data.hasMore, false);

    // Cap: limit above 1000 is clamped, not rejected; garbage is 400.
    const capped = await handleRequest(
      new Request(url(`/v2/sync/${HASH_A}?limit=2000`)),
      env,
    );
    assert.equal(capped.status, 200);
    assert.equal((await capped.json()).data.envelopes.length, 3);
    assert.equal(
      (await handleRequest(new Request(url(`/v2/sync/${HASH_A}?limit=0`)), env)).status,
      400,
    );
    assert.equal(
      (await handleRequest(new Request(url(`/v2/sync/${HASH_A}?limit=abc`)), env)).status,
      400,
    );
    assert.equal(
      (await handleRequest(new Request(url(`/v2/sync/${HASH_A}?afterSeq=-1`)), env)).status,
      400,
    );
    assert.equal(
      (await handleRequest(new Request(url(`/v2/sync/${HASH_A}?afterSeq=abc`)), env)).status,
      400,
    );
  });

  it('GET past-the-end preserves the requested afterSeq cursor', async () => {
    const env = makeEnv();
    const device = makeDevice();
    assert.equal((await enroll(env, device)).status, 201);
    const batch = [
      makeEnvelope({ updatedAt: '2026-01-01T00:00:00.000Z' }),
      makeEnvelope({ updatedAt: '2026-02-01T00:00:00.000Z' }),
    ];
    assert.equal(
      (await signedRequest(env, 'PUT', `/v2/sync/${HASH_A}`, device, JSON.stringify(batch))).status,
      200,
    );

    const page = await (
      await handleRequest(new Request(url(`/v2/sync/${HASH_A}`)), env)
    ).json();
    assert.equal(page.data.envelopes.length, 2);
    const lastSeq = page.data.lastSeq;
    assert.ok(lastSeq > 0);

    // Past the end: empty page, but lastSeq echoes the requested cursor
    // (not 0) so iOS keeps its position instead of re-downloading.
    const pastEnd = lastSeq + 50;
    const empty = await (
      await handleRequest(new Request(url(`/v2/sync/${HASH_A}?afterSeq=${pastEnd}`)), env)
    ).json();
    assert.deepEqual(empty.data.envelopes, []);
    assert.equal(empty.data.lastSeq, pastEnd);
    assert.equal(empty.data.hasMore, false);
  });

  it('updatedAt must be canonical millis form, bounded past and future', async () => {
    const env = makeEnv();
    const device = makeDevice();
    assert.equal((await enroll(env, device)).status, 201);
    const putOne = env_ =>
      signedRequest(env, 'PUT', `/v2/sync/${HASH_A}`, device, JSON.stringify([env_]));

    // Offset form (+00:00 instead of Z) and missing-millis form rejected.
    assert.equal((await putOne(makeEnvelope({ updatedAt: '2026-01-01T00:00:00+00:00' }))).status, 400);
    assert.equal((await putOne(makeEnvelope({ updatedAt: '2026-01-01T00:00:00Z' }))).status, 400);
    // Rollover calendar date (Feb 30) rejected via round-trip check.
    assert.equal((await putOne(makeEnvelope({ updatedAt: '2026-02-30T00:00:00.000Z' }))).status, 400);
    // Pre-2000 rejected.
    assert.equal((await putOne(makeEnvelope({ updatedAt: '1999-12-31T23:59:59.999Z' }))).status, 400);
    // Far-future (beyond now + 1h) rejected.
    const farFuture = new Date(Date.now() + 3_700_000).toISOString();
    assert.equal((await putOne(makeEnvelope({ updatedAt: farFuture }))).status, 400);
    // Canonical millis form accepted.
    const good = makeEnvelope({ updatedAt: '2026-06-15T12:34:56.789Z' });
    const res = await putOne(good);
    assert.equal(res.status, 200);
    assert.deepEqual((await res.json()).data.stored, [good.id]);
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
    const envelopes = (await get.json()).data.envelopes;
    assert.equal(envelopes.length, 1);
    assert.equal(envelopes[0].updatedAt, '2026-03-01T00:00:00.000Z');
    assert.equal(envelopes[0].ciphertext, newest.ciphertext);
  });

  it('stale write loses under the concurrency guard (unstored, newer kept)', async () => {
    const env = makeEnv();
    const device = makeDevice();
    assert.equal((await enroll(env, device)).status, 201);
    const id = crypto.randomUUID();
    const newer = makeEnvelope({ id, updatedAt: '2026-02-01T00:00:00.000Z' });
    const older = {
      ...makeEnvelope({ id, updatedAt: '2026-01-01T00:00:00.000Z' }),
      ciphertext: Buffer.alloc(32, 1).toString('base64'),
    };

    const first = await signedRequest(env, 'PUT', `/v2/sync/${HASH_A}`, device, JSON.stringify([newer]));
    assert.equal(first.status, 200);
    assert.deepEqual((await first.json()).data.stored, [id]);

    // Guard-blocked (excluded.updatedAt < stored): 200 overall, id NOT stored.
    const stale = await signedRequest(env, 'PUT', `/v2/sync/${HASH_A}`, device, JSON.stringify([older]));
    assert.equal(stale.status, 200);
    assert.deepEqual((await stale.json()).data.stored, []);

    // Equal-timestamp retry is idempotent: still acks its id.
    const retry = await signedRequest(env, 'PUT', `/v2/sync/${HASH_A}`, device, JSON.stringify([newer]));
    assert.equal(retry.status, 200);
    assert.deepEqual((await retry.json()).data.stored, [id]);

    const get = await handleRequest(new Request(url(`/v2/sync/${HASH_A}`)), env);
    const envelopes = (await get.json()).data.envelopes;
    assert.equal(envelopes.length, 1);
    assert.equal(envelopes[0].updatedAt, newer.updatedAt);
    assert.equal(envelopes[0].ciphertext, newer.ciphertext);
  });

  it('PUT update mints a fresh rowid so afterSeq refetches it', async () => {
    const env = makeEnv();
    const device = makeDevice();
    assert.equal((await enroll(env, device)).status, 201);
    const id = crypto.randomUUID();
    const first = makeEnvelope({ id, updatedAt: '2026-01-01T00:00:00.000Z' });
    assert.equal(
      (await signedRequest(env, 'PUT', `/v2/sync/${HASH_A}`, device, JSON.stringify([first]))).status,
      200,
    );
    const page1 = await (
      await handleRequest(new Request(url(`/v2/sync/${HASH_A}?afterSeq=0`)), env)
    ).json();
    assert.equal(page1.data.envelopes.length, 1);
    const seq1 = page1.data.lastSeq;
    assert.ok(seq1 > 0);

    // Same id, newer timestamp, new bytes: an in-place upsert would keep the
    // old rowid and hide past this cursor; the conditional replace mints a
    // fresh rowid so the update re-appears.
    const updated = {
      ...makeEnvelope({ id, updatedAt: '2026-02-01T00:00:00.000Z' }),
      ciphertext: Buffer.alloc(32, 3).toString('base64'),
    };
    assert.equal(
      (await signedRequest(env, 'PUT', `/v2/sync/${HASH_A}`, device, JSON.stringify([updated]))).status,
      200,
    );
    const page2 = await (
      await handleRequest(new Request(url(`/v2/sync/${HASH_A}?afterSeq=${seq1}`)), env)
    ).json();
    assert.equal(page2.data.envelopes.length, 1);
    assert.equal(page2.data.envelopes[0].id, id);
    assert.equal(page2.data.envelopes[0].ciphertext, updated.ciphertext);
    assert.ok(page2.data.lastSeq > seq1);

    // No duplicates on a full resync: one row per id.
    const all = await (
      await handleRequest(new Request(url(`/v2/sync/${HASH_A}?afterSeq=0`)), env)
    ).json();
    assert.deepEqual(all.data.envelopes.map(e => e.id), [id]);
  });

  it('DELETE is gone: no one-call bucket wipe (tombstone via PUT)', async () => {
    const env = makeEnv();
    const device = makeDevice();
    const other = makeDevice();
    assert.equal((await enroll(env, device)).status, 201);
    // Second device lives in another household: with household-bound
    // enrollment it joins there openly, and its signed cross-household
    // DELETE below proves the 410 holds for strangers too.
    assert.equal((await enroll(env, other, { householdHash: HASH_B })).status, 201);
    const bodyText = JSON.stringify([makeEnvelope()]);
    assert.equal(
      (await signedRequest(env, 'PUT', `/v2/sync/${HASH_A}`, device, bodyText)).status,
      200,
    );
    assert.equal(
      (await handleRequest(new Request(url(`/v2/sync/${HASH_A}`)), env)).status,
      200,
    );
    // Unsigned and signed DELETEs both fail closed without wiping: a
    // wipe authenticated only as "any enrolled device" let any enrolled
    // device (enrollment is open) wipe any household whose hash it knew.
    const unsigned = await handleRequest(
      new Request(url(`/v2/sync/${HASH_A}`), { method: 'DELETE' }),
      env,
    );
    assert.equal(unsigned.status, 410);
    const del = await signedRequest(env, 'DELETE', `/v2/sync/${HASH_A}`, device);
    assert.equal(del.status, 410);
    assert.equal((await del.json()).reason, 'gone-tombstone-via-put');
    const crossHousehold = await signedRequest(env, 'DELETE', `/v2/sync/${HASH_A}`, other);
    assert.equal(crossHousehold.status, 410);
    // Bucket intact: wipe via per-envelope tombstones (PUT deleted:true),
    // which the LWW guard scopes per id and keeps auditable.
    const after = await handleRequest(new Request(url(`/v2/sync/${HASH_A}`)), env);
    assert.equal((await after.json()).data.envelopes.length, 1);
  });

  it('tombstone via PUT: newer deleted:true wins, older loses (LWW)', async () => {
    const env = makeEnv();
    const device = makeDevice();
    assert.equal((await enroll(env, device)).status, 201);
    const id = crypto.randomUUID();
    const live = makeEnvelope({ id, updatedAt: '2026-01-01T00:00:00.000Z' });
    assert.equal(
      (await signedRequest(env, 'PUT', `/v2/sync/${HASH_A}`, device, JSON.stringify([live]))).status,
      200,
    );
    // Older-timestamp tombstone loses under LWW: envelope stays live.
    const staleTomb = { ...live, updatedAt: '2025-12-31T00:00:00.000Z', deleted: true };
    const stale = await signedRequest(env, 'PUT', `/v2/sync/${HASH_A}`, device, JSON.stringify([staleTomb]));
    assert.equal(stale.status, 200);
    assert.deepEqual((await stale.json()).data.stored, []);
    // Newer-timestamp tombstone wins: GET returns it with deleted:true.
    const tomb = { ...live, updatedAt: '2026-02-01T00:00:00.000Z', deleted: true };
    const res = await signedRequest(env, 'PUT', `/v2/sync/${HASH_A}`, device, JSON.stringify([tomb]));
    assert.equal(res.status, 200);
    assert.deepEqual((await res.json()).data.stored, [id]);
    const get = await handleRequest(new Request(url(`/v2/sync/${HASH_A}`)), env);
    const envelopes = (await get.json()).data.envelopes;
    assert.equal(envelopes.length, 1);
    assert.equal(envelopes[0].deleted, true);
  });

  it('oversized v2 body is 413 before auth reads it', async () => {
    const env = makeEnv();
    const device = makeDevice();
    assert.equal((await enroll(env, device)).status, 201);
    const big = 'x'.repeat(1_048_577);
    const res = await signedRequest(env, 'PUT', `/v2/sync/${HASH_A}`, device, big);
    assert.equal(res.status, 413);
    // DELETE is gone regardless of body size (no body is read).
    const del = await handleRequest(
      new Request(url(`/v2/sync/${HASH_A}`), {
        method: 'DELETE',
        headers: { 'content-length': String(1_048_577) },
      }),
      env,
    );
    assert.equal(del.status, 410);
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
    assert.deepEqual((await get.json()).data.envelopes, []);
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
    assert.deepEqual((await prefixed.json()).data.envelopes, []);
  });
});
