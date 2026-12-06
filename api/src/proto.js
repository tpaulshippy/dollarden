// Minimal protobuf codec for packages/crdt/src/proto/sync.proto (proto3).
// Supports exactly the field types the sync protocol uses (string, bytes,
// bool, nested/repeated messages) with forward-compatible unknown-field
// skipping. Zero dependencies; works in Workers and in node:test.
// Cross-checked against @actual-app/crdt's protobuf-ts implementation in
// api/test/proto-compat.test.js.

const textEncoder = new TextEncoder();
const textDecoder = new TextDecoder();

const WIRE_VARINT = 0;
const WIRE_64BIT = 1;
const WIRE_LEN = 2;
const WIRE_32BIT = 5;

// Byte-at-a-time `Array.push` costs ~40ns + 8B heap per output byte: a
// ~2MB sync response took ~60ms CPU (6x the Free-tier 10ms budget) and a
// ~20MB one needed ~170MB heap (over the 128MB isolate limit). Writer is a
// growable buffer (amortized O(1) append, one exact-size copy in finish).
class Writer {
  constructor() {
    this.buf = new Uint8Array(64);
    this.len = 0;
  }

  grow(need) {
    if (this.len + need <= this.buf.length) return;
    let cap = this.buf.length * 2;
    while (cap < this.len + need) cap *= 2;
    const next = new Uint8Array(cap);
    next.set(this.buf.subarray(0, this.len));
    this.buf = next;
  }

  byte(b) {
    this.grow(1);
    this.buf[this.len++] = b;
  }

  varint(value) {
    let v = value >>> 0;
    while (v > 0x7f) {
      this.byte((v & 0x7f) | 0x80);
      v >>>= 7;
    }
    this.byte(v & 0x7f);
  }

  bytes(arr) {
    this.grow(arr.length);
    this.buf.set(arr, this.len);
    this.len += arr.length;
  }

  finish() {
    return this.buf.slice(0, this.len);
  }
}

export function writeVarint(out, value) {
  // Small-encoding helper kept for tests that hand-build unknown fields;
  // the encoders below use Writer (see above) instead of pushing per byte.
  let v = value >>> 0;
  while (v > 0x7f) {
    out.push((v & 0x7f) | 0x80);
    v >>>= 7;
  }
  out.push(v & 0x7f);
}

function writeTag(w, fieldNo, wireType) {
  w.varint((fieldNo << 3) | wireType);
}

function writeLenBytes(w, bytes) {
  w.varint(bytes.length);
  w.bytes(bytes);
}

function writeString(w, fieldNo, value) {
  if (value === '' || value == null) return; // proto3: omit defaults
  writeTag(w, fieldNo, WIRE_LEN);
  writeLenBytes(w, textEncoder.encode(value));
}

function writeBool(w, fieldNo, value) {
  if (!value) return; // proto3: omit false
  writeTag(w, fieldNo, WIRE_VARINT);
  w.varint(1);
}

function writeMessage(w, fieldNo, bytes) {
  writeTag(w, fieldNo, WIRE_LEN);
  writeLenBytes(w, bytes);
}

// message Message { string dataset = 1; string row = 2; string column = 3; string value = 4; }
// (Used only inside tests/helpers; the server treats content as opaque bytes.)
export function encodeMessage({ dataset, row, column, value }) {
  const w = new Writer();
  writeString(w, 1, dataset);
  writeString(w, 2, row);
  writeString(w, 3, column);
  writeString(w, 4, value);
  return w.finish();
}

// message MessageEnvelope { string timestamp = 1; bool isEncrypted = 2; bytes content = 3; }
export function encodeMessageEnvelope({ timestamp, isEncrypted, content }) {
  const w = new Writer();
  writeString(w, 1, timestamp);
  writeBool(w, 2, isEncrypted);
  if (content && content.length > 0) {
    writeTag(w, 3, WIRE_LEN);
    writeLenBytes(w, content);
  }
  return w.finish();
}

// message SyncRequest { repeated MessageEnvelope messages = 1; string fileId = 2;
//   string groupId = 3; string keyId = 5; string since = 6; }
export function encodeSyncRequest({
  messages = [],
  fileId,
  groupId,
  keyId,
  since,
}) {
  const w = new Writer();
  for (const m of messages) {
    writeMessage(w, 1, encodeMessageEnvelope(m));
  }
  writeString(w, 2, fileId);
  writeString(w, 3, groupId);
  writeString(w, 5, keyId);
  writeString(w, 6, since);
  return w.finish();
}

