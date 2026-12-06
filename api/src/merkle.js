// Merkle trie -- direct port of packages/crdt/src/crdt/merkle.ts.
// The server keeps one pruned trie per sync group (JSON in merkle_nodes),
// inserts each accepted message timestamp, and returns it so the client's
// `merkle.diff(server, local)` converges. Logic is verbatim upstream.

import { hashTimestamp } from './timestamp.js';

export function emptyTrie() {
  return { hash: 0 };
}

function isNodeKey(input) {
  return input === '0' || input === '1' || input === '2';
}

export function getKeys(trie) {
  return Object.keys(trie).filter(isNodeKey);
}

export function keyToTimestamp(key) {
  const fullkey = key + '0'.repeat(16 - key.length);
  return parseInt(fullkey, 3) * 1000 * 60;
}

export function insert(trie, timestampMillis, timestampText) {
  const hash = hashTimestamp(timestampText);
  const key = Math.floor(timestampMillis / 1000 / 60).toString(3);
  const next = Object.assign({}, trie, { hash: (trie.hash || 0) ^ hash });
  return insertKey(next, key, hash);
}

function insertKey(trie, key, hash) {
  if (key.length === 0) {
    return trie;
  }
  const c = key[0];
  const t = isNodeKey(c) ? trie[c] : undefined;
  const n = t || {};
  return Object.assign({}, trie, {
    [c]: Object.assign({}, n, insertKey(n, key.slice(1), hash), {
      hash: (n.hash || 0) ^ hash,
    }),
  });
}

export function diff(trie1, trie2) {
  if (trie1.hash === trie2.hash) {
    return null;
  }

  let node1 = trie1;
  let node2 = trie2;
  let k = '';

  while (true) {
    const keyset = new Set([...getKeys(node1), ...getKeys(node2)]);
    const keys = [...keyset.values()];
    keys.sort((a, b) => a.localeCompare(b));

    let diffkey = null;

    for (let i = 0; i < keys.length; i++) {
      const key = keys[i];

      const next1 = node1[key];
      const next2 = node2[key];

      if (!next1 || !next2) {
        break;
      }

      if (next1.hash !== next2.hash) {
        diffkey = key;
        break;
      }
    }

    if (!diffkey) {
      return keyToTimestamp(k);
    }

    k += diffkey;
    node1 = node1[diffkey] || emptyTrie();
    node2 = node2[diffkey] || emptyTrie();
  }
}

export function prune(trie, n = 2) {
  if (!trie.hash) {
    return trie;
  }

  const keys = getKeys(trie);
  keys.sort((a, b) => a.localeCompare(b));

  const next = { hash: trie.hash };

  for (const k of keys.slice(-n)) {
    const node = trie[k];

    if (!node) {
      throw new Error(`TrieNode for key ${k} could not be found`);
    }

    next[k] = prune(node, n);
  }

  return next;
}
