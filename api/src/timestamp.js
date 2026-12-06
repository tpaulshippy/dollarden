// HULC timestamp helpers -- server-side subset of
// packages/crdt/src/crdt/timestamp.ts. The server never mints timestamps; it
// only parses/validates them (format + 5-minute future-drift cap, mirroring
// sync-simple.ts MAX_FUTURE_DRIFT_MS) and hashes them for the merkle trie.
// Format: `2015-04-24T22:23:42.123Z-1000-0123456789ABCDEF` (fixed-width, so
// lexicographic string comparison == time order, which is what the
// `timestamp > ?` range scan relies on).

import { murmurV3 } from './murmur.js';

export const MAX_COUNTER = 0xffff;
export const MAX_NODE_LENGTH = 16;
export const MAX_FUTURE_DRIFT_MS = 5 * 60 * 1000;

// Zero timestamp: sorts before every real timestamp.
export const ZERO_TIMESTAMP = '1970-01-01T00:00:00.000Z-0000-0000000000000000';

export function parseTimestamp(value) {
  if (typeof value !== 'string') return null;
  const parts = value.split('-');
  if (!parts || parts.length !== 5) return null;
  const millis = Date.parse(parts.slice(0, 3).join('-')).valueOf();
  const counter = parseInt(parts[3], 16);
  const node = parts[4];
  if (
    Number.isNaN(millis) ||
    millis < 0 ||
    Number.isNaN(counter) ||
    counter > MAX_COUNTER ||
    typeof node !== 'string' ||
    node.length > MAX_NODE_LENGTH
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
