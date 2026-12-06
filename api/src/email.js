// Nickel Note Phase 1.5: email-alert bank sync (ported from
// tpaulshippy/actual-email-sync, MIT, same owner -- adaptation pre-authorized).
//
// Pipeline (plan §12 Phase 1.5):
//   hourly cron -> fetchAlertEmails -> parseEmailBody -> stage (D1) ->
//   dedup (idempotency key + ±2d amount/payee window, plan §10.4) ->
//   insert via the shim's OWN syncMessages() changelog path (never
//   direct-SQLite/ledger writes, so merkle + E2E stay correct).
//
// Free-tier discipline (plan §§2,6): every D1 query is file_id-scoped with a
// covering index; cron caps at MAX_EMAILS_PER_RUN messages; network wait
// (Gmail fetch) costs no CPU. No PII is ever logged -- only counts.
//
// Explicitly OUT of scope: the LLM parser wizard (BYO-key, on-demand only --
// documented in README, never wired into cron) and aggregator passthrough
// (SimpleFIN/Enable Banking reuse this stage->dedup->sync-insert pipeline
// as the follow-up).

import { syncMessages } from './sync.js';
import { timestampToString, ZERO_TIMESTAMP } from './timestamp.js';

export const VERSION = '1.5.0';

// Cron budget: at most this many alert emails processed per hourly run.
export const MAX_EMAILS_PER_RUN = 20;
// Dedup window each side of the staged date (plan §10.4: ±2d).
export const DEDUP_WINDOW_DAYS = 2;

// Template for adding the next bank's parser (covers every column the engine
// reads; copy, fill in, INSERT into email_parsers). Fidelity rows are seeded
// in migrations/0002_email_sync.sql.
export const PARSER_TEMPLATE = {
  name: 'bank_name_event',
  from_pattern: 'alerts@bank.example',
  subject_pattern: 'transaction alert',
  merchant_pattern: 'at\\s+(.+?)\\.',
  amount_pattern: '\\$([\\d,]+\\.\\d+)',
  card_pattern: 'ending in (\\d{4})',
  account_pattern: null,
  date_pattern: 'on (\\d{2}/\\d{2}/\\d{4})',
  transaction_type: 'posted',
  account: '<actual-account-id>',
  is_spending: 1,
  matches_auth_on_card: 0,
};

const REQUIRED_TEMPLATE_KEYS = Object.keys(PARSER_TEMPLATE);

// Validate a parser row before use; bad patterns fail closed (parser skipped,
// never a cron crash). Returns null when valid, else a reason string.
export function validateParser(parser) {
  if (!parser || typeof parser !== 'object') return 'not-an-object';
  for (const key of REQUIRED_TEMPLATE_KEYS) {
    if (!(key in parser)) return `missing-${key}`;
  }
  for (const key of [
    'merchant_pattern',
    'amount_pattern',
    'card_pattern',
    'account_pattern',
    'date_pattern',
  ]) {
    const value = parser[key];
    if (value == null) continue;
    try {
      new RegExp(value);
    } catch {
      return `bad-regex-${key}`;
    }
  }
  return null;
}

// Upstream matches_criteria?: case-insensitive substring; NULL pattern = match-all.
export function matchesCriteria(from, subject, parser) {
  const fromVal = (from ?? '').toLowerCase();
  const subjectVal = (subject ?? '').toLowerCase();
  const fromPattern = parser.from_pattern;
  const subjectPattern = parser.subject_pattern;
  const fromMatch =
    fromPattern == null || fromVal.includes(String(fromPattern).toLowerCase());
  const subjectMatch =
    subjectPattern == null ||
    subjectVal.includes(String(subjectPattern).toLowerCase());
  return fromMatch && subjectMatch;
}

// Upstream parse_email body handling: tolerate base64url bodies (Gmail API),
// fall back to raw text exactly like the Ruby `rescue` branch.
export function decodeBody(body) {
  if (body == null) return '';
  if (typeof body !== 'string' || body.length === 0) return '';
  const compact = body.replace(/\s+/g, '');
  if (/^[A-Za-z0-9-_+/=]+$/.test(compact) && compact.length % 4 !== 1) {
    try {
      const padded = compact.replace(/-/g, '+').replace(/_/g, '/');
      const bin = atob(padded);
      const bytes = new Uint8Array(bin.length);
      for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
      return new TextDecoder().decode(bytes);
    } catch {
      return body;
    }
  }
  return body;
}

