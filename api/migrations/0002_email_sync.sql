-- Dollar Den Phase 1.5 D1 schema: email-alert bank sync staging.
-- Mirrors tpaulshippy/actual-email-sync spending.db (MIT, same owner):
--   email_parsers      <- email_parsers (regex parser library)
--   email_transactions <- transactions (staged parses)
--   email_transaction_flags <- transaction_flags (issue tracking)
--   email_accounts     <- per-file opt-in (Phase 1 had no cron; this gates it)
--
-- Multi-tenant notes (plan §§2,6): every query is file_id-scoped with a
-- covering index (ready/auth/flags/status probes all hit (file_id, ...)
-- indexes; the hourly cron fans out over an enabled-index probe) -- never a
-- full scan, so staged rows bill only what the hourly cron touches.
-- Confirmed transactions are NEVER applied here as
-- ledger writes; they go through the shim's own POST /sync changelog path
-- in a dedicated per-file `:email` message group (see syncInsertStaged), so
-- unmodified clients syncing the file's own group never see them and
-- E2E/merkle stay correct.

CREATE TABLE IF NOT EXISTS email_parsers (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  -- NULL file_id = global template-library parser shared by all files.
  -- A per-file row (file_id set) with the same name shadows the global for
  -- that file only (loadParsers filters same-name globals, so a per-file
  -- override can never double-stage alongside the library row).
  file_id TEXT,
  name TEXT NOT NULL,
  from_pattern TEXT,
  subject_pattern TEXT,
  merchant_pattern TEXT,
  amount_pattern TEXT,
  card_pattern TEXT,
  account_pattern TEXT,
  date_pattern TEXT,
  transaction_type TEXT NOT NULL DEFAULT 'posted',
  -- Actual Budget account id this parser's transactions belong to.
  account TEXT,
  is_spending INTEGER NOT NULL DEFAULT 1,
  matches_auth_on_card INTEGER NOT NULL DEFAULT 0,
  created_at INTEGER NOT NULL DEFAULT (unixepoch())
);
-- One name per scope: per-file rows shadow same-name globals, so duplicate
-- per-file names would parse/stage the same email twice. (SQLite treats NULL
-- as distinct, so the shared global library is unaffected by this index.)
-- Its leftmost column also serves every file_id lookup, so no single-column
-- index is needed.
CREATE UNIQUE INDEX IF NOT EXISTS idx_email_parsers_scope_name ON email_parsers (file_id, name);

