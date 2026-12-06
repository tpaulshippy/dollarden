// /api prefix tests: the worker is routed at dollarden.app/api/*, so every
// route must behave identically with a single leading /api segment stripped.
// Root-path behavior is unchanged; unknown /api/* paths 404 like their root
// equivalents.

import assert from 'node:assert/strict';
import { describe, it } from 'node:test';

import { resetRateLimits } from '../src/auth.js';
import { decodeSyncResponse, encodeSyncRequest } from '../src/proto.js';
import { ZERO_TIMESTAMP } from '../src/timestamp.js';
import { handleRequest } from '../src/worker.js';

import { getJson, makeEnv, postJson, url } from './helpers.js';

async function setup() {
  const env = makeEnv();
  resetRateLimits();
  const boot = await postJson('/api/account/bootstrap', env, {
    password: 'pw',
  });
  assert.equal(boot.status, 200);
  const token = (await boot.json()).data.token;
  return { env, token };
}

describe('/api prefix', () => {
  it('/api/health mirrors /health', async () => {
    const env = makeEnv();
    const plain = await getJson('/health', env);
    const prefixed = await getJson('/api/health', env);
    assert.equal(plain.status, 200);
    assert.equal(prefixed.status, 200);
    assert.equal((await prefixed.json()).data.version, (await plain.json()).data.version);
  });

  it('auth login works via /api/account/*', async () => {
    const { env } = await setup();
    resetRateLimits();
    const login = await postJson('/api/account/login', env, {
      password: 'pw',
    });
    assert.equal(login.status, 200);
    const token = (await login.json()).data.token;
    assert.ok(typeof token === 'string' && token.split('.').length === 3);

    const validate = await getJson('/api/account/validate', env, {
      'X-ACTUAL-TOKEN': token,
    });
    assert.equal(validate.status, 200);
    assert.equal((await validate.json()).data.validated, true);
  });

  it('sync round-trip works via /api prefix', async () => {
    const { env, token } = await setup();

    const up = await handleRequest(
      new Request(url('/api/sync/upload-user-file'), {
        method: 'POST',
        headers: {
          'X-ACTUAL-TOKEN': token,
          'X-ACTUAL-FILE-ID': 'budget1',
          'X-ACTUAL-NAME': encodeURIComponent('My Budget'),
          'X-ACTUAL-FORMAT': '2',
          'Content-Type': 'application/encrypted-file',
        },
        body: new Uint8Array([1, 2, 3]),
      }),
      env,
    );
    assert.equal(up.status, 200);
    const { groupId } = await up.json().then(r => r.data);
    assert.ok(groupId);

    const body = encodeSyncRequest({
      messages: [],
      fileId: 'budget1',
      groupId,
      keyId: '',
      since: ZERO_TIMESTAMP,
    });
    const res = await handleRequest(
      new Request(url('/api/sync/sync'), {
        method: 'POST',
        headers: {
          'Content-Type': 'application/actual-sync',
          'X-ACTUAL-TOKEN': token,
        },
        body,
      }),
      env,
    );
    assert.equal(res.status, 200);
    assert.equal(res.headers.get('X-ACTUAL-SYNC-METHOD'), 'simple');
    const decoded = decodeSyncResponse(new Uint8Array(await res.arrayBuffer()));
    assert.deepEqual(decoded.messages, []);
  });

  it('unknown /api/* path 404s like its root equivalent', async () => {
    const env = makeEnv();
    const plain = await getJson('/nope', env);
    const prefixed = await getJson('/api/nope', env);
    assert.equal(plain.status, 404);
    assert.equal(prefixed.status, 404);
    assert.equal((await prefixed.json()).reason, 'not-found');
  });

  it('/apixyz is NOT treated as the /api prefix', async () => {
    const env = makeEnv();
    const res = await getJson('/apihealth', env);
    assert.equal(res.status, 404);
  });

  it('bare /api behaves like / (unknown root)', async () => {
    const env = makeEnv();
    const res = await getJson('/api', env);
    assert.equal(res.status, 404);
  });
});