function firstGroup(text, pattern) {
  if (pattern == null) return null;
  let match;
  try {
    match = text.match(new RegExp(pattern));
  } catch {
    return null;
  }
  return match?.[1]?.trim() || null;
}

// Port of upstream parse_email (lib/parser_module.rb). Returns the parsed
// transaction or null when the email carries no transaction.
export function parseEmailBody(body, parser, todayISO) {
  if (!body) return null;
  const text = decodeBody(body);
  if (!text) return null;

  let amount = null;
  let merchant = null;
  let cardLastFour = null;
  let transactionDate = null;

  const amountRaw = firstGroup(text, parser.amount_pattern);
  if (amountRaw) {
    const parsed = Number(amountRaw.replace(/,/g, ''));
    if (Number.isFinite(parsed)) amount = parsed;
  }

  const merchantRaw = firstGroup(text, parser.merchant_pattern);
  if (merchantRaw) merchant = merchantRaw.replace(/&apos;/g, "'");

  cardLastFour = firstGroup(text, parser.card_pattern);

  const dateRaw = firstGroup(text, parser.date_pattern);
  if (dateRaw) {
    const [mm, dd, yyyy] = dateRaw.split('/');
    if (mm && dd && yyyy) transactionDate = `${yyyy}-${mm}-${dd}`;
  }
  transactionDate ||= todayISO ?? new Date().toISOString().slice(0, 10);

  if (amount != null && (merchant || parser.transaction_type === 'withdrawal')) {
    if (Number(parser.is_spending) === 1) amount = -amount;
    return {
      amount,
      merchant: merchant || 'Unknown',
      cardLastFour,
      transactionDate,
      transactionType: parser.transaction_type || 'posted',
      account: parser.account ?? null,
    };
  }
  return null;
}

// Deterministic idempotency key (plan §10.4): same email reprocessed, or the
// same charge seen twice, stages exactly once per (file, email).
export async function idempotencyKey(fields) {
  const input = [
    fields.fileId,
    fields.account ?? '',
    fields.transactionDate,
    (fields.merchant ?? '').toLowerCase(),
    Number(fields.amount).toFixed(2),
    fields.emailId ?? '',
  ].join('|');
  const digest = await crypto.subtle.digest(
    'SHA-256',
    new TextEncoder().encode(input),
  );
  return [...new Uint8Array(digest)]
    .map(b => b.toString(16).padStart(2, '0'))
    .join('');
}

// Server-minted HULC timestamp for cron-inserted envelopes. Distinct node id
// (`E4...`) so server messages never collide with client counters; validated
// by the same parseTimestamp + future-drift checks as client messages.
const EMAIL_SYNC_NODE = 'E41159C000000001';
let serverCounter = Math.floor(Math.random() * 0xffff);
export function mintServerTimestamp(now = Date.now()) {
  serverCounter = (serverCounter + 1) & 0xffff;
  return timestampToString({
    millis: now,
    counter: serverCounter,
    node: EMAIL_SYNC_NODE,
  });
}

export function toCents(amount) {
  return Math.round(Number(amount) * 100);
}

// Load this file's parsers: per-file rows shadow globals; globals (file_id
// NULL) form the shared template library. One indexed query.
export async function loadParsers(db, fileId) {
  const res = await db
    .prepare(
      `SELECT * FROM email_parsers WHERE file_id IS NULL OR file_id = ?
       ORDER BY CASE WHEN file_id IS NULL THEN 1 ELSE 0 END, id`,
    )
    .bind(fileId)
    .all();
  return (res.results ?? []).filter(p => validateParser(p) == null);
}

// --- Gmail fetch (Workers have no raw TCP, so IMAP is impossible here;
// upstream's IMAP path stays a local-script option only). Uses the Gmail
// REST API with a token from Worker env secrets; never logs headers/bodies.

function gmailHeaders(payload) {
  const out = {};
  for (const h of payload?.headers ?? []) out[h.name] = h.value;
  return out;
}

