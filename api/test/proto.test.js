// Minimal-protobuf unit tests: encode/decode round-trips, proto3 default
// omission, and unknown-field skipping (forward compat with newer clients).

import assert from 'node:assert/strict';
import { describe, it } from 'node:test';

import {
  decodeSyncRequest,
  decodeSyncResponse,
  encodeMessage,
  encodeSyncRequest,
  encodeSyncResponse,
  writeVarint,
} from '../src/proto.js';

describe('protobuf codec', () => {
  it('round-trips a sync request with messages', () => {
    const content = encodeMessage({
      dataset: 'accounts',
      row: 'abc',
      column: 'name',
      value: 'Checking',
    });
    const bytes = encodeSyncRequest({
      messages: [
        {
          timestamp: '2026-12-06T12:00:00.000Z-0001-AAAAAAAAAAAAAAAA',
          isEncrypted: false,
          content,
        },
      ],
      fileId: 'file1',
      groupId: 'group1',
      keyId: '',
      since: '1970-01-01T00:00:00.000Z-0000-0000000000000000',
    });
    const req = decodeSyncRequest(bytes);
    assert.equal(req.fileId, 'file1');
    assert.equal(req.groupId, 'group1');
    assert.equal(req.keyId, '');
    assert.equal(req.since, '1970-01-01T00:00:00.000Z-0000-0000000000000000');
    assert.equal(req.messages.length, 1);
    assert.equal(
      req.messages[0].timestamp,
      '2026-12-06T12:00:00.000Z-0001-AAAAAAAAAAAAAAAA',
    );
    assert.equal(req.messages[0].isEncrypted, false);
    assert.deepEqual(
      Buffer.from(req.messages[0].content),
      Buffer.from(content),
    );
  });

  it('round-trips a sync response with merkle', () => {
    const bytes = encodeSyncResponse({ messages: [], merkle: '{"hash":42}' });
    const res = decodeSyncResponse(bytes);
    assert.deepEqual(res.messages, []);
    assert.equal(res.merkle, '{"hash":42}');
  });

  it('skips unknown fields', () => {
    const known = encodeSyncRequest({
      messages: [],
      fileId: 'f',
      groupId: 'g',
      since: 's',
    });
    // Unknown field 9 (LEN) + unknown varint field 10.
    const out = [...known];
    writeVarint(out, (9 << 3) | 2);
    writeVarint(out, 3);
    out.push(1, 2, 3);
    writeVarint(out, (10 << 3) | 0);
    writeVarint(out, 123);
    const req = decodeSyncRequest(Uint8Array.from(out));
    assert.equal(req.fileId, 'f');
    assert.equal(req.groupId, 'g');
  });

  it('rejects truncated input', () => {
    assert.throws(() => decodeSyncRequest(Uint8Array.from([0x0a])));
  });
});
