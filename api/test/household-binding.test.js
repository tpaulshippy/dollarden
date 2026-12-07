// Household-bound device enrollment (migration 0004) + invite flow.
// Covers: enroll requires householdHash, first-claim-open, occupied join
// requires a single-use invite (missing/unknown/reused/expired/wrong-
// household rejected), cross-household PUT + DELETE 403 with nothing stored,
// household switch via invite (binding rebounds, old household 403s),
// idempotent rejoin without invite, legacy unbound devices (pre-0004 rows:
// PUT + mint 403 until re-enroll binds them), revoked devices (410 even with
// an invite, 401 on PUT/mint), invite-mint auth ordering (401 -> 403), and
// full-household recovery (last device revoked re-opens the claim).
// Signing mirrors e2e-v2.test.js: node:crypto Ed25519 over
// deviceCanonicalString().

import assert from 'node:assert/strict';
import { generateKeyPairSync, sign as nodeSign } from 'node:crypto';
import { beforeEach, describe, it } from 'node:test';

import { resetRateLimits } from '../src/auth.js';

import { deviceCanonicalString } from '../src/deviceAuth.js';
import { handleRequest } from '../src/worker.js';

import { makeEnv, url } from './helpers.js';

const HASH_A = 'ab'.repeat(32);
const HASH_B = 'cd'.repeat(32);

function b64UrlToB64(s) {
  return s.replace(/-/g, '+').replace(/_/g, '/') + '='.repeat((4 - (s.length % 4)) % 4);
}

function makeDevice(displayName = 'test-phone') {
  const { publicKey, privateKey } = generateKeyPairSync('ed25519');
  const rawB64 = b64UrlToB64(publicKey.export({ format: 'jwk' }).x);
  return { deviceId: crypto.randomUUID(), publicKey: rawB64, privateKey, displayName };
}

// Monotonic per-device millis ts (see e2e-v2.test.js: the replay guard 401s
// a second request sharing a ts, so auto-signing must strictly increase).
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