function gmailBody(payload) {
  const data = payload?.body?.data;
  if (data) return data;
  const stack = [...(payload?.parts ?? [])];
  while (stack.length > 0) {
    const part = stack.pop();
    if (part?.body?.data) return part.body.data;
    if (part?.parts) stack.push(...part.parts);
  }
  return '';
}

export async function fetchAlertEmails(env, { maxResults = MAX_EMAILS_PER_RUN } = {}) {
  const token = env.GMAIL_API_TOKEN;
  if (!token) return { emails: [], skipped: 'no-email-credentials' };
  const base = 'https://gmail.googleapis.com/gmail/v1/users/me/messages';
  const listRes = await fetch(
    `${base}?q=${encodeURIComponent('newer_than:2d')}&maxResults=${maxResults}`,
    { headers: { Authorization: `Bearer ${token}` } },
  );
  if (!listRes.ok) return { emails: [], skipped: `list-${listRes.status}` };
  const list = await listRes.json();
  const emails = [];
  for (const m of (list.messages ?? []).slice(0, maxResults)) {
    const r = await fetch(`${base}/${m.id}?format=full`, {
      headers: { Authorization: `Bearer ${token}` },
    });
    if (!r.ok) continue;
    const full = await r.json();
    const headers = gmailHeaders(full.payload);
    emails.push({
      emailId: full.id,
      from: headers.From ?? '',
      subject: headers.Subject ?? '',
      body: gmailBody(full.payload),
    });
    // Last-run watermark for the next cron (cheap, per run).
    try {
      await env.DB.prepare(
        `UPDATE email_accounts SET last_message_id = ? WHERE enabled = 1 AND (last_message_id IS NULL OR last_message_id < ?)`,
      )
        .bind(full.id, full.id)
        .run();
    } catch {
      // Watermark is best-effort; the email itself is already captured.
    }
  }
  return { emails };
}