// message SyncResponse { repeated MessageEnvelope messages = 1; string merkle = 2; }
export function encodeSyncResponse({ messages = [], merkle }) {
  const w = new Writer();
  for (const m of messages) {
    writeMessage(w, 1, encodeMessageEnvelope(m));
  }
  writeString(w, 2, merkle);
  return w.finish();
}

class Reader {
  constructor(bytes) {
    this.buf = bytes;
    this.pos = 0;
  }

  eof() {
    return this.pos >= this.buf.length;
  }

  varint() {
    let shift = 0;
    let result = 0;
    while (true) {
      if (this.pos >= this.buf.length) throw new Error('truncated varint');
      const b = this.buf[this.pos++];
      result |= (b & 0x7f) << shift;
      if ((b & 0x80) === 0) return result >>> 0;
      shift += 7;
      // A 32-bit varint is at most 5 bytes; the 6th continuation byte
      // would read at shift 35, where `<<` wraps mod 32 and silently
      // decodes a wrong length instead of throwing.
      if (shift >= 35) throw new Error('varint overflow');
    }
  }

  // Bounded 64-bit varint for SKIPPING unknown fields only: a future uint64
  // field legitimately encodes to 6-10 bytes, which varint() above must
  // reject (it guards 32-bit lengths against misallocation). Uses arithmetic
  // instead of `<<` so shifts past 32 do not wrap. Throws past 10 bytes (the
  // protobuf hard limit) so a corrupt stream cannot spin the skipper.
  varint64() {
    let result = 0;
    for (let i = 0; i < 10; i++) {
      if (this.pos >= this.buf.length) throw new Error('truncated varint');
      const b = this.buf[this.pos++];
      result += (b & 0x7f) * 2 ** (7 * i);
      if ((b & 0x80) === 0) return result;
    }
    throw new Error('varint overflow');
  }

  lenBytes() {
    const len = this.varint();
    if (this.pos + len > this.buf.length) throw new Error('truncated field');
    const slice = this.buf.subarray(this.pos, this.pos + len);
    this.pos += len;
    return slice;
  }

  string() {
    return textDecoder.decode(this.lenBytes());
  }

  skip(wireType) {
    if (wireType === WIRE_VARINT) {
      // Unknown fields may be uint64 (up to 10 bytes): skip with the
      // 64-bit-safe reader, not the 32-bit length guard.
      this.varint64();
    } else if (wireType === WIRE_64BIT) {
      this.pos += 8;
    } else if (wireType === WIRE_LEN) {
      this.lenBytes();
    } else if (wireType === WIRE_32BIT) {
      this.pos += 4;
    } else {
      throw new Error(`unsupported wire type ${wireType}`);
    }
    if (this.pos > this.buf.length) throw new Error('truncated field');
  }
}

function decodeEnvelope(bytes) {
  const r = new Reader(bytes);
  const msg = { timestamp: '', isEncrypted: false, content: new Uint8Array(0) };
  while (!r.eof()) {
    const tag = r.varint();
    const field = tag >>> 3;
    const wire = tag & 7;
    if (field === 1 && wire === WIRE_LEN) msg.timestamp = r.string();
    else if (field === 2 && wire === WIRE_VARINT)
      msg.isEncrypted = r.varint() !== 0;
    else if (field === 3 && wire === WIRE_LEN) msg.content = r.lenBytes();
    else r.skip(wire);
  }
  return msg;
}

// Returns { messages, fileId, groupId, keyId, since } with keyId/since
// defaulting to '' when absent (proto3 defaults).
export function decodeSyncRequest(bytes) {
  const r = new Reader(
    bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes),
  );
  const req = { messages: [], fileId: '', groupId: '', keyId: '', since: '' };
  while (!r.eof()) {
    const tag = r.varint();
    const field = tag >>> 3;
    const wire = tag & 7;
    if (field === 1 && wire === WIRE_LEN) {
      req.messages.push(decodeEnvelope(r.lenBytes()));
    } else if (field === 2 && wire === WIRE_LEN) req.fileId = r.string();
    else if (field === 3 && wire === WIRE_LEN) req.groupId = r.string();
    else if (field === 5 && wire === WIRE_LEN) req.keyId = r.string();
    else if (field === 6 && wire === WIRE_LEN) req.since = r.string();
    else r.skip(wire);
  }
  return req;
}

export function decodeSyncResponse(bytes) {
  const r = new Reader(
    bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes),
  );
  const res = { messages: [], merkle: '' };
  while (!r.eof()) {
    const tag = r.varint();
    const field = tag >>> 3;
    const wire = tag & 7;
    if (field === 1 && wire === WIRE_LEN) {
      res.messages.push(decodeEnvelope(r.lenBytes()));
    } else if (field === 2 && wire === WIRE_LEN) res.merkle = r.string();
    else r.skip(wire);
  }
  return res;
}
