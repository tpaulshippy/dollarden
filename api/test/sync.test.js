// End-to-end sync round-trip tests against the Worker entry point:
// bootstrap -> login -> upload file -> POST /sync (empty, messages, fetch) ->
// file routes -> reset. This is the Phase 1 contract: an unmodified upstream
// web client must be able to sync against this worker.

import assert from 'node:assert/strict';
import { describe, it } from 'node:test';

import { resetRateLimits } from '../src/auth.js';
import { emptyTrie, insert, prune } from '../src/merkle.js';
import {
  decodeSyncResponse,
  encodeMessage,
  encodeSyncRequest,
} from '../src/proto.js';
import { ZERO_TIMESTAMP } from '../src/timestamp.js';
import { handleRequest } from '../src/worker.js';

import { makeEnv, postJson, url } from './helpers.js';

function ts(millis, counter, node) {
  return (
    new Date(millis).toISOString() +
    '-' +
    counter.toString(16).toUpperCase().padStart(4, '0') +
    '-' +
    node.padStart(16, '0')
  );
}

async function setup() {
  const env = makeEnv();
  resetRateLimits();
  const boot = await postJson('/account/bootstrap', env, { password: 'pw' });
  assert.equal(boot.status, 200);
  const token = (await boot.json()).data.token;
  return { env, token };
}

async function uploadFile(
  env,
  token,
  { fileId = 'budget1', format = '2', body = new Uint8Array([1, 2, 3]) } = {},
) {
  const res = await handleRequest(
    new Request(url('/sync/upload-user-file'), {
      method: 'POST',
      headers: {
        'X-ACTUAL-TOKEN': token,
        'X-ACTUAL-FILE-ID': fileId,
        'X-ACTUAL-NAME': encodeURIComponent('My Budget'),
        'X-ACTUAL-FORMAT': format,
        'Content-Type': 'application/encrypted-file',
      },
      body,
    }),
    env,
  );
  return res;
}

async function postSync(
  env,
  token,
  { messages = [], fileId, groupId, keyId = '', since = ZERO_TIMESTAMP },
) {
  const body = encodeSyncRequest({ messages, fileId, groupId, keyId, since });
  const res = await handleRequest(
    new Request(url('/sync/sync'), {
      method: 'POST',
      headers: {
        'Content-Type': 'application/actual-sync',
        'X-ACTUAL-TOKEN': token,
      },
      body,
    }),
    env,
  );
  return res;
}

function msg(timestamp, value = 'Checking') {
  return {
    timestamp,
    isEncrypted: false,
    content: encodeMessage({
      dataset: 'accounts',
      row: 'r1',
      column: 'name',
      value,
    }),
  };
}

