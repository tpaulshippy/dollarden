// Sync engine -- D1 port of packages/sync-server/src/sync-simple.ts.
// Per POST /sync the worker does: indexed SELECT-since -> validate incoming
// -> batched INSERTs -> upsert merkle -> return { merkle, messages }.
// All CRDT merge, rules engine, and E2E crypto stay in the client (plan §4).
// Never full-log read/write: the SELECT is an indexed range scan and writes
// are chunked INSERT batches (D1 2MB row / 50MB result caps respected).

import { insert as merkleInsert, prune as merklePrune } from './merkle.js';
import { isFutureDrift, parseTimestamp } from './timestamp.js';

const INSERT_BATCH_SIZE = 100;
// D1 rejects rows over 2,000,000 bytes: validate content size up front so
// one oversized envelope gets a controlled 400 instead of failing the
// whole batch mid-write.
const MAX_MESSAGE_BYTES = 2_000_000;
// Bounded CAS retries for the merkle upsert (lost-update conflicts between
// concurrent syncs converge by rebuilding from committed rows).
const MERKLE_CAS_ATTEMPTS = 4;

function toBytes(value) {
  if (value instanceof Uint8Array) return value;
  if (value instanceof ArrayBuffer) return new Uint8Array(value);
  return Uint8Array.from(value);
}

export async function getMerkle(db, groupId) {
  const row = await db
    .prepare('SELECT merkle FROM merkle_nodes WHERE group_id = ?')
    .bind(groupId)
    .first();
  if (!row) return {};
  // A corrupt cached trie must fail the request visibly: silently replacing
  // it with an empty trie would store the next sync against a trie that
  // omits existing messages, permanently diverging from every client.
  return JSON.parse(row.merkle);
}

async function ensureMerkleRow(db, groupId) {
  await db
    .prepare('INSERT OR IGNORE INTO merkle_nodes (group_id, merkle) VALUES (?, ?)')
    .bind(groupId, '{}')
    .run();
}

// Compare-and-swap the cached trie: returns true when no concurrent sync
// rewrote the row between our read and this write. Exported for the email
// pipeline's crash-retry path (a retry must rebuild, not just skip).
export async function casMerkle(db, groupId, expectedJson, candidateJson) {
  const r = await db
    .prepare('UPDATE merkle_nodes SET merkle = ? WHERE group_id = ? AND merkle = ?')
    .bind(candidateJson, groupId, expectedJson)
    .run();
  return r.meta.changes === 1;
}

// Rebuild the trie from every committed row (slow path, only on CAS
// conflict or crash retry): whatever interleaving of concurrent syncs or
// crash windows occurred, the committed rows are the truth, so the rebuild
// converges. Exported for the email pipeline's crash-retry path.
export async function rebuildTrie(db, groupId) {
  const rows = (
    await db
      .prepare('SELECT timestamp FROM messages WHERE group_id = ?')
      .bind(groupId)
      .all()
  ).results ?? [];
  let trie = {};
  for (const r of rows) {
    const ts = parseTimestamp(r.timestamp);
    if (ts) trie = merkleInsert(trie, ts.millis, r.timestamp);
  }
  return merklePrune(trie);
}

