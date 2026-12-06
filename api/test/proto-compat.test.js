// Wire-compat against the real @actual-app/crdt protobuf-ts implementation.
// Skips unless the package is resolvable (it is NOT a dependency of api/ --
// install it in a scratch dir and point NODE_PATH at it):
//   mkdir -p /tmp/crdt-check && cd /tmp/crdt-check && npm i @actual-app/crdt
//   cd /path/to/dollarden/api   # <-- back to api/: the glob below is
//     relative, and running it from the scratch dir silently matches zero
//     test files, so `node --test` would report a vacuous pass.
//   NODE_PATH=/tmp/crdt-check/node_modules node --test test/proto-compat.test.js
// (Or set CRDT_LIB_PATH to the scratch dir.) Without it, this file skips and
// the zero-dep unit tests in proto.test.js still run.

import assert from 'node:assert/strict';
import { describe, it } from 'node:test';

import {
  decodeSyncRequest,
  decodeSyncResponse,
  encodeSyncRequest,
  encodeSyncResponse,
} from '../src/proto.js';

let crdt = null;
try {
  // createRequire uses CJS resolution, which honors NODE_PATH (plain ESM
  // import() does not). CRDT_LIB_PATH can point at a scratch install dir.
  const { createRequire } = await import('node:module');
  const roots =
    process.env.CRDT_LIB_PATH != null ? [process.env.CRDT_LIB_PATH] : undefined;
  const req =
    roots != null
      ? createRequire(roots[0] + '/package.json')
      : createRequire(import.meta.url);
  crdt = req('@actual-app/crdt');
} catch {
  crdt = null;
}

(describe ? describe : () => {})(
  'protobuf wire-compat with @actual-app/crdt',
  { skip: !crdt && 'requires @actual-app/crdt (see file header)' },
  () => {
    it('real encode -> shim decode', () => {
      const req = crdt.create(crdt.SyncRequestSchema, {
        fileId: 'f1',
        groupId: 'g1',
        keyId: '',
        since: '1970-01-01T00:00:00.000Z-0000-0000000000000000',
      });
      req.messages.push(
        crdt.create(crdt.MessageEnvelopeSchema, {
          timestamp: '2026-01-01T00:00:00.000Z-0001-AAAAAAAAAAAAAAAA',
          isEncrypted: false,
          content: new Uint8Array([10, 3, 102, 111, 111]),
        }),
      );
      const mine = decodeSyncRequest(
        crdt.toBinary(crdt.SyncRequestSchema, req),
      );
      assert.equal(mine.fileId, 'f1');
      assert.equal(mine.messages.length, 1);
      assert.deepEqual(
        Buffer.from(mine.messages[0].content),
        Buffer.from([10, 3, 102, 111, 111]),
      );
    });

    it('shim encode -> real decode (request + response)', () => {
      const bytes = encodeSyncRequest({
        messages: [
          {
            timestamp: '2026-01-01T00:00:01.000Z-0002-BBBBBBBBBBBBBBBB',
            isEncrypted: true,
            content: new Uint8Array([1, 2, 3]),
          },
        ],
        fileId: 'f2',
        groupId: 'g2',
        keyId: 'k',
        since: 's',
      });
      const back = crdt.fromBinary(crdt.SyncRequestSchema, bytes);
      assert.equal(back.fileId, 'f2');
      assert.equal(back.messages[0].isEncrypted, true);

      const resBack = crdt.fromBinary(
        crdt.SyncResponseSchema,
        encodeSyncResponse({ messages: [], merkle: '{"hash":6}' }),
      );
      assert.equal(resBack.merkle, '{"hash":6}');
      assert.equal(
        decodeSyncResponse(
          crdt.toBinary(
            crdt.SyncResponseSchema,
            crdt.create(crdt.SyncResponseSchema, { merkle: '{"hash":5}' }),
          ),
        ).merkle,
        '{"hash":5}',
      );
    });
  },
);
