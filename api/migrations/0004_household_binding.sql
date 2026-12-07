-- Dollar Den blind E2E sync: bind devices to households (invite-code enrollment).
-- Additive: no existing table is altered. New tables only, so the deploy
-- job's replay-everything rule holds (CREATE ... IF NOT EXISTS, no seeds).
--
-- Why new tables instead of ALTER TABLE devices ADD COLUMN household_hash?
-- ALTER ... ADD COLUMN has no IF NOT EXISTS in SQLite/D1: it applies once,
-- then fails on every later deploy replay (duplicate column) and breaks the
-- deploy job. A fresh table with IF NOT EXISTS applies cleanly on both new
-- and existing DBs. Logically device_households.household_hash IS
-- devices.household_hash (one row per device); physically it lives beside
-- devices so 0001-0003 stay untouched.
--
--   device_households <- enrollment binding: which 64-hex household hash a
--                        device may write. PUT rejects any signed device
--                        whose binding != the :hash path param (403), so a
--                        device enrolled for household A can never write
--                        household B even when it learns B's hash. (DELETE is
--                        gone entirely -- 410 -- so it needs no gate.)
--   household_invites <- single-use, 24h server invite codes. The first
--                        device to claim a household binds openly (no invite
--                        exists to mint one with); every later join, and every
--                        household switch, consumes an invite minted by a
--                        device already bound to that household.

CREATE TABLE IF NOT EXISTS device_households (
  device_id TEXT PRIMARY KEY,
  household_hash TEXT NOT NULL,
  bound_at INTEGER NOT NULL DEFAULT (unixepoch())
);

CREATE TABLE IF NOT EXISTS household_invites (
  code TEXT PRIMARY KEY,
  household_hash TEXT NOT NULL,
  created_by TEXT NOT NULL,
  created_at INTEGER NOT NULL DEFAULT (unixepoch()),
  -- Unix seconds; enforced in SQL (unixepoch() + 86400) so expiry never
  -- depends on which clock a test or caller passes in.
  expires_at INTEGER NOT NULL,
  used_at INTEGER NULL,
  used_by TEXT NULL
);
CREATE INDEX IF NOT EXISTS idx_household_invites_household
  ON household_invites (household_hash, used_at);
