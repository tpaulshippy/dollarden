-- Nickel Note Phase 1 D1 schema.
-- Single shared database (D1 free tier caps at 10 DBs / 500MB each), so all
-- tenants share these tables, isolated by user_id / group_id. Mirrors the
-- state kept by actual-server's account.sqlite + per-group *.sqlite files:
--   users/sessions  <- account.sqlite (users, sessions)
--   files           <- account.sqlite (files) + R2 for the blob bytes
--   messages        <- group-*.sqlite messages_binary (changelog)
--   merkle_nodes    <- group-*.sqlite messages_merkles (sync trie cache)
--   server_prefs    <- account.sqlite server_prefs

CREATE TABLE IF NOT EXISTS users (
  id TEXT PRIMARY KEY,
  user_name TEXT NOT NULL DEFAULT '',
  display_name TEXT NOT NULL DEFAULT '',
  password_hash TEXT,
  role TEXT NOT NULL DEFAULT 'ADMIN',
  enabled INTEGER NOT NULL DEFAULT 1,
  owner INTEGER NOT NULL DEFAULT 0,
  created_at INTEGER NOT NULL DEFAULT (unixepoch())
);

CREATE TABLE IF NOT EXISTS sessions (
  token TEXT PRIMARY KEY,
  user_id TEXT NOT NULL REFERENCES users (id),
  expires_at INTEGER NOT NULL,
  auth_method TEXT NOT NULL DEFAULT 'password',
  created_at INTEGER NOT NULL DEFAULT (unixepoch())
);
CREATE INDEX IF NOT EXISTS idx_sessions_user ON sessions (user_id);

CREATE TABLE IF NOT EXISTS files (
  id TEXT PRIMARY KEY,
  group_id TEXT,
  sync_version INTEGER,
  name TEXT NOT NULL DEFAULT '',
  encrypt_meta TEXT,
  encrypt_key_id TEXT,
  encrypt_salt TEXT,
  encrypt_test TEXT,
  owner TEXT REFERENCES users (id),
  deleted INTEGER NOT NULL DEFAULT 0,
  created_at INTEGER NOT NULL DEFAULT (unixepoch())
);
CREATE INDEX IF NOT EXISTS idx_files_owner ON files (owner);
CREATE INDEX IF NOT EXISTS idx_files_group ON files (group_id);

-- Sync changelog. (group_id, timestamp) is the identity; timestamps are
-- HULC strings (`2015-04-24T22:23:42.123Z-1000-<node>`) which sort
-- lexicographically in time order, so `timestamp > ?` is an indexed
-- range scan -- never a full-log read (D1 2MB/50MB caps).
CREATE TABLE IF NOT EXISTS messages (
  group_id TEXT NOT NULL,
  timestamp TEXT NOT NULL,
  is_encrypted INTEGER NOT NULL DEFAULT 0,
  content BLOB NOT NULL,
  PRIMARY KEY (group_id, timestamp)
);

-- Cached pruned merkle trie per sync group (JSON). Rebuilt incrementally
-- on each /sync write; never scanned.
CREATE TABLE IF NOT EXISTS merkle_nodes (
  group_id TEXT PRIMARY KEY,
  merkle TEXT NOT NULL DEFAULT '{}'
);

CREATE TABLE IF NOT EXISTS server_prefs (
  key TEXT PRIMARY KEY,
  value TEXT NOT NULL DEFAULT ''
);
