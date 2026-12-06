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

export function writeVarint(out, value) {
  let v = value >>> 0;
  while (v > 0x7f) {
    out.push((v & 0x7f) | 0x80);
    v >>>= 7;
  }
  out.push(v & 0x7f);
}

function writeTag(out, fieldNo, wireType) {
  writeVarint(out, (fieldNo << 3) | wireType);
}

function writeLenBytes(out, bytes) {
  writeVarint(out, bytes.length);
  for (let i = 0; i < bytes.length; i++) out.push(bytes[i]);
}

function writeString(out, fieldNo, value) {
  if (value === '' || value == null) return; // proto3: omit defaults
  writeTag(out, fieldNo, WIRE_LEN);
  writeLenBytes(out, textEncoder.encode(value));
}

function writeBool(out, fieldNo, value) {
  if (!value) return; // proto3: omit false
  writeTag(out, fieldNo, WIRE_VARINT);
  writeVarint(out, 1);
}

function writeMessage(out, fieldNo, bytes) {
  writeTag(out, fieldNo, WIRE_LEN);
  writeLenBytes(out, bytes);
}

function finish(out) {
  return Uint8Array.from(out);
}

// message Message { string dataset = 1; string row = 2; string column = 3; string value = 4; }
// (Used only inside tests/helpers; the server treats content as opaque bytes.)
export function encodeMessage({ dataset, row, column, value }) {
  const out = [];
  writeString(out, 1, dataset);
  writeString(out, 2, row);
  writeString(out, 3, column);
  writeString(out, 4, value);
  return finish(out);
}

// message MessageEnvelope { string timestamp = 1; bool isEncrypted = 2; bytes content = 3; }
export function encodeMessageEnvelope({ timestamp, isEncrypted, content }) {
  const out = [];
  writeString(out, 1, timestamp);
  writeBool(out, 2, isEncrypted);
  if (content && content.length > 0) {
    writeTag(out, 3, WIRE_LEN);
    writeLenBytes(out, content);
  }
  return finish(out);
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
  const out = [];
  for (const m of messages) {
    writeMessage(out, 1, encodeMessageEnvelope(m));
  }
  writeString(out, 2, fileId);
  writeString(out, 3, groupId);
  writeString(out, 5, keyId);
  writeString(out, 6, since);
  return finish(out);
}

// message SyncResponse { repeated MessageEnvelope messages = 1; string merkle = 2; }
export function encodeSyncResponse({ messages = [], merkle }) {
  const out = [];
  for (const m of messages) {
    writeMessage(out, 1, encodeMessageEnvelope(m));
  }
  writeString(out, 2, merkle);
  return finish(out);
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
      if (shift > 35) throw new Error('varint overflow');
    }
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
      this.varint();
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