// Returns { trie, newMessages } or { error: 'invalid-timestamp' |
// 'clock-drift' | 'message-too-large' }. newMessages are rows written by
// OTHER clients since `since`, read before applying the incoming batch
// (mirrors upstream ordering); the client filters out its own writes.
export async function syncMessages(db, incoming, since, groupId) {
  const stored = await db
    .prepare(
      `SELECT timestamp, is_encrypted, content FROM messages
       WHERE group_id = ? AND timestamp > ?
       ORDER BY timestamp`,
    )
    .bind(groupId, since)
    .all();

  const newMessages = (stored.results ?? []).map(row => ({
    timestamp: row.timestamp,
    isEncrypted: row.is_encrypted === 1,
    content: toBytes(row.content),
  }));

  // Validate everything before writing so a rejected message never leaves a
  // partial batch behind (upstream gets this from its transaction rollback).
  // Duplicate timestamps within one request are folded to the first copy:
  // D1 stores one row (INSERT OR IGNORE), so the trie must count it once --
  // XORing the same hash twice would cancel the message out of the trie.
  const now = Date.now();
  const seenBatch = new Set();
  const parsed = [];
  for (const msg of incoming) {
    if (seenBatch.has(msg.timestamp)) continue;
    seenBatch.add(msg.timestamp);
    const ts = parseTimestamp(msg.timestamp);
    if (!ts) return { error: 'invalid-timestamp' };
    if (isFutureDrift(ts.millis, now)) return { error: 'clock-drift' };
    const content = toBytes(msg.content);
    if (content.length > MAX_MESSAGE_BYTES) {
      return { error: 'message-too-large' };
    }
    parsed.push({ msg, ts, content });
  }

  let trie = await getMerkle(db, groupId);
  const inserts = [];
  for (const { msg, content } of parsed) {
    inserts.push(
      db
        .prepare(
          `INSERT OR IGNORE INTO messages (group_id, timestamp, is_encrypted, content)
           VALUES (?, ?, ?, ?)`,
        )
        .bind(
          groupId,
          msg.timestamp,
          msg.isEncrypted ? 1 : 0,
          content,
        ),
    );
    // INSERT OR IGNORE dedups on (group_id, timestamp); only fresh rows
    // advance the trie. D1 batch() doesn't return per-statement changes, so
    // check existence first with the indexed PK lookup (cheap point read).
  }

  if (inserts.length > 0) {
    // Determine which timestamps are actually new so trie updates match
    // upstream (`changes > 0`) semantics without relying on batch metadata.
    // Chunked: D1 allows max 100 bound params per statement.
    const seen = new Set();
    for (let i = 0; i < parsed.length; i += 50) {
      const chunk = parsed.slice(i, i + 50);
      const existing = await db
        .prepare(
          `SELECT timestamp FROM messages WHERE group_id = ? AND timestamp IN (${chunk.map(() => '?').join(', ')})`,
        )
        .bind(groupId, ...chunk.map(p => p.msg.timestamp))
        .all();
      for (const r of existing.results ?? []) seen.add(r.timestamp);
    }

    const fresh = [];
    for (let i = 0; i < inserts.length; i++) {
      if (!seen.has(parsed[i].msg.timestamp)) {
        fresh.push(inserts[i]);
        trie = merkleInsert(trie, parsed[i].ts.millis, parsed[i].msg.timestamp);
      }
    }

    trie = merklePrune(trie);

    // Message chunks commit before the trie write: a failure after an early
    // chunk commits leaves messages without their trie update, but the next
    // retry skips the committed rows (existence check above) and inserts the
    // rest, so the trie converges instead of losing timestamps forever.
    for (let i = 0; i < fresh.length; i += INSERT_BATCH_SIZE) {
      await db.batch(fresh.slice(i, i + INSERT_BATCH_SIZE));
    }

    // Concurrent syncs read the same base trie and build divergent updates;
    // last-write-wins would permanently lose one request's Merkle entries
    // (rows present in `messages` but missing from the trie). CAS the update
    // and rebuild from committed rows on conflict.
    await ensureMerkleRow(db, groupId);
    const baseJson = JSON.stringify(await getMerkle(db, groupId));
    if (!(await casMerkle(db, groupId, baseJson, JSON.stringify(trie)))) {
      let ok = false;
      for (let i = 0; i < MERKLE_CAS_ATTEMPTS && !ok; i++) {
        const latest = await getMerkle(db, groupId);
        trie = await rebuildTrie(db, groupId);
        ok = await casMerkle(
          db,
          groupId,
          JSON.stringify(latest),
          JSON.stringify(trie),
        );
      }
      if (!ok) throw new Error('merkle update conflict');
    }
  }

  return { trie, newMessages };
}

export async function resetGroup(db, groupId) {
  await db.batch([
    db.prepare('DELETE FROM messages WHERE group_id = ?').bind(groupId),
    db.prepare('DELETE FROM merkle_nodes WHERE group_id = ?').bind(groupId),
  ]);
}