// Stage one email's parses for a file. Returns { staged, skipped }.
// Exact idempotency: UNIQUE(file_id, idempotency_key) via INSERT OR IGNORE.
// Near-dupes (±2d same account+amount+payee): flagged, not synced.
export async function stageEmail(db, fileId, email, parsers, opts = {}) {
  const todayISO = opts.todayISO ?? new Date().toISOString().slice(0, 10);
  let staged = 0;
  let skipped = 0;
  for (const parser of parsers) {
    if (!matchesCriteria(email.from, email.subject, parser)) continue;
    const parsed = parseEmailBody(email.body, parser, todayISO);
    if (!parsed) continue;
    const key = await idempotencyKey({
      fileId,
      account: parsed.account,
      transactionDate: parsed.transactionDate,
      merchant: parsed.merchant,
      amount: parsed.amount,
      emailId: email.emailId ?? null,
    });
    const existing = await db
      .prepare(
        `SELECT id FROM email_transactions WHERE file_id = ? AND idempotency_key = ?`,
      )
      .bind(fileId, key)
      .first();
    if (existing) {
      skipped += 1;
      continue;
    }

    // ±2d amount/payee match (plan §10.4): scoped candidate scan, merchant
    // compared in JS to keep the index usable.
    const window = await db
      .prepare(
        `SELECT id, merchant, transaction_date FROM email_transactions
         WHERE file_id = ? AND ((account = ?) OR (account IS NULL AND ? IS NULL))
           AND amount = ?
           AND transaction_date BETWEEN date(?, '-2 days') AND date(?, '+2 days')
           AND sync_state != 'duplicate'
         LIMIT 10`,
      )
      .bind(
        fileId,
        parsed.account,
        parsed.account,
        parsed.amount,
        parsed.transactionDate,
        parsed.transactionDate,
      )
      .all();
    const nearDupe = (window.results ?? []).some(
      r => (r.merchant ?? '').toLowerCase() === parsed.merchant.toLowerCase(),
    );

    // Auth->posted linking (upstream matches_auth_on_card): a posted charge
    // inherits the richer auth-time merchant and links both rows.
    let matchedAuthId = null;
    let flag = null;
    if (Number(parser.matches_auth_on_card) === 1 && parsed.cardLastFour) {
      const auth = await db
        .prepare(
          `SELECT id, merchant FROM email_transactions
           WHERE file_id = ? AND transaction_type = 'authorization'
             AND amount = ? AND card_last_four = ?
             AND matched_posted_id IS NULL
           ORDER BY transaction_date DESC, id DESC LIMIT 1`,
        )
        .bind(fileId, parsed.amount, parsed.cardLastFour)
        .first();
      if (auth) {
        matchedAuthId = auth.id;
        parsed.merchant = auth.merchant;
      } else {
        flag = {
          type: 'unmatched_posted',
          description: `No matching authorization for ${parsed.amount} on card ${parsed.cardLastFour}`,
        };
      }
    }

    if (nearDupe) {
      const ins = await db
        .prepare(
          `INSERT OR IGNORE INTO email_transactions
           (file_id, transaction_date, merchant, amount, card_last_four, source, email_id, email_subject,
            transaction_type, account, matched_auth_id, idempotency_key, sync_state)
           VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'duplicate')`,
        )
        .bind(
          fileId,
          parsed.transactionDate,
          parsed.merchant,
          parsed.amount,
          parsed.cardLastFour,
          parser.name,
          email.emailId ?? null,
          email.subject ?? null,
          parsed.transactionType,
          parsed.account,
          matchedAuthId,
          key,
        )
        .run();
      const dupeId = ins.meta?.last_row_id ?? null;
      if (dupeId) {
        await db
          .prepare(
            `INSERT INTO email_transaction_flags (file_id, transaction_id, type, status, description)
             VALUES (?, ?, 'near_duplicate', 'open', ?)`,
          )
          .bind(
            fileId,
            dupeId,
            `Possible duplicate within ±${DEDUP_WINDOW_DAYS}d window`,
          )
          .run();
      }
      skipped += 1;
      continue;
    }

    const ins = await db
      .prepare(
        `INSERT OR IGNORE INTO email_transactions
         (file_id, transaction_date, merchant, amount, card_last_four, source, email_id, email_subject,
          transaction_type, account, matched_auth_id, idempotency_key, sync_state)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'ready')`,
      )
      .bind(
        fileId,
        parsed.transactionDate,
        parsed.merchant,
        parsed.amount,
        parsed.cardLastFour,
        parser.name,
        email.emailId ?? null,
        email.subject ?? null,
        parsed.transactionType,
        parsed.account,
        matchedAuthId,
        key,
      )
      .run();
    if ((ins.meta?.changes ?? 0) === 0) {
      skipped += 1;
      continue;
    }
    const stagedId = ins.meta.last_row_id;
    if (matchedAuthId) {
      await db
        .prepare(`UPDATE email_transactions SET matched_posted_id = ? WHERE id = ?`)
        .bind(stagedId, matchedAuthId)
        .run();
    }
    if (flag) {
      await db
        .prepare(
          `INSERT INTO email_transaction_flags (file_id, transaction_id, type, status, description)
           VALUES (?, ?, ?, 'open', ?)`,
        )
        .bind(fileId, stagedId, flag.type, flag.description)
        .run();
    }
    staged += 1;
  }
  return { staged, skipped };
}

// Insert a staged row into the file's sync changelog via syncMessages() --
// the SAME path POST /sync uses, so merkle/trie stay correct and clients
// merge it like any other message. The envelope is opaque JSON the client
// (Phase 2 iOS/web) maps onto ledger transactions; the server never writes
// client tables directly.
export async function syncInsertStaged(db, fileId, groupId, stagedId) {
  const row = await db
    .prepare(
      `SELECT * FROM email_transactions WHERE id = ? AND file_id = ? AND sync_state = 'ready'`,
    )
    .bind(stagedId, fileId)
    .first();
  if (!row) return { inserted: false, reason: 'not-ready' };
  const envelope = JSON.stringify({
    type: 'email-transaction',
    version: 1,
    stagedId: row.id,
    fileId,
    account: row.account,
    date: row.transaction_date,
    merchant: row.merchant,
    amountCents: toCents(row.amount),
    cardLastFour: row.card_last_four,
    transactionType: row.transaction_type,
    emailSubject: row.email_subject,
  });
  // Cheap indexed MAX so `since` stays a tight range scan, never a full log.
  const maxRow = await db
    .prepare(`SELECT MAX(timestamp) AS m FROM messages WHERE group_id = ?`)
    .bind(groupId)
    .first();
  const since = maxRow?.m ?? ZERO_TIMESTAMP;
  const msgTs = mintServerTimestamp();
  const result = await syncMessages(
    db,
    [
      {
        timestamp: msgTs,
        isEncrypted: false,
        content: new TextEncoder().encode(envelope),
      },
    ],
    since,
    groupId,
  );
  if (result.error) return { inserted: false, reason: result.error };
  await db
    .prepare(
      `UPDATE email_transactions SET sync_state = 'synced', actual_message_timestamp = ? WHERE id = ?`,
    )
    .bind(msgTs, stagedId)
    .run();
  return { inserted: true, messageTimestamp: msgTs };
}

