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
    // Rename must persist, not just return 200.
    res = await handleRequest(
      new Request(url('/sync/get-user-file-info'), {
        headers: { 'X-ACTUAL-TOKEN': token, 'X-ACTUAL-FILE-ID': 'budget1' },
      }),
      env,
    );
    assert.equal(res.status, 200);
    assert.equal((await res.json()).data.name, 'Renamed');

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

    // The :email side channel is wiped together with the file's group:
    // bank-alert envelopes must not survive the reset the user just asked for.
    await env.DB.prepare(
      `INSERT INTO messages (group_id, timestamp, is_encrypted, content) VALUES (?, ?, 0, ?)`,
    )
      .bind(
        `${info.groupId}:email`,
        '2026-12-06T12:00:00.000Z-0001-AAAAAAAAAAAAAAAA',
        new Uint8Array([1]),
      )
      .run();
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
    const leftover = await env.DB.prepare(
      `SELECT COUNT(*) AS n FROM messages WHERE group_id = ?`,
    )
      .bind(`${oldGroup}:email`)
      .first();
    assert.equal(leftover.n, 0);

    res = await postJson('/sync/delete-user-file', env, {
      token,
      fileId: 'budget1',
    });
    assert.equal(res.status, 200);
    // Delete must take effect: tombstoned files disappear from the list and
    // read as missing everywhere else...
    res = await handleRequest(
      new Request(url('/sync/list-user-files'), {
        headers: { 'X-ACTUAL-TOKEN': token },
      }),
      env,
    );
    assert.equal(res.status, 200);
    assert.deepEqual((await res.json()).data, []);
    res = await handleRequest(
      new Request(url('/sync/get-user-file-info'), {
        headers: { 'X-ACTUAL-TOKEN': token, 'X-ACTUAL-FILE-ID': 'budget1' },
      }),
      env,
    );
    assert.equal(res.status, 400);
    // ...but deleting twice stays idempotent (client retries after a dropped
    // response must not flip to an error).
    res = await postJson('/sync/delete-user-file', env, {
      token,
      fileId: 'budget1',
    });
    assert.equal(res.status, 200);
  });

  it('R2 failure after the metadata update compensates the row', async () => {
    const { env, token } = await setup();
    const up = await uploadFile(env, token);
    assert.equal(up.status, 200);
    const groupId = (await up.json()).data.groupId;
    // Fail the blob write: the guarded metadata UPDATE already committed, so
    // the handler must roll the row back instead of pointing at stale bytes.
    env.BUDGET_BLOBS.put = async () => {
      throw new Error('R2 down');
    };
    const res = await handleRequest(
      new Request(url('/sync/upload-user-file'), {
        method: 'POST',
        headers: {
          'X-ACTUAL-TOKEN': token,
          'X-ACTUAL-FILE-ID': 'budget1',
          'X-ACTUAL-GROUP-ID': groupId,
          'X-ACTUAL-NAME': encodeURIComponent('Changed'),
          'Content-Type': 'application/encrypted-file',
        },
        body: new Uint8Array([7, 7, 7]),
      }),
      env,
    );
    assert.equal(res.status, 500);
    const row = await env.DB.prepare(`SELECT * FROM files WHERE id = 'budget1'`).first();
    assert.equal(row.group_id, groupId);
    assert.equal(row.name, 'My Budget');
    assert.deepEqual(
      (await env.BUDGET_BLOBS.get('files/budget1.blob')).bytes,
      new Uint8Array([1, 2, 3]),
    );
  });

  it('R2 failure on resurrection restores the tombstone', async () => {
    const { env, token } = await setup();
    const up = await uploadFile(env, token);
    assert.equal(up.status, 200);
    const oldGroup = (await up.json()).data.groupId;
    await postJson('/sync/delete-user-file', env, {
      token,
      fileId: 'budget1',
    });
    env.BUDGET_BLOBS.put = async () => {
      throw new Error('R2 down');
    };
    const res = await uploadFile(env, token);
    assert.equal(res.status, 500);
    // Claim rolled back: still a tombstone on the old group, blob untouched.
    const row = await env.DB.prepare(`SELECT * FROM files WHERE id = 'budget1'`).first();
    assert.equal(row.deleted, 1);
    assert.equal(row.group_id, oldGroup);
    assert.deepEqual(
      (await env.BUDGET_BLOBS.get('files/budget1.blob')).bytes,
      new Uint8Array([1, 2, 3]),
    );
  });

  it('concurrent re-uploads of a deleted file converge on one group', async () => {
    const { env, token } = await setup();
    const up = await uploadFile(env, token);
    assert.equal(up.status, 200);
    await postJson('/sync/delete-user-file', env, {
      token,
      fileId: 'budget1',
    });
    // Deterministic rendezvous: hold both resurrection claims until both
    // requests have read the tombstone (their UPDATEs then serialize: the
    // winner claims, the loser reloads the persisted group). Only the winner
    // may write the blob: a pre-claim put would let the loser overwrite the
    // winner's bytes while the row keeps the winner's meta.
    let puts = 0;
    const origPut = env.BUDGET_BLOBS.put.bind(env.BUDGET_BLOBS);
    env.BUDGET_BLOBS.put = (...args) => {
      puts += 1;
      return origPut(...args);
    };
    const origPrepare = env.DB.prepare.bind(env.DB);
    const claimArrivals = [];
    env.DB.prepare = sql => {
      const stmt = origPrepare(sql);
      if (typeof sql === 'string' && sql.includes('AND deleted = 1')) {
        const origRun = stmt.run.bind(stmt);
        stmt.run = (...args) =>
          new Promise(resolve => {
            claimArrivals.push(() => resolve(origRun(...args)));
            if (claimArrivals.length === 2) {
              claimArrivals.splice(0).forEach(f => f());
            }
          });
      }
      return stmt;
    };
    // Two overlapping resurrections each mint a group, but only the winner's
    // conditional UPDATE commits; the loser reloads and returns the same
    // persisted group instead of stranding its client on a reset group.
    const [r1, r2] = await Promise.all([
      uploadFile(env, token),
      uploadFile(env, token),
    ]);
    assert.equal(r1.status, 200);
    assert.equal(r2.status, 200);
    const g1 = (await r1.json()).data.groupId;
    const g2 = (await r2.json()).data.groupId;
    assert.equal(g1, g2);
    assert.equal(puts, 1);
    const rows = await env.DB.prepare(
      `SELECT COUNT(*) AS n FROM files WHERE id = 'budget1' AND deleted = 0`,
    ).first();
    assert.equal(rows.n, 1);
  });

  it('upload racing a delete reports file-not-found, not a dead group', async () => {
    const { env, token } = await setup();
    const up = await uploadFile(env, token);
    assert.equal(up.status, 200);
    const groupId = (await up.json()).data.groupId;
    // Force the interleave the race needs: after the handler's live-row read
    // resolves, tombstone the file before its UPDATE runs.
    const origPrepare = env.DB.prepare.bind(env.DB);
    let flipped = false;
    env.DB.prepare = sql => {
      const stmt = origPrepare(sql);
      if (
        !flipped &&
        typeof sql === 'string' &&
        sql === 'SELECT * FROM files WHERE id = ?'
      ) {
        flipped = true;
        const origFirst = stmt.first.bind(stmt);
        stmt.first = async (...args) => {
          const row = await origFirst(...args);
          await origPrepare('UPDATE files SET deleted = 1 WHERE id = ?')
            .bind('budget1')
            .run();
          return row;
        };
      }
      return stmt;
    };
    // Re-upload with the known group (the normal client retry shape).
    const res = await handleRequest(
      new Request(url('/sync/upload-user-file'), {
        method: 'POST',
        headers: {
          'X-ACTUAL-TOKEN': token,
          'X-ACTUAL-FILE-ID': 'budget1',
          'X-ACTUAL-GROUP-ID': groupId,
          'X-ACTUAL-NAME': encodeURIComponent('My Budget'),
          'Content-Type': 'application/encrypted-file',
        },
        body: new Uint8Array([9, 9, 9]),
      }),
      env,
    );
    // The tombstone won: report file-not-found instead of a groupId whose
    // list/download/sync calls would all treat the file as missing -- and the
    // tombstoned blob is untouched (the put runs after the guarded UPDATE).
    assert.equal(res.status, 400);
    assert.equal(await res.text(), 'file-not-found');
    assert.deepEqual(
      (await env.BUDGET_BLOBS.get('files/budget1.blob')).bytes,
      new Uint8Array([1, 2, 3]),
    );
  });

  it('re-uploading a deleted file resurrects it with a fresh group', async () => {
    const { env, token } = await setup();
    const up = await uploadFile(env, token);
    assert.equal(up.status, 200);
    const oldGroup = (await up.json()).data.groupId;

    assert.equal(
      (await postJson('/sync/delete-user-file', env, { token, fileId: 'budget1' }))
        .status,
      200,
    );
    const reup = await uploadFile(env, token);
    assert.equal(reup.status, 200);
    const { groupId } = (await reup.json()).data;
    assert.ok(groupId && groupId !== oldGroup);

    // Readable and downloadable again, and listed.
    let res = await handleRequest(
      new Request(url('/sync/get-user-file-info'), {
        headers: { 'X-ACTUAL-TOKEN': token, 'X-ACTUAL-FILE-ID': 'budget1' },
      }),
      env,
    );
    assert.equal(res.status, 200);
    res = await handleRequest(
      new Request(url('/sync/list-user-files'), {
        headers: { 'X-ACTUAL-TOKEN': token },
      }),
      env,
    );
    assert.equal((await res.json()).data.length, 1);
  });

  it('upload persists the encrypt key id from x-actual-encrypt-meta', async () => {
    const { env, token } = await setup();
    const keyId = 'k-encrypted';
    const up = await handleRequest(
      new Request(url('/sync/upload-user-file'), {
        method: 'POST',
        headers: {
          'X-ACTUAL-TOKEN': token,
          'X-ACTUAL-FILE-ID': 'enc1',
          'X-ACTUAL-NAME': encodeURIComponent('Encrypted'),
          'X-ACTUAL-FORMAT': '2',
          'X-ACTUAL-ENCRYPT-META': JSON.stringify({ keyId }),
          'Content-Type': 'application/encrypted-file',
        },
        body: new Uint8Array([1, 2, 3]),
      }),
      env,
    );
    assert.equal(up.status, 200);
    const { groupId } = (await up.json()).data;

    // user-get-key must report the uploaded key without user-create-key...
    const key = await postJson('/sync/user-get-key', env, {
      token,
      fileId: 'enc1',
    });
    assert.equal(key.status, 200);
    assert.equal((await key.json()).data.id, keyId);

    // ...and sync with that key must pass validation (previously the stored
    // key stayed NULL and every sync failed with file-key-mismatch).
    const res = await postSync(env, token, {
      fileId: 'enc1',
      groupId,
      keyId,
    });
    assert.equal(res.status, 200);
  });

  it('rejects oversized message content instead of failing the batch', async () => {
    const { env, token } = await setup();
    const { groupId } = (await (await uploadFile(env, token)).json()).data;
    const res = await postSync(env, token, {
      fileId: 'budget1',
      groupId,
      messages: [
        {
          timestamp: ts(Date.now() - 1000, 1, 'BIG'),
          isEncrypted: false,
          content: new Uint8Array(2_000_001),
        },
      ],
    });
    assert.equal(res.status, 400);
    assert.equal(await res.text(), 'message-too-large');
  });

  it('duplicate timestamps in one request count once in the trie', async () => {
    const { env, token } = await setup();
    const { groupId } = (await (await uploadFile(env, token)).json()).data;
    const t = ts(Date.now() - 1000, 1, 'DUP');
    // Same timestamp twice (different content): D1 stores one row, so the
    // trie must count it once -- XORing twice would cancel it out.
    const res = await postSync(env, token, {
      fileId: 'budget1',
      groupId,
      messages: [msg(t, 'one'), msg(t, 'two')],
    });
    assert.equal(res.status, 200);
    const decoded = decodeSyncResponse(
      new Uint8Array(await res.arrayBuffer()),
    );
    let expected = emptyTrie();
    expected = insert(expected, Date.parse(t.slice(0, 24)), t);
    expected = prune(expected);
    assert.equal(decoded.merkle, JSON.stringify(expected));
    // And the row is stored exactly once.
    const again = await postSync(env, token, { fileId: 'budget1', groupId });
    assert.equal(
      decodeSyncResponse(new Uint8Array(await again.arrayBuffer())).messages
        .length,
      1,
    );
  });

  it('multi-chunk sync converges with the locally computed trie', async () => {
    const { env, token } = await setup();
    const { groupId } = (await (await uploadFile(env, token)).json()).data;
    const base = Date.now() - 300_000;
    const messages = [];
    for (let i = 0; i < 250; i++) {
      messages.push(msg(ts(base + i, i % 0xffff, `N${i}`), `v${i}`));
    }
    // One message per millisecond keeps timestamps unique and in order.
    const res = await postSync(env, token, {
      fileId: 'budget1',
      groupId,
      messages,
    });
    assert.equal(res.status, 200);
    const decoded = decodeSyncResponse(
      new Uint8Array(await res.arrayBuffer()),
    );
    let expected = emptyTrie();
    for (const m of messages) {
      expected = insert(expected, Date.parse(m.timestamp.slice(0, 24)), m.timestamp);
    }
    expected = prune(expected);
    assert.equal(decoded.merkle, JSON.stringify(expected));
  });

  it('corrupt cached trie fails the sync visibly', async () => {
    const { env, token } = await setup();
    const { groupId } = (await (await uploadFile(env, token)).json()).data;
    await env.DB.prepare(
      'INSERT INTO merkle_nodes (group_id, merkle) VALUES (?, ?) ON CONFLICT (group_id) DO UPDATE SET merkle = excluded.merkle',
    )
      .bind(groupId, 'not-json{{{')
      .run();
    const res = await postSync(env, token, { fileId: 'budget1', groupId });
    assert.equal(res.status, 500);
  });

  it('CORS: preflight succeeds and responses carry ACAO', async () => {
    const { env } = await setup();
    let res = await handleRequest(
      new Request(url('/sync/sync'), { method: 'OPTIONS' }),
      env,
    );
    assert.equal(res.status, 204);
    assert.equal(res.headers.get('Access-Control-Allow-Origin'), '*');
    assert.ok(
      (res.headers.get('Access-Control-Allow-Headers') || '').includes(
        'X-ACTUAL-TOKEN',
      ),
    );

    res = await handleRequest(new Request(url('/health')), env);
    assert.equal(res.status, 200);
    assert.equal(res.headers.get('Access-Control-Allow-Origin'), '*');
    assert.equal(
      res.headers.get('Access-Control-Expose-Headers'),
      'X-ACTUAL-SYNC-METHOD',
    );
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