CREATE TABLE IF NOT EXISTS email_transactions (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  file_id TEXT NOT NULL,
  transaction_date TEXT,
  merchant TEXT,
  amount REAL,
  card_last_four TEXT,
  source TEXT,
  email_id TEXT,
  email_subject TEXT,
  transaction_type TEXT NOT NULL DEFAULT 'posted',
  account TEXT,
  matched_auth_id INTEGER,
  matched_posted_id INTEGER,
  -- Idempotency key: sha256(file|account|date|merchant|amount|email).
  -- UNIQUE so reprocessed emails collapse even under cron retries.
  idempotency_key TEXT NOT NULL,
  -- staged -> ready -> syncing -> synced | duplicate | linked.
  -- `ready` rows are claimed to `syncing` (single atomic UPDATE) before the
  -- changelog insert so overlapping cron ticks cannot sync one row twice;
  -- `linked` marks an authorization consumed by its posted charge and is
  -- never sync-inserted (one card charge must enter the ledger once).
  sync_state TEXT NOT NULL DEFAULT 'staged',
  -- Monotonic-claim timestamp (unixepoch seconds): tick-start recovery only
  -- reclaims `syncing` rows older than an hour, never a live tick's claim.
  claimed_at INTEGER,
  -- changelog timestamp of the envelope inserted via POST /sync path.
  actual_message_timestamp TEXT,
  created_at INTEGER NOT NULL DEFAULT (unixepoch())
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_email_tx_idem ON email_transactions (file_id, idempotency_key);
-- Dedup window lookups: scoped candidates, merchant compared in JS.
CREATE INDEX IF NOT EXISTS idx_email_tx_dedup ON email_transactions (file_id, account, amount, transaction_date);
-- Tick-start reclaim of stranded `syncing` claims (tick-wide, not file-scoped).
CREATE INDEX IF NOT EXISTS idx_email_tx_syncing ON email_transactions (sync_state, claimed_at);
-- Cron ready-row lookup: exact file + state + email probe (no full scan).
CREATE INDEX IF NOT EXISTS idx_email_tx_ready ON email_transactions (file_id, sync_state, email_id);
-- Posted -> authorization linking: same file, type, amount and card.
CREATE INDEX IF NOT EXISTS idx_email_tx_authlink ON email_transactions (file_id, transaction_type, amount, card_last_four);

CREATE TABLE IF NOT EXISTS email_transaction_flags (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  file_id TEXT NOT NULL,
  transaction_id INTEGER,
  type TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'open',
  description TEXT,
  created_at INTEGER NOT NULL DEFAULT (unixepoch()),
  resolved_at INTEGER,
  FOREIGN KEY (transaction_id) REFERENCES email_transactions (id)
);
CREATE INDEX IF NOT EXISTS idx_email_flags_file ON email_transaction_flags (file_id, status);

-- Per-file opt-in for the hourly cron. MVP uses the Worker's shared Gmail
-- credentials (env secrets); per-file OAuth tokens are a follow-up.
CREATE TABLE IF NOT EXISTS email_accounts (
  file_id TEXT PRIMARY KEY,
  enabled INTEGER NOT NULL DEFAULT 0,
  gmail_address TEXT,
  last_run_at INTEGER
);
-- Hourly cron fan-out: one indexed probe for all opted-in files (never a
-- full scan as the file count grows).
CREATE INDEX IF NOT EXISTS idx_email_accounts_enabled ON email_accounts (enabled);

-- Seed parser library: Fidelity alerts first (upstream MVP), plus a commented
-- template row shape for the next bank (see api/README.md + src/email.js
-- PARSER_TEMPLATE). Globals (file_id NULL) apply to every opted-in file.
-- Guarded (WHERE NOT EXISTS): the deploy job replays every migration file,
-- so seeds must not duplicate on rerun. Amount patterns accept thousands
-- separators (a $1,000+ authorization alert must parse, not vanish).
INSERT INTO email_parsers
  (file_id, name, from_pattern, subject_pattern, merchant_pattern, amount_pattern, card_pattern, account_pattern, date_pattern, transaction_type, account, is_spending, matches_auth_on_card)
SELECT NULL, 'fidelity_card', 'fidelityealerts', 'charge was authorized',
  'charged\s*\$[\d,]+\.\d+\s*at\s+(.+?)\.', '\$([\d,]+\.\d+)', 'ending\s*in\s*(\d{4})',
  NULL, NULL, 'authorization', NULL, 1, 0
WHERE NOT EXISTS (SELECT 1 FROM email_parsers WHERE name = 'fidelity_card' AND file_id IS NULL);
INSERT INTO email_parsers
  (file_id, name, from_pattern, subject_pattern, merchant_pattern, amount_pattern, card_pattern, account_pattern, date_pattern, transaction_type, account, is_spending, matches_auth_on_card)
SELECT NULL, 'fidelity_card_posted', 'fidelityealerts', 'credit card debit posted',
  'at\s+(.+?)\.', 'A debit of \$([\d,]+\.\d+)', 'ending in (\d{4})',
  NULL, 'on (\d{2}/\d{2}/\d{4})', 'withdrawal', NULL, 1, 1
WHERE NOT EXISTS (SELECT 1 FROM email_parsers WHERE name = 'fidelity_card_posted' AND file_id IS NULL);
INSERT INTO email_parsers
  (file_id, name, from_pattern, subject_pattern, merchant_pattern, amount_pattern, card_pattern, account_pattern, date_pattern, transaction_type, account, is_spending, matches_auth_on_card)
SELECT NULL, 'fidelity_direct_debit', 'fidelity.alerts@fidelity.com', 'Direct Debit Withdrawal',
  'by\s+(.+?)(?:\s*\(|$)', 'amount of \$(\d+[,\d]*\.\d+)', NULL,
  'account ending in\s+(\d{4})', NULL, 'withdrawal', NULL, 1, 0
WHERE NOT EXISTS (SELECT 1 FROM email_parsers WHERE name = 'fidelity_direct_debit' AND file_id IS NULL);
