// Sync engine -- D1 port of packages/sync-server/src/sync-simple.ts.
// Per POST /sync the worker does: indexed SELECT-since -> validate incoming
// -> batched INSERTs -> upsert merkle -> return { merkle, messages }.
// All CRDT merge, rules engine, and E2E crypto stay in the client (plan §4).
// Never full-log read/write: the SELECT is an indexed range scan and writes
// are chunked INSERT batches (D1 2MB row / 50MB result caps respected).

import { insert as merkleInsert, prune as merklePrune } from './merkle.js';
import { isFutureDrift, parseTimestamp } from './timestamp.js';

const INSERT_BATCH_SIZE = 100;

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
  try {
    return JSON.parse(row.merkle);
  } catch {
    return {};
  }
}

// Returns { trie, newMessages } or { error: 'invalid-timestamp' | 'clock-drift' }.
// newMessages are rows written by OTHER clients since `since`, read before
// applying the incoming batch (mirrors upstream ordering).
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
  const now = Date.now();
  const parsed = [];
  for (const msg of incoming) {
    const ts = parseTimestamp(msg.timestamp);
    if (!ts) return { error: 'invalid-timestamp' };
    if (isFutureDrift(ts.millis, now)) return { error: 'clock-drift' };
    parsed.push({ msg, ts });
  }

  let trie = await getMerkle(db, groupId);
  const inserts = [];
  for (const { msg } of parsed) {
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
          toBytes(msg.content),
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
    fresh.push(
      db
        .prepare(
          `INSERT INTO merkle_nodes (group_id, merkle) VALUES (?, ?)
           ON CONFLICT (group_id) DO UPDATE SET merkle = excluded.merkle`,
        )
        .bind(groupId, JSON.stringify(trie)),
    );

    for (let i = 0; i < fresh.length; i += INSERT_BATCH_SIZE) {
      await db.batch(fresh.slice(i, i + INSERT_BATCH_SIZE));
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