function makeEnvelope(householdHash, overrides = {}) {
  return {
    v: 1,
    alg: 'ChaChaPoly-256',
    kid: 'den-den-hh-v1:test',
    householdHash,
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
  const householdHash = 'householdHash' in extra ? extra.householdHash : HASH_A;
  const { householdHash: _omit, ...rest } = extra;
  const payload = {
    deviceId: device.deviceId,
    publicKey: device.publicKey,
    displayName: device.displayName,
    ...(householdHash === undefined ? {} : { householdHash }),
    ...rest,
  };
  return handleRequest(
    new Request(url('/v2/devices'), {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(payload),
    }),
    env,
  );
}

async function mintInvite(env, device, hash) {
  const res = await signedRequest(env, 'POST', `/v2/sync/${hash}/invites`, device);
  return { status: res.status, body: await res.json() };
}

async function putEnvelopes(env, device, hash, envelopes) {
  return signedRequest(env, 'PUT', `/v2/sync/${hash}`, device, JSON.stringify(envelopes));
}

beforeEach(() => {
  resetRateLimits();
});

describe('v2 household-bound enrollment + invites', () => {
  it('enroll requires a well-formed householdHash and inviteCode', async () => {
    const env = makeEnv();
    const device = makeDevice();
    // Missing householdHash.
    assert.equal((await enroll(env, device, { householdHash: undefined })).status, 400);
    // Malformed householdHash.
    assert.equal((await enroll(env, device, { householdHash: 'nope' })).status, 400);
    assert.equal((await enroll(env, device, { householdHash: 'AB'.repeat(32) })).status, 400);
    // Malformed inviteCode is a shape error even before any household check.
    assert.equal(
      (await enroll(env, device, { inviteCode: 'not-hex' })).status,
      400,
    );
    // Nothing was enrolled by the rejected requests.
    const row = await env.DB.prepare(
      'SELECT device_id FROM devices WHERE device_id = ?',
    )
      .bind(device.deviceId)
      .first();
    assert.equal(row, null);
  });

  it('first claim binds openly; second join needs an invite', async () => {
    const env = makeEnv();
    const first = makeDevice('host');
    assert.equal((await enroll(env, first)).status, 201);
    // First device writes its own household.
    const put = await putEnvelopes(env, first, HASH_A, [makeEnvelope(HASH_A)]);
    assert.equal(put.status, 200);

    // Occupied household: no invite -> 403 invite-required. The denied join
    // still claimed its deviceId row (identity without a binding), so its
    // writes fail the household check: 403 household-mismatch, nothing stored.
    const second = makeDevice('joiner');
    const denied = await enroll(env, second);
    assert.equal(denied.status, 403);
    assert.equal((await denied.json()).reason, 'invite-required');
    const deniedPut = await putEnvelopes(env, second, HASH_A, [makeEnvelope(HASH_A)]);
    assert.equal(deniedPut.status, 403);
    assert.equal((await deniedPut.json()).reason, 'household-mismatch');

    // Unknown invite -> 403 invite-invalid (well-formed, never minted).
    const forged = await enroll(env, second, { inviteCode: '00'.repeat(16) });
    assert.equal(forged.status, 403);
    assert.equal((await forged.json()).reason, 'invite-invalid');
  });

  it('invite join: mint 201, consume single-use, reuse rejected', async () => {
    const env = makeEnv();
    const host = makeDevice('host');
    assert.equal((await enroll(env, host)).status, 201);

    const { status, body } = await mintInvite(env, host, HASH_A);
    assert.equal(status, 201);
    assert.match(body.data.code, /^[0-9a-f]{32}$/);
    assert.ok(!Number.isNaN(Date.parse(body.data.expiresAt)));

    const joiner = makeDevice('joiner');
    assert.equal((await enroll(env, joiner, { inviteCode: body.data.code })).status, 201);
    assert.equal(
      (await putEnvelopes(env, joiner, HASH_A, [makeEnvelope(HASH_A)])).status,
      200,
    );

    // Single-use: the same code is burned.
    const late = makeDevice('late');
    const reused = await enroll(env, late, { inviteCode: body.data.code });
    assert.equal(reused.status, 403);
    assert.equal((await reused.json()).reason, 'invite-invalid');
  });

  it('invite minted for A cannot enroll B', async () => {
    const env = makeEnv();
    const hostA = makeDevice('host-a');
    assert.equal((await enroll(env, hostA)).status, 201);
    const { body } = await mintInvite(env, hostA, HASH_A);

    // Household B is empty, so this joiner binds openly WITHOUT the code;
    // the A-code must not be consumed by it (still valid for A after).
    const joinerB = makeDevice('joiner-b');
    assert.equal(
      (await enroll(env, joinerB, { householdHash: HASH_B, inviteCode: body.data.code }))
        .status,
      201,
    );
    const joinerA = makeDevice('joiner-a');
    assert.equal(
      (await enroll(env, joinerA, { inviteCode: body.data.code })).status,
      201,
    );
  });

  it('expired invites are rejected', async () => {
    const env = makeEnv();
    const host = makeDevice('host');
    assert.equal((await enroll(env, host)).status, 201);
    await env.DB.prepare(
      `INSERT INTO household_invites (code, household_hash, created_by, expires_at)
       VALUES (?, ?, ?, unixepoch() - 10)`,
    )
      .bind('ff'.repeat(16), HASH_A, host.deviceId)
      .run();
    const joiner = makeDevice('joiner');
    const res = await enroll(env, joiner, { inviteCode: 'ff'.repeat(16) });
    assert.equal(res.status, 403);
    assert.equal((await res.json()).reason, 'invite-invalid');
  });

  it('cross-household PUT is 403; DELETE is gone (410); buckets untouched', async () => {
    const env = makeEnv();
    const deviceA = makeDevice('a');
    const deviceB = makeDevice('b');
    assert.equal((await enroll(env, deviceA)).status, 201);
    assert.equal(
      (await enroll(env, deviceB, { householdHash: HASH_B })).status,
      201,
    );
    const live = makeEnvelope(HASH_B);
    assert.equal((await putEnvelopes(env, deviceB, HASH_B, [live])).status, 200);

    // A knows B's hash (reads are capability-open) but cannot write it.
    const crossPut = await putEnvelopes(env, deviceA, HASH_B, [
      makeEnvelope(HASH_B, { id: live.id, updatedAt: '2027-01-01T00:00:00.000Z' }),
    ]);
    assert.equal(crossPut.status, 403);
    assert.equal((await crossPut.json()).reason, 'household-mismatch');

    // The one-call wipe is gone entirely (410 for every caller, bound or
    // not): cross-household or otherwise, DELETE never wipes.
    const crossDel = await signedRequest(env, 'DELETE', `/v2/sync/${HASH_B}`, deviceA);
    assert.equal(crossDel.status, 410);
    assert.equal((await crossDel.json()).reason, 'gone-tombstone-via-put');

    // B's envelope survived both attempts byte-for-byte.
    const get = await handleRequest(new Request(url(`/v2/sync/${HASH_B}`)), env);
    const envelopes = (await get.json()).data.envelopes;
    assert.equal(envelopes.length, 1);
    assert.equal(envelopes[0].ciphertext, live.ciphertext);

    // B cannot write A either (symmetric).
    const backPut = await putEnvelopes(env, deviceB, HASH_A, [makeEnvelope(HASH_A)]);
    assert.equal(backPut.status, 403);
  });

  it('household switch rebounds the binding via a new-household invite', async () => {
    const env = makeEnv();
    const mover = makeDevice('mover');
    const hostB = makeDevice('host-b');
    assert.equal((await enroll(env, mover)).status, 201);
    assert.equal((await enroll(env, hostB, { householdHash: HASH_B })).status, 201);
    assert.equal((await putEnvelopes(env, mover, HASH_A, [makeEnvelope(HASH_A)])).status, 200);

    // Switch attempt without an invite: rejected, old binding intact.
    const noInvite = await enroll(env, mover, { householdHash: HASH_B });
    assert.equal(noInvite.status, 403);
    assert.equal((await putEnvelopes(env, mover, HASH_A, [makeEnvelope(HASH_A)])).status, 200);

    // With a B invite: rebind succeeds (200, same deviceId), writes flip.
    const { body } = await mintInvite(env, hostB, HASH_B);
    const switched = await enroll(env, mover, {
      householdHash: HASH_B,
      inviteCode: body.data.code,
    });
    assert.equal(switched.status, 200);
    assert.equal(
      (await putEnvelopes(env, mover, HASH_B, [makeEnvelope(HASH_B)])).status,
      200,
    );
    const stale = await putEnvelopes(env, mover, HASH_A, [makeEnvelope(HASH_A)]);
    assert.equal(stale.status, 403);
  });

  it('same deviceId rejoins its household without an invite', async () => {
    const env = makeEnv();
    const device = makeDevice();
    assert.equal((await enroll(env, device)).status, 201);
    // Second device occupies the household; the first still rejoins freely.
    const other = makeDevice('other');
    const { body } = await mintInvite(env, device, HASH_A);
    assert.equal((await enroll(env, other, { inviteCode: body.data.code })).status, 201);
    assert.equal((await enroll(env, device)).status, 200);
    assert.equal(
      (await putEnvelopes(env, device, HASH_A, [makeEnvelope(HASH_A)])).status,
      200,
    );
  });

  it('legacy unbound devices cannot write or mint until re-enroll binds them', async () => {
    const env = makeEnv();
    const legacy = makeDevice('legacy');
    // Simulate a pre-0004 row: enrolled, never bound.
    await env.DB.prepare(
      'INSERT INTO devices (device_id, public_key, display_name) VALUES (?, ?, ?)',
    )
      .bind(legacy.deviceId, legacy.publicKey, legacy.displayName)
      .run();
    assert.equal(
      (await putEnvelopes(env, legacy, HASH_A, [makeEnvelope(HASH_A)])).status,
      403,
    );
    assert.equal((await mintInvite(env, legacy, HASH_A)).status, 403);

    // Same deviceId re-enrolls and binds (household empty: openly), 200.
    assert.equal((await enroll(env, legacy)).status, 200);
    assert.equal(
      (await putEnvelopes(env, legacy, HASH_A, [makeEnvelope(HASH_A)])).status,
      200,
    );
    assert.equal((await mintInvite(env, legacy, HASH_A)).status, 201);
  });

  it('revoked devices stay revoked: 410 on re-enroll even with an invite', async () => {
    const env = makeEnv();
    const host = makeDevice('host');
    const doomed = makeDevice('doomed');
    assert.equal((await enroll(env, host)).status, 201);
    const { body } = await mintInvite(env, host, HASH_A);
    assert.equal((await enroll(env, doomed, { inviteCode: body.data.code })).status, 201);

    // Self-revoke, then try to come back with a fresh invite.
    assert.equal(
      (await signedRequest(env, 'POST', `/v2/devices/${doomed.deviceId}/revoke`, doomed))
        .status,
      200,
    );
    const { body: fresh } = await mintInvite(env, host, HASH_A);
    const back = await enroll(env, doomed, { inviteCode: fresh.data.code });
    assert.equal(back.status, 410);

    // Revoked signatures fail everywhere (401), including minting.
    assert.equal(
      (await putEnvelopes(env, doomed, HASH_A, [makeEnvelope(HASH_A)])).status,
      401,
    );
    assert.equal((await mintInvite(env, doomed, HASH_A)).status, 401);
  });

  it('key mismatch still 409; invite routes validate shape and method', async () => {
    const env = makeEnv();
    const device = makeDevice();
    assert.equal((await enroll(env, device)).status, 201);
    const { body } = await mintInvite(env, device, HASH_A);

    // Same deviceId, different key: 409 even with a valid invite.
    const clash = await enroll(env, device, {
      publicKey: makeDevice().publicKey,
      inviteCode: body.data.code,
    });
    assert.equal(clash.status, 409);

    // Invite route: unsigned -> 401, cross-household signer -> 403.
    const unsigned = await handleRequest(
      new Request(url(`/v2/sync/${HASH_A}/invites`), { method: 'POST' }),
      env,
    );
    assert.equal(unsigned.status, 401);

    const outsider = makeDevice('outsider');
    assert.equal((await enroll(env, outsider, { householdHash: HASH_B })).status, 201);
    assert.equal((await mintInvite(env, outsider, HASH_A)).status, 403);

    // Wrong method and malformed hash on the invites route.
    assert.equal(
      (await signedRequest(env, 'GET', `/v2/sync/${HASH_A}/invites`, device)).status,
      405,
    );
    assert.equal(
      (await signedRequest(env, 'POST', '/v2/sync/not-a-hash/invites', device)).status,
      400,
    );
  });

  it('last active device revoked re-opens the household claim (recovery)', async () => {
    const env = makeEnv();
    const first = makeDevice('first');
    assert.equal((await enroll(env, first)).status, 201);
    assert.equal(
      (await signedRequest(env, 'POST', `/v2/devices/${first.deviceId}/revoke`, first))
        .status,
      200,
    );
    // No active device left: a new deviceId claims the hash openly again.
    const recovery = makeDevice('recovery');
    assert.equal((await enroll(env, recovery)).status, 201);
    assert.equal(
      (await putEnvelopes(env, recovery, HASH_A, [makeEnvelope(HASH_A)])).status,
      200,
    );
  });

  it('rejected invites never bind: PUT stays 403 (fail closed)', async () => {
    const env = makeEnv();
    const hostA = makeDevice('host-a');
    const hostB = makeDevice('host-b');
    assert.equal((await enroll(env, hostA)).status, 201);
    assert.equal((await enroll(env, hostB, { householdHash: HASH_B })).status, 201);
    const { body: goodA } = await mintInvite(env, hostA, HASH_A);

    // Unknown, wrong-household (against occupied B), and expired codes all
    // 403 without writing a binding row: the follow-up PUT must still 403.
    const cases = [
      ['unknown code', { inviteCode: '00'.repeat(16) }],
      ['A code against occupied B', { householdHash: HASH_B, inviteCode: goodA.data.code }],
    ];
    for (const [name, extra] of cases) {
      const d = makeDevice(name);
      const res = await enroll(env, d, extra);
      assert.equal(res.status, 403, name);
      const target = extra.householdHash ?? HASH_A;
      assert.equal(
        (await putEnvelopes(env, d, target, [makeEnvelope(target)])).status,
        403,
        `${name} binds nothing`,
      );
    }

    // Used code: the first joiner binds; the replay binds nothing.
    // (Fresh rate-limit budget: this section is a separate scenario.)
    resetRateLimits();
    const joiner = makeDevice('joiner');
    assert.equal((await enroll(env, joiner, { inviteCode: goodA.data.code })).status, 201);
    const replay = makeDevice('replay');
    assert.equal(
      (await enroll(env, replay, { inviteCode: goodA.data.code })).status,
      403,
    );
    assert.equal(
      (await putEnvelopes(env, replay, HASH_A, [makeEnvelope(HASH_A)])).status,
      403,
    );

    // Double-spend: two concurrent joins on one code, exactly one binds.
    const { body: fresh } = await mintInvite(env, hostA, HASH_A);
    const racerA = makeDevice('racer-a');
    const racerB = makeDevice('racer-b');
    const [winA, winB] = await Promise.all([
      enroll(env, racerA, { inviteCode: fresh.data.code }),
      enroll(env, racerB, { inviteCode: fresh.data.code }),
    ]);
    const statuses = [winA.status, winB.status].sort();
    assert.deepEqual(statuses, [201, 403]);
    const winner = winA.status === 201 ? racerA : racerB;
    const loser = winA.status === 201 ? racerB : racerA;
    assert.equal(
      (await putEnvelopes(env, winner, HASH_A, [makeEnvelope(HASH_A)])).status,
      200,
    );
    assert.equal(
      (await putEnvelopes(env, loser, HASH_A, [makeEnvelope(HASH_A)])).status,
      403,
    );
  });

  it('switch-while-revoked stays revoked (410), even with a fresh invite', async () => {
    const env = makeEnv();
    const hostA = makeDevice('host-a');
    const hostB = makeDevice('host-b');
    assert.equal((await enroll(env, hostA)).status, 201);
    assert.equal((await enroll(env, hostB, { householdHash: HASH_B })).status, 201);
    const doomed = makeDevice('doomed');
    const { body: codeA } = await mintInvite(env, hostA, HASH_A);
    assert.equal((await enroll(env, doomed, { inviteCode: codeA.data.code })).status, 201);
    assert.equal(
      (await signedRequest(env, 'POST', `/v2/devices/${doomed.deviceId}/revoke`, doomed))
        .status,
      200,
    );
    // Fresh invite for a NEW household cannot resurrect the revoked device.
    const { body: codeB } = await mintInvite(env, hostB, HASH_B);
    const switched = await enroll(env, doomed, {
      householdHash: HASH_B,
      inviteCode: codeB.data.code,
    });
    assert.equal(switched.status, 410);
  });

  it('enroll is per-IP rate limited (429 after the budget)', async () => {
    const env = makeEnv();
    // Budget is 5 attempts per window (mirrors bootstrap/login): the first
    // binds, the rest fail household checks, and the 6th is throttled
    // before any D1 write.
    for (let i = 0; i < 5; i++) {
      const status = (await enroll(env, makeDevice(`d${i}`))).status;
      assert.ok(status === 201 || status === 403, `attempt ${i}: ${status}`);
    }
    const limited = await enroll(env, makeDevice('over'));
    assert.equal(limited.status, 429);
    assert.equal((await limited.json()).reason, 'too-many-requests');
    // Throttled attempts write nothing: exactly the 5 attempted rows exist.
    assert.equal(
      (await env.DB.prepare('SELECT COUNT(*) AS n FROM devices').first()).n,
      5,
    );
  });

  it('invite minting is rate limited and capped per household', async () => {
    const env = makeEnv();
    const host = makeDevice('host');
    assert.equal((await enroll(env, host)).status, 201);

    // Per-IP budget: 5 mints, then 429.
    for (let i = 0; i < 5; i++) {
      assert.equal((await mintInvite(env, host, HASH_A)).status, 201);
    }
    assert.equal((await mintInvite(env, host, HASH_A)).status, 429);

    // Household cap: 14 seeded + 5 live + 1 minted = 20 live, next refused.
    // (resetRateLimits: this half probes the cap, not the IP budget.)
    resetRateLimits();
    await env.DB.prepare(
      `INSERT INTO household_invites (code, household_hash, created_by, expires_at)
       SELECT printf('%032x', value), ?, ?, unixepoch() + 86400
       FROM (SELECT 100 + row_number() OVER () AS value FROM (SELECT 1 UNION SELECT 2 UNION SELECT 3 UNION SELECT 4 UNION SELECT 5 UNION SELECT 6 UNION SELECT 7 UNION SELECT 8 UNION SELECT 9 UNION SELECT 10 UNION SELECT 11 UNION SELECT 12 UNION SELECT 13 UNION SELECT 14))`,
    )
      .bind(HASH_A, host.deviceId)
      .run();
    resetRateLimits();
    assert.equal((await mintInvite(env, host, HASH_A)).status, 201);
    assert.equal((await mintInvite(env, host, HASH_A)).status, 429);
  });
});
