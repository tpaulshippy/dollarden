// Validation contract tests: every error string the unmodified web client
// switches on must stay byte-identical to upstream, and every branch of both
// validators must be pinned (previously only three of the five error strings
// were hit, through sync.test.js).

import assert from 'node:assert/strict';
import { describe, it } from 'node:test';

import {
  isValidFileId,
  isValidGroupId,
  rowToFile,
  SYNC_FORMAT_VERSION,
  validateSyncedFile,
  validateUploadedFile,
} from '../src/validation.js';

function file(over = {}) {
  return {
    groupId: 'g1',
    syncVersion: 2,
    encryptMeta: null,
    encryptKeyId: null,
    ...over,
  };
}

describe('validateSyncedFile', () => {
  it('rejects old or missing sync versions', () => {
    assert.equal(validateSyncedFile('g1', null, file({ syncVersion: 1 })), 'file-old-version');
    assert.equal(validateSyncedFile('g1', null, file({ syncVersion: null })), 'file-old-version');
    assert.equal(
      validateSyncedFile('g1', null, file({ syncVersion: SYNC_FORMAT_VERSION })),
      null,
    );
  });

  it('requires an uploaded group', () => {
    assert.equal(validateSyncedFile('g1', null, file({ groupId: null })), 'file-needs-upload');
  });

  it('rejects metadata that names no key against an unset key', () => {
    // encryptMeta '{}' parses to keyId `undefined`, which must NOT pass as
    // "valid unencrypted" via a nullish fallback -- the metadata does not
    // identify a key, so the file state is inconsistent.
    assert.equal(
      validateSyncedFile('g1', null, file({ encryptMeta: '{}' })),
      'file-key-mismatch',
    );
  });

  it('accepts matching or jointly-absent keys', () => {
    assert.equal(validateSyncedFile('g1', null, file()), null);
    assert.equal(
      validateSyncedFile(
        'g1',
        'k',
        file({ encryptMeta: JSON.stringify({ keyId: 'k' }), encryptKeyId: 'k' }),
      ),
      null,
    );
  });

  it('rejects group and key drift', () => {
    assert.equal(validateSyncedFile('other', null, file()), 'file-has-reset');
    assert.equal(validateSyncedFile('g1', 'other', file()), 'file-has-new-key');
    assert.equal(
      validateSyncedFile(
        'g1',
        'k2',
        file({ encryptMeta: JSON.stringify({ keyId: 'k1' }), encryptKeyId: 'k1' }),
      ),
      'file-has-new-key',
    );
  });

  it('accepts the :email side channel as the same file, rejects others', () => {
    // The dedicated email message group is not a reset: envelope-aware
    // clients sync it explicitly through the same POST /sync path.
    assert.equal(validateSyncedFile('g1:email', null, file()), null);
    assert.equal(validateSyncedFile('g2:email', null, file()), 'file-has-reset');
    assert.equal(validateSyncedFile('other', null, file()), 'file-has-reset');
  });
});

describe('validateUploadedFile', () => {
  it('allows a first upload unconditionally', () => {
    assert.equal(validateUploadedFile(null, null, null), null);
  });

  it('rejects group and key drift like the sync validator', () => {
    assert.equal(validateUploadedFile('other', null, file()), 'file-has-reset');
    assert.equal(validateUploadedFile('g1', 'other', file()), 'file-has-new-key');
    assert.equal(
      validateUploadedFile(
        'g1',
        null,
        file({ encryptMeta: JSON.stringify({ keyId: 'k' }), encryptKeyId: 'k' }),
      ),
      'file-has-new-key',
    );
    assert.equal(validateUploadedFile('g1', null, file()), null);
  });
});

describe('file/group id checks and row mapping', () => {
  it('accepts upstream-style ids and rejects the rest', () => {
    assert.equal(isValidFileId('budget1'), true);
    assert.equal(isValidFileId('a-b_c9'), true);
    assert.equal(isValidFileId(''), false);
    assert.equal(isValidFileId('has space'), false);
    assert.equal(isValidFileId('has/slash'), false);
    assert.equal(isValidFileId(null), false);
    assert.equal(isValidFileId(42), false);
    assert.equal(isValidGroupId('group-1'), true);
    assert.equal(isValidGroupId(''), false);
  });

  it('maps rows and passes null through', () => {
    assert.equal(rowToFile(null), null);
    const mapped = rowToFile({
      id: 'f',
      group_id: 'g',
      sync_version: 2,
      name: 'n',
      encrypt_meta: null,
      encrypt_key_id: null,
      encrypt_salt: null,
      encrypt_test: null,
      owner: 'u',
      deleted: 1,
    });
    assert.equal(mapped.id, 'f');
    assert.equal(mapped.groupId, 'g');
    assert.equal(mapped.deleted, 1);
  });
});