// One hourly cron tick: fan out over opted-in files (single trigger, plan §5).
// Returns counts only -- never email content (nothing PII leaves in logs).
export async function handleEmailCron(env, opts = {}) {
  const fetchEmails = opts.fetchEmails ?? fetchAlertEmails;
  const accounts = (
    (
      await env.DB.prepare(
        `SELECT file_id, gmail_address FROM email_accounts WHERE enabled = 1`,
      ).all()
    ).results ?? []
  );
  if (accounts.length === 0) return { files: 0, staged: 0, inserted: 0, skipped: 0 };
  const { emails } = await fetchEmails(env);
  if (emails.length === 0) return { files: accounts.length, staged: 0, inserted: 0, skipped: 0 };
  let staged = 0;
  let inserted = 0;
  let skipped = 0;
  for (const acct of accounts) {
    const file = await env.DB.prepare(`SELECT * FROM files WHERE id = ?`)
      .bind(acct.file_id)
      .first();
    if (!file || file.deleted) {
      skipped += emails.length;
      continue;
    }
    const parsers = await loadParsers(env.DB, acct.file_id);
    for (const email of emails.slice(0, MAX_EMAILS_PER_RUN)) {
      const r = await stageEmail(env.DB, acct.file_id, email, parsers);
      staged += r.staged;
      skipped += r.skipped;
      if (!file.group_id) continue;
      // Sync-insert what this email just staged (scoped, newest first).
      const ready = (
        (
          await env.DB.prepare(
            `SELECT id FROM email_transactions
             WHERE file_id = ? AND sync_state = 'ready' AND email_id = ?
             ORDER BY id DESC LIMIT 5`,
          ).bind(acct.file_id, email.emailId ?? null).all()
        ).results ?? []
      );
      for (const s of ready) {
        const ins = await syncInsertStaged(env.DB, acct.file_id, file.group_id, s.id);
        if (ins.inserted) inserted += 1;
      }
    }
    await env.DB.prepare(`UPDATE email_accounts SET last_run_at = ? WHERE file_id = ?`)
      .bind(Math.floor(Date.now() / 1000), acct.file_id)
      .run();
  }
  return { files: accounts.length, staged, inserted, skipped };
}

// Authenticated per-file pipeline status (counts only, no PII).
export async function getEmailStatus(db, fileId) {
  const counts = await db
    .prepare(
      `SELECT sync_state, COUNT(*) AS n FROM email_transactions WHERE file_id = ? GROUP BY sync_state`,
    )
    .bind(fileId)
    .all();
  const byState = {};
  for (const r of counts.results ?? []) byState[r.sync_state] = r.n;
  const openFlags = await db
    .prepare(
      `SELECT COUNT(*) AS n FROM email_transaction_flags WHERE file_id = ? AND status = 'open'`,
    )
    .bind(fileId)
    .first();
  const acct = await db
    .prepare(`SELECT enabled, last_run_at, last_message_id FROM email_accounts WHERE file_id = ?`)
    .bind(fileId)
    .first();
  const parserCount = await db
    .prepare(
      `SELECT COUNT(*) AS n FROM email_parsers WHERE file_id IS NULL OR file_id = ?`,
    )
    .bind(fileId)
    .first();
  return {
    fileId,
    enabled: (acct?.enabled ?? 0) === 1,
    lastRunAt: acct?.last_run_at ?? null,
    lastMessageId: acct?.last_message_id ?? null,
    staged: byState,
    openFlags: openFlags?.n ?? 0,
    parsers: parserCount?.n ?? 0,
  };
}
