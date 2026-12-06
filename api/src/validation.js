// File/sync validation -- port of
// packages/sync-server/src/app-sync/validation.ts. Kept behavior-identical
// so the unmodified web client sees the same error strings.

// Internal sync-message format version (must match loot-core's
// SYNC_FORMAT_VERSION = 2).
export const SYNC_FORMAT_VERSION = 2;

// Dollar Den extension (no upstream equivalent): email-alert envelopes live
// in a dedicated per-file message group (`<groupId>:email`) so unmodified
// clients syncing the file's own group never see opaque envelopes they would
// fail to decode/apply. The envelope-aware (Phase 2) client syncs the
// suffixed group explicitly through the same POST /sync path.
// `validation.js` is the single source of this suffix: `api/src/email.js`
// imports and re-exports it, so there is no second copy to keep in sync.
export const EMAIL_GROUP_SUFFIX = ':email';

export function validateSyncedFile(groupId, keyId, currentFile) {
  const syncVersion =
    currentFile.syncVersion == null ? null : Number(currentFile.syncVersion);
  if (syncVersion == null || syncVersion < SYNC_FORMAT_VERSION) {
    return 'file-old-version';
  }

  if (currentFile.groupId == null) {
    return 'file-needs-upload';
  }

  // No `?? null`: when encryptMeta names no key (`'{}'`) the parsed keyId
  // stays `undefined`, which mismatches the stored key (null when unset) and
  // is rejected -- a missing keyId must not pass as "valid unencrypted".
  const uploadedKeyId = currentFile.encryptMeta
    ? JSON.parse(currentFile.encryptMeta).keyId
    : null;
  if (uploadedKeyId !== currentFile.encryptKeyId) {
    return 'file-key-mismatch';
  }

  if (groupId !== currentFile.groupId) {
    // The email message group is a side channel of the same file, not a
    // reset: accept `<groupId>:email` alongside the file's own group.
    const isEmailGroup =
      currentFile.groupId != null &&
      groupId === `${currentFile.groupId}${EMAIL_GROUP_SUFFIX}`;
    if (!isEmailGroup) return 'file-has-reset';
  }

  if (keyId !== currentFile.encryptKeyId) {
    return 'file-has-new-key';
  }

  return null;
}

export function validateUploadedFile(groupId, keyId, currentFile) {
  if (!currentFile) {
    return null;
  }
  if (groupId !== currentFile.groupId) {
    return 'file-has-reset';
  }

  if (keyId !== currentFile.encryptKeyId) {
    return 'file-has-new-key';
  }

  return null;
}

const ID_REGEX = /^[a-zA-Z0-9_-]+$/;

export function isValidFileId(id) {
  return typeof id === 'string' && ID_REGEX.test(id);
}

export function isValidGroupId(id) {
  return typeof id === 'string' && ID_REGEX.test(id);
}

export function rowToFile(row) {
  if (!row) return null;
  return {
    id: row.id,
    groupId: row.group_id,
    syncVersion: row.sync_version,
    name: row.name,
    encryptMeta: row.encrypt_meta,
    encryptKeyId: row.encrypt_key_id,
    encryptSalt: row.encrypt_salt,
    encryptTest: row.encrypt_test,
    owner: row.owner,
    deleted: row.deleted,
  };
}
