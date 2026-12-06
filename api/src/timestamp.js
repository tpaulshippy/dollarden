// HULC timestamp helpers -- server-side subset of
// packages/crdt/src/crdt/timestamp.ts. The server never mints timestamps; it
// only parses/validates them (format + 5-minute future-drift cap, mirroring
// sync-simple.ts MAX_FUTURE_DRIFT_MS) and hashes them for the merkle trie.
// Format: `2015-04-24T22:23:42.123Z-1000-0123456789ABCDEF` (fixed-width, so
// lexicographic string comparison == time order, which is what the
// `timestamp > ?` range scan relies on).

import { murmurV3 } from './murmur.js';

export const MAX_COUNTER = 0xffff;
export const MAX_FUTURE_DRIFT_MS = 5 * 60 * 1000;

// Canonical fixed-width shape emitted by timestampToString (and upstream):
// millis `YYYY-MM-DDTHH:MM:SS.sssZ`, 4 hex counter digits, 1-16 alnum node
// chars. Fixed widths matter: the sync range scan compares timestamps
// lexicographically, so variable-width input (which `parseInt`/`Date.parse`
// would otherwise accept, e.g. `...Z-0001junk-ABC`) must be rejected before
// it is stored -- otherwise changelog order and Merkle time ranges disagree.
const CANONICAL_TIMESTAMP =
  /^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z)-([0-9a-fA-F]{4})-([0-9A-Za-z]{1,16})$/;

// Zero timestamp: sorts before every real timestamp.
export const ZERO_TIMESTAMP = '1970-01-01T00:00:00.000Z-0000-0000000000000000';

export function parseTimestamp(value) {
  if (typeof value !== 'string') return null;
  const m = CANONICAL_TIMESTAMP.exec(value);
  if (!m) return null;
  const millis = Date.parse(m[1]).valueOf();
  const counter = parseInt(m[2], 16);
  const node = m[3];
  // The regex pins the shape; these rule out out-of-range values the shape
  // alone allows (month 13, counter overflow, pre-epoch dates).
  if (
    Number.isNaN(millis) ||
    millis < 0 ||
    Number.isNaN(counter) ||
    counter > MAX_COUNTER
  ) {
    return null;
  }
  return { millis, counter, node, text: value };
}

export function timestampToString({ millis, counter, node }) {
  return [
    new Date(millis).toISOString(),
    ('0000' + counter.toString(16).toUpperCase()).slice(-4),
    ('0000000000000000' + node).slice(-16),
  ].join('-');
}

// Must equal `murmurhash.v3(timestamp.toString())` from @actual-app/crdt
// (called with no seed). Verified in api/test/murmur.test.js.
export function hashTimestamp(text) {
  return murmurV3(text, undefined);
}

export function isFutureDrift(timestampMillis, nowMillis = Date.now()) {
  return timestampMillis - nowMillis > MAX_FUTURE_DRIFT_MS;
}
