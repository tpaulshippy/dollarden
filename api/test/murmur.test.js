// Murmur + timestamp + merkle unit tests. The merkle hashes must match
// @actual-app/crdt bit-for-bit or clients will loop on `merkle.diff` and
// report out-of-sync -- murmur.test.js pins our port against the real
// `murmurhash` npm package (the same package the crdt workspace depends on).

import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { describe, it } from 'node:test';

import { diff, emptyTrie, insert, prune } from '../src/merkle.js';
import { murmurV3 } from '../src/murmur.js';
import { parseTimestamp, timestampToString } from '../src/timestamp.js';

const require = createRequire('/home/ubuntu/repos/finance/package.json');
const realMurmur = require('murmurhash');

describe('murmurV3 port', () => {
  const vectors = [
    '',
    'a',
    'abc',
    '1970-01-01T00:00:00.000Z-0000-0000000000000000',
    '2026-12-06T12:00:00.000Z-0001-ABCDEF1234567890',
    '2026-12-06T12:00:00.123Z-FFFF-FFFFFFFFFFFFFFFF',
    'x'.repeat(4),
    'y'.repeat(5),
    'The quick brown fox jumps over the lazy dog',
  ];
  for (const v of vectors) {
    it(`matches murmurhash package for ${JSON.stringify(v).slice(0, 40)}`, () => {
      assert.equal(murmurV3(v, undefined), realMurmur.v3(v));
    });
  }
});

describe('timestamps', () => {
  it('round-trips toString/parse', () => {
    const s = timestampToString({
      millis: 1765022400123,
      counter: 1,
      node: 'ABC',
    });
    assert.equal(s, '2025-12-06T12:00:00.123Z-0001-0000000000000ABC');
    const p = parseTimestamp(s);
    assert.deepEqual(
      { millis: p.millis, counter: p.counter, node: p.node },
      { millis: 1765022400123, counter: 1, node: '0000000000000ABC' },
    );
  });

  it('rejects garbage', () => {
    assert.equal(parseTimestamp('nope'), null);
    assert.equal(parseTimestamp(''), null);
    assert.equal(parseTimestamp(null), null);
    assert.equal(parseTimestamp('2026-12-06T12:00:00.123Z-10000-ABC'), null); // counter > 0xFFFF
    assert.equal(parseTimestamp('1969-01-01T00:00:00.000Z-0000-ABC'), null); // negative millis
  });
});

describe('merkle trie', () => {
  it('empty tries diff to null; insert/prune is stable', () => {
    assert.equal(diff({}, {}), null);
    const t1 = parseTimestamp('2026-12-06T12:00:00.000Z-0001-AAAAAAAAAAAAAAAA');
    const t2 = parseTimestamp('2026-12-06T12:00:01.000Z-0002-BBBBBBBBBBBBBBBB');
    let trie = emptyTrie();
    trie = insert(
      trie,
      t1.millis,
      '2026-12-06T12:00:00.000Z-0001-AAAAAAAAAAAAAAAA',
    );
    trie = insert(
      trie,
      t2.millis,
      '2026-12-06T12:00:01.000Z-0002-BBBBBBBBBBBBBBBB',
    );
    trie = prune(trie);
    assert.ok(typeof trie.hash === 'number' && trie.hash !== 0);
    // Same inserts in any order converge to the same hash (xor).
    let other = emptyTrie();
    other = insert(
      other,
      t2.millis,
      '2026-12-06T12:00:01.000Z-0002-BBBBBBBBBBBBBBBB',
    );
    other = insert(
      other,
      t1.millis,
      '2026-12-06T12:00:00.000Z-0001-AAAAAAAAAAAAAAAA',
    );
    other = prune(other);
    assert.equal(other.hash, trie.hash);
    assert.equal(diff(trie, other), null);
  });
});