describe('sync round-trip', () => {
  it('login -> JWT -> empty sync -> sync with messages -> fetch since', async () => {
    const { env, token } = await setup();
    const up = await uploadFile(env, token);
    assert.equal(up.status, 200);
    const { groupId } = (await up.json()).data;
    assert.ok(groupId);

    // 1. Empty sync: no messages, empty trie.
    let res = await postSync(env, token, { fileId: 'budget1', groupId });
    assert.equal(res.status, 200);
    assert.equal(res.headers.get('X-ACTUAL-SYNC-METHOD'), 'simple');
    assert.equal(res.headers.get('Content-Type'), 'application/actual-sync');
    let decoded = decodeSyncResponse(new Uint8Array(await res.arrayBuffer()));
    assert.deepEqual(decoded.messages, []);
    assert.equal(decoded.merkle, '{}');

    // 2. Push two messages.
    const now = Date.now();
    const t1 = ts(now - 1000, 1, 'A1');
    const t2 = ts(now - 500, 2, 'B2');
    res = await postSync(env, token, {
      fileId: 'budget1',
      groupId,
      messages: [msg(t1), msg(t2, 'Savings')],
      since: ZERO_TIMESTAMP,
    });
    assert.equal(res.status, 200);
    assert.equal(res.headers.get('X-ACTUAL-SYNC-METHOD'), 'simple');

    // 3. Fetch since zero: both messages come back with a populated merkle
    // that matches a locally computed trie (same insert+prune semantics).
    res = await postSync(env, token, { fileId: 'budget1', groupId });
    assert.equal(res.status, 200);
    decoded = decodeSyncResponse(new Uint8Array(await res.arrayBuffer()));
    assert.equal(decoded.messages.length, 2);
    assert.deepEqual(
      decoded.messages.map(m => m.timestamp).sort(),
      [t1, t2].sort(),
    );
    let expected = emptyTrie();
    expected = insert(expected, Date.parse(t1.slice(0, 24)), t1);
    expected = insert(expected, Date.parse(t2.slice(0, 24)), t2);
    expected = prune(expected);
    assert.equal(decoded.merkle, JSON.stringify(expected));

    // 4. Fetch since t2: nothing new, merkle still returned.
    res = await postSync(env, token, {
      fileId: 'budget1',
      groupId,
      since: t2,
    });
    decoded = decodeSyncResponse(new Uint8Array(await res.arrayBuffer()));
    assert.equal(decoded.messages.length, 0);
    assert.equal(decoded.merkle, JSON.stringify(expected));

    // 5. Resending the same messages is idempotent (INSERT OR IGNORE) and
    // does not move the trie.
    res = await postSync(env, token, {
      fileId: 'budget1',
      groupId,
      messages: [msg(t1)],
      since: t2,
    });
    assert.equal(res.status, 200);
    decoded = decodeSyncResponse(new Uint8Array(await res.arrayBuffer()));
    assert.equal(decoded.messages.length, 0);
    assert.equal(decoded.merkle, JSON.stringify(expected));
  });

  it('rejects missing since with 422 since-required', async () => {
    const { env, token } = await setup();
    const { groupId } = (await (await uploadFile(env, token)).json()).data;
    const body = encodeSyncRequest({
      messages: [],
      fileId: 'budget1',
      groupId,
    });
    const res = await handleRequest(
      new Request(url('/sync/sync'), {
        method: 'POST',
        headers: {
          'Content-Type': 'application/actual-sync',
          'X-ACTUAL-TOKEN': token,
        },
        body,
      }),
      env,
    );
    assert.equal(res.status, 422);
    const json = await res.json();
    assert.equal(json.details, 'since-required');
  });

  it('rejects invalid-timestamp and clock-drift', async () => {
    const { env, token } = await setup();
    const { groupId } = (await (await uploadFile(env, token)).json()).data;

    let res = await postSync(env, token, {
      fileId: 'budget1',
      groupId,
      messages: [
        {
          timestamp: 'garbage',
          isEncrypted: false,
          content: new Uint8Array([1]),
        },
      ],
    });
    assert.equal(res.status, 400);
    assert.equal(await res.text(), 'invalid-timestamp');

    res = await postSync(env, token, {
      fileId: 'budget1',
      groupId,
      messages: [msg(ts(Date.now() + 10 * 60 * 1000, 1, 'FUTURE'))],
    });
    assert.equal(res.status, 400);
    assert.equal(await res.text(), 'clock-drift');
  });

  it('rejects unauthenticated, wrong-group, and old-format syncs', async () => {
    const { env, token } = await setup();
    const { groupId } = (await (await uploadFile(env, token)).json()).data;

    let res = await postSync(env, 'bad.token.here', {
      fileId: 'budget1',
      groupId,
    });
    assert.equal(res.status, 401);

    res = await postSync(env, token, {
      fileId: 'budget1',
      groupId: 'other-group',
    });
    assert.equal(res.status, 400);
    assert.equal(await res.text(), 'file-has-reset');

    res = await postSync(env, token, { fileId: 'nope', groupId });
    assert.equal(res.status, 400);

    const up = await uploadFile(env, token, { fileId: 'oldfile', format: '1' });
    assert.equal(up.status, 200);
    const oldGroup = (await up.json()).data.groupId;
    res = await postSync(env, token, { fileId: 'oldfile', groupId: oldGroup });
    assert.equal(res.status, 400);
    assert.equal(await res.text(), 'file-old-version');
  });

  it('file blob + metadata routes round-trip', async () => {
    const { env, token } = await setup();
    const bytes = new Uint8Array([9, 8, 7, 6, 5]);
    const up = await uploadFile(env, token, { body: bytes });
    assert.equal(up.status, 200);

    let res = await handleRequest(
      new Request(url('/sync/download-user-file'), {
        headers: { 'X-ACTUAL-TOKEN': token, 'X-ACTUAL-FILE-ID': 'budget1' },
      }),
      env,
    );
    assert.equal(res.status, 200);
    assert.deepEqual(new Uint8Array(await res.arrayBuffer()), bytes);

    res = await handleRequest(
      new Request(url('/sync/get-user-file-info'), {
        headers: { 'X-ACTUAL-TOKEN': token, 'X-ACTUAL-FILE-ID': 'budget1' },
      }),
      env,
    );
    assert.equal(res.status, 200);
    const info = (await res.json()).data;
    assert.equal(info.fileId, 'budget1');
    assert.equal(info.name, 'My Budget');
    assert.ok(info.groupId);

    res = await handleRequest(
      new Request(url('/sync/list-user-files'), {
        headers: { 'X-ACTUAL-TOKEN': token },
      }),
      env,
    );
    assert.equal(res.status, 200);
    assert.equal((await res.json()).data.length, 1);

    res = await postJson('/sync/update-user-filename', env, {
      token,
      fileId: 'budget1',
      name: 'Renamed',
    });
    assert.equal(res.status, 200);

    res = await postJson('/sync/user-create-key', env, {
      token,
      fileId: 'budget1',
      keyId: 'k1',
      keySalt: 's1',
      testContent: 't1',
    });
    assert.equal(res.status, 200);
    res = await postJson('/sync/user-get-key', env, {
      token,
      fileId: 'budget1',
    });
    assert.deepEqual((await res.json()).data, {
      id: 'k1',
      salt: 's1',
      test: 't1',
    });

    res = await postJson('/sync/reset-user-file', env, {
      token,
      fileId: 'budget1',
    });
    assert.equal(res.status, 200);
    // After reset the group is gone: syncing the old group reports reset.
    const oldGroup = info.groupId;
    res = await postSync(env, token, { fileId: 'budget1', groupId: oldGroup });
    assert.equal(res.status, 400);
    assert.equal(await res.text(), 'file-needs-upload');

    res = await postJson('/sync/delete-user-file', env, {
      token,
      fileId: 'budget1',
    });
    assert.equal(res.status, 200);
  });

  it('health and metrics endpoints', async () => {
    const { env } = await setup();
    let res = await handleRequest(new Request(url('/health')), env);
    assert.equal(res.status, 200);
    assert.equal((await res.json()).status, 'ok');

    res = await handleRequest(new Request(url('/metrics')), env);
    assert.equal(res.status, 200);
    const m = (await res.json()).data;
    assert.ok(typeof m.syncRequests === 'number');
  });
});
