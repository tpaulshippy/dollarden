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

  it('omits proto3 defaults from the encoded bytes', () => {
    // Round-tripping cannot catch this: the decoder initializes keyId/since
    // to '' identically, so an encoder that wrote empty strings would still
    // pass. Assert the exact bytes: field 5 (keyId), field 6 (since),
    // envelope field 2 (isEncrypted=false) and empty content must be absent.
    const stamp = '2026-12-06T12:00:00.000Z-0001-AAAAAAAAAAAAAAAA';
    const bytes = encodeSyncRequest({
      messages: [{ timestamp: stamp, isEncrypted: false, content: new Uint8Array(0) }],
      fileId: 'f',
      groupId: 'g',
      keyId: '',
      since: '',
    });
    const stampBytes = Buffer.from(stamp, 'utf8');
    const envelope = Buffer.concat([
      Buffer.from([0x0a, stampBytes.length]), // field 1: timestamp
      stampBytes,
    ]);
    const expected = Buffer.concat([
      Buffer.from([0x0a, envelope.length]), // field 1: message
      envelope,
      Buffer.from([0x12, 0x01, 0x66]), // field 2: fileId 'f'
      Buffer.from([0x1a, 0x01, 0x67]), // field 3: groupId 'g'
      // No field 5, no field 6.
    ]);
    assert.deepEqual(Buffer.from(bytes), expected);
    const req = decodeSyncRequest(bytes);
    assert.equal(req.keyId, '');
    assert.equal(req.since, '');
    assert.equal(req.messages[0].isEncrypted, false);
  });

  it('rejects a 6-byte varint instead of decoding a wrong length', () => {
    // 6 continuation bytes: the old `shift > 35` guard read the 6th byte at
    // shift 35, where `<<` wraps mod 32 and produced a corrupt length.
    const bad = Uint8Array.from([0x0a, 0x80, 0x80, 0x80, 0x80, 0x80, 0x01]);
    assert.throws(() => decodeSyncRequest(bad), /varint overflow/);
  });

  it('skips unknown 64-bit varints but still rejects corrupt ones', () => {
    // A future uint64 field legitimately encodes to 6-10 bytes: unknown
    // wire-type-0 fields must skip with the 64-bit reader, not the 32-bit
    // length guard (which would 500 a valid newer-client message).
    const known = encodeSyncRequest({ messages: [], fileId: 'f' });
    const out = [...known];
    writeVarint(out, (11 << 3) | 0); // unknown varint field 11
    for (let i = 0; i < 5; i++) out.push(0x80);
    out.push(0x01); // 6-byte value
    const req = decodeSyncRequest(Uint8Array.from(out));
    assert.equal(req.fileId, 'f');
    // Past the 10-byte protobuf limit the skipper still throws.
    const corrupt = [...known];
    writeVarint(corrupt, (11 << 3) | 0);
    for (let i = 0; i < 11; i++) corrupt.push(0x80);
    assert.throws(() => decodeSyncRequest(Uint8Array.from(corrupt)), /varint overflow/);
  });

  it('round-trips a large payload through the growable writer', () => {
    // Exercises Writer growth past the initial 64-byte buffer.
    const content = new Uint8Array(200_000).fill(7);
    const bytes = encodeSyncRequest({
      messages: [
        {
          timestamp: '2026-12-06T12:00:00.000Z-0001-AAAAAAAAAAAAAAAA',
          isEncrypted: true,
          content,
        },
      ],
      fileId: 'f',
      groupId: 'g',
      keyId: 'k',
      since: 's',
    });
    const req = decodeSyncRequest(bytes);
    assert.equal(req.messages.length, 1);
    assert.deepEqual(
      Buffer.from(req.messages[0].content),
      Buffer.from(content),
    );
    assert.equal(req.messages[0].isEncrypted, true);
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
