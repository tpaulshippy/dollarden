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
