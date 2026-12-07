-- Dollar Den blind E2E sync (keep-cooking style) + Ed25519 device enrollment.
-- Additive: no existing table is altered. The server is blind: it never
-- recomputes household hashes or decrypts envelopes -- it only checks
-- `householdHash === :hash` path param and stores opaque routing JSON.
--
--   devices       <- Ed25519 device identities (raw 32B public key, b64)
--   e2e_envelopes <- opaque outbox envelopes per (household_hash, id), LWW on
--                    updated_at (ISO8601 strings sort lexicographically)

CREATE TABLE IF NOT EXISTS devices (
  device_id TEXT PRIMARY KEY,
  public_key TEXT NOT NULL,
  display_name TEXT NOT NULL DEFAULT '',
  revoked_at INTEGER NULL,
  -- Last accepted x-device-ts (unix millis). The replay guard requires every
  -- signed request's ts to strictly exceed this value and advances it on
  -- success, so a captured request can never be replayed.
  -- NOTE: kept inline in CREATE TABLE (not a separate ALTER) because this
  -- file is unreleased -- it has never applied to production, so no existing
  -- DB needs a migration, and a bare ALTER TABLE ... ADD COLUMN would fail
  -- on replay (duplicate column) and break the deploy job's replay-everything
  -- rule (see .github/workflows/nickel-note-api.yml).
  last_seen_ts INTEGER NOT NULL DEFAULT 0,
  created_at INTEGER NOT NULL DEFAULT (unixepoch())
);

CREATE TABLE IF NOT EXISTS e2e_envelopes (
  household_hash TEXT NOT NULL,
  id TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  device_id TEXT NOT NULL DEFAULT '',
  deleted INTEGER NOT NULL DEFAULT 0,
  header TEXT NOT NULL,
  nonce TEXT NOT NULL,
  ciphertext TEXT NOT NULL,
  PRIMARY KEY (household_hash, id)
);
CREATE INDEX IF NOT EXISTS idx_e2e_household_updated ON e2e_envelopes (household_hash, updated_at);
