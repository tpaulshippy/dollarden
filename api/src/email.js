// Dollar Den Phase 1.5: email-alert bank sync (ported from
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

import { getMerkle, rebuildTrie, casMerkle, syncMessages } from './sync.js';
import { parseTimestamp, timestampToString, ZERO_TIMESTAMP } from './timestamp.js';
import { EMAIL_GROUP_SUFFIX } from './validation.js';

export const VERSION = '1.5.0';

// Cron budget: at most this many alert emails processed per hourly run.
export const MAX_EMAILS_PER_RUN = 20;
// Dedup window each side of the staged date (plan §10.4: ±2d).
export const DEDUP_WINDOW_DAYS = 2;

// Template for adding the next bank's parser (covers every column the engine
// reads; copy, fill in (file_id = the target file id for a per-file row,
// NULL for a global library row), INSERT into email_parsers). Fidelity rows
// are seeded in migrations/0002_email_sync.sql.
export const PARSER_TEMPLATE = {
  file_id: '<file-id-or-null>',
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
// notBeforeMillis (unixepoch ms) pins the floor: callers pass the group's
// current MAX so the minted timestamp is strictly greater than every
// existing message -- otherwise a client syncing `since` its maximum could
// miss this insert during clock drift or concurrent sync.
const EMAIL_SYNC_NODE = 'E41159C000000001';
let serverCounter = Math.floor(Math.random() * 0xffff);
export function mintServerTimestamp(now = Date.now(), notBeforeMillis = 0) {
  serverCounter = (serverCounter + 1) & 0xffff;
  const millis = notBeforeMillis >= now ? notBeforeMillis + 1 : now;
  return timestampToString({
    millis,
    counter: serverCounter,
    node: EMAIL_SYNC_NODE,
  });
}

export function toCents(amount) {
  return Math.round(Number(amount) * 100);
}

// Load this file's parsers: per-file rows shadow same-name globals; globals
// (file_id NULL) form the shared template library. One indexed query, with
// the shadowing applied in JS so a per-file override can never double-stage
// alongside the library row it replaces (their idempotency keys would
// otherwise collapse only when the parses agree, and double-sync when they
// differ).
export async function loadParsers(db, fileId) {
  const res = await db
    .prepare(
      `SELECT * FROM email_parsers WHERE file_id IS NULL OR file_id = ?
       ORDER BY CASE WHEN file_id IS NULL THEN 1 ELSE 0 END, id`,
    )
    .bind(fileId)
    .all();
  const valid = (res.results ?? []).filter(p => validateParser(p) == null);
  const perFileNames = new Set(
    valid.filter(p => p.file_id != null).map(p => p.name),
  );
  return valid.filter(p => p.file_id != null || !perFileNames.has(p.name));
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

export async function fetchAlertEmails(
  env,
  { maxResults = MAX_EMAILS_PER_RUN, query = 'newer_than:2d' } = {},
) {
  const token = env.GMAIL_API_TOKEN;
  if (!token) return { emails: [], skipped: 'no-email-credentials' };
  const base = 'https://gmail.googleapis.com/gmail/v1/users/me/messages';
  const listRes = await fetch(
    `${base}?q=${encodeURIComponent(query)}&maxResults=${maxResults}`,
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
      to: headers.To ?? '',
      cc: headers.Cc ?? '',
      subject: headers.Subject ?? '',
      body: gmailBody(full.payload),
    });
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
             AND ((account = ?) OR (account IS NULL AND ? IS NULL))
             AND transaction_date BETWEEN date(?, '-30 days') AND date(?)
           ORDER BY transaction_date DESC, id DESC LIMIT 1`,
        )
        .bind(
          fileId,
          parsed.amount,
          parsed.cardLastFour,
          parsed.account,
          parsed.account,
          parsed.transactionDate,
          parsed.transactionDate,
        )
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
      // The authorization is consumed by this posted charge: link it and move
      // it to `linked` so it is never sync-inserted -- otherwise the one card
      // charge would enter the ledger twice (once as auth, once as posted).
      await db
        .prepare(
          `UPDATE email_transactions SET matched_posted_id = ?, sync_state = 'linked' WHERE id = ?`,
        )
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

// Email envelopes live in a dedicated per-file message group (`<group>:email`)
// rather than the file's own changelog group. Unmodified Actual clients sync
// only the file's group and decode every envelope's content as a protobuf
// `Message` applied to a client table -- an opaque JSON envelope there would
// fail decode/apply and break sync for the whole file. The Phase 2 client
// syncs the `:email` group explicitly (same POST /sync path and merkle
// mechanics, disjoint history).
// Single source of truth lives in validation.js (the sync validator must
// accept the suffixed group); re-exported here for the email pipeline.
export { EMAIL_GROUP_SUFFIX };

export function emailGroupFor(groupId) {
  return `${groupId}${EMAIL_GROUP_SUFFIX}`;
}

// Insert a staged row into the file's email message group via syncMessages()
// -- the SAME path POST /sync uses, so merkle/trie stay correct. The envelope
// is opaque JSON the envelope-aware client (Phase 2 iOS/web) maps onto
// ledger transactions; the server never writes client tables directly.
export async function syncInsertStaged(db, fileId, groupId, stagedId) {
  // Atomic claim: only the winner moves ready -> syncing, so overlapping
  // cron ticks cannot sync-insert one staged row twice (each would mint a
  // distinct timestamp, i.e. a duplicate ledger entry).
  const claim = await db
    .prepare(
      `UPDATE email_transactions SET sync_state = 'syncing', claimed_at = unixepoch()
       WHERE id = ? AND file_id = ? AND sync_state = 'ready'`,
    )
    .bind(stagedId, fileId)
    .run();
  if ((claim.meta?.changes ?? 0) === 0) {
    return { inserted: false, reason: 'not-ready' };
  }
  const fail = async reason => {
    await db
      .prepare(
        `UPDATE email_transactions SET sync_state = 'ready', claimed_at = NULL WHERE id = ?`,
      )
      .bind(stagedId)
      .run();
    return { inserted: false, reason };
  };
  const row = await db
    .prepare(`SELECT * FROM email_transactions WHERE id = ? AND file_id = ?`)
    .bind(stagedId, fileId)
    .first();
  if (!row) return fail('not-ready');
  // Authorizations never sync-insert: they exist to enrich the posted charge
  // (merchant) and are marked `linked` on match. Syncing them would double
  // the ledger entry -- and an unmatched auth is card activity, not money
  // movement, so it stays staged for the client to surface, never synced.
  if (row.transaction_type === 'authorization') {
    return fail('authorization');
  }
  const emailGroup = emailGroupFor(groupId);
  // Cheap indexed MAX so `since` stays a tight range scan, never a full log;
  // its millis also floor the minted timestamp (monotonic group clock: the
  // new timestamp is strictly greater than every existing message, so clients
  // syncing `since` their maximum cannot miss it during drift/concurrency).
  const maxRow = await db
    .prepare(`SELECT MAX(timestamp) AS m FROM messages WHERE group_id = ?`)
    .bind(emailGroup)
    .first();
  const since = maxRow?.m ?? ZERO_TIMESTAMP;
  const maxMillis = maxRow?.m ? (parseTimestamp(maxRow.m)?.millis ?? 0) : 0;
  // Idempotent publication: persist the minted timestamp BEFORE inserting.
  // A crash between the insert and the finalize leaves a `syncing` row that
  // the tick-start reclaim retries -- reusing the same timestamp, so the
  // retry's INSERT OR IGNORE collapses instead of publishing the staged
  // transaction a second time.
  let msgTs = row.actual_message_timestamp ?? null;
  // Retry of a crashed attempt (timestamp persisted, finalize lost): reuse
  // the same timestamp so the insert collapses instead of duplicating, and
  // repair the trie from committed rows below (see reusedTimestamp).
  const reusedTimestamp = !!(msgTs && parseTimestamp(msgTs));
  if (!reusedTimestamp) {
    msgTs = mintServerTimestamp(Date.now(), maxMillis);
    await db
      .prepare(
        `UPDATE email_transactions SET actual_message_timestamp = ? WHERE id = ? AND sync_state = 'syncing'`,
      )
      .bind(msgTs, stagedId)
      .run();
  }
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
    emailGroup,
  );
  if (result.error) return fail(result.error);
  if (reusedTimestamp) {
    // Crash-retry repair: the message row was already committed by the dead
    // attempt, so the insert above skipped it -- but the trie may predate the
    // commit (death between batch commit and CAS). The persisted timestamp
    // alone cannot tell those cases apart, so rebuild from the committed
    // rows (the truth) instead of trusting the incremental trie.
    let ok = false;
    for (let i = 0; i < 3 && !ok; i++) {
      const latest = await getMerkle(db, emailGroup);
      const rebuilt = await rebuildTrie(db, emailGroup);
      ok = await casMerkle(
        db,
        emailGroup,
        JSON.stringify(latest),
        JSON.stringify(rebuilt),
      );
    }
    if (!ok) return fail('merkle-conflict');
  }
  await db
    .prepare(
      `UPDATE email_transactions SET sync_state = 'synced', actual_message_timestamp = ? WHERE id = ? AND sync_state = 'syncing'`,
    )
    .bind(msgTs, stagedId)
    .run();
  return { inserted: true, messageTimestamp: msgTs };
}

// One hourly cron tick: fan out over opted-in files (single trigger, plan §5).
// Returns counts only -- never email content (nothing PII leaves in logs).
export async function handleEmailCron(env, opts = {}) {
  const fetchEmails = opts.fetchEmails ?? fetchAlertEmails;
  // Reclaim claims stranded by a crashed tick (older than an hour -- never a
  // live tick's claim) so their rows retry instead of sticking in `syncing`.
  await env.DB.prepare(
    `UPDATE email_transactions SET sync_state = 'ready', claimed_at = NULL
     WHERE sync_state = 'syncing' AND (claimed_at IS NULL OR claimed_at < unixepoch() - 3600)`,
  ).run();
  const accounts = (
    (
      await env.DB.prepare(
        `SELECT file_id, gmail_address FROM email_accounts WHERE enabled = 1`,
      ).all()
    ).results ?? []
  );
  if (accounts.length === 0) return { files: 0, staged: 0, inserted: 0, skipped: 0 };
  let staged = 0;
  let inserted = 0;
  let skipped = 0;
  // Tick-wide email cap: per-account fetches stop drawing once the tick has
  // seen MAX_EMAILS_PER_RUN emails, bounding Gmail + D1 work per run no
  // matter how many files are opted in.
  let emailBudget = MAX_EMAILS_PER_RUN;
  for (const acct of accounts) {
    // No address, no mailbox: without a gmail_address the tick cannot scope
    // the fetch to this file's mailbox, and sharing one fetch across files
    // would stage file A's alerts into file B. Skip loudly (counted).
    if (!acct.gmail_address) {
      skipped += 1;
      continue;
    }
    const file = await env.DB.prepare(`SELECT * FROM files WHERE id = ?`)
      .bind(acct.file_id)
      .first();
    if (!file || file.deleted) {
      skipped += emailBudget;
      continue;
    }
    if (emailBudget <= 0) break;
    // Per-account mailbox query: each file fetches only its own alerts, so
    // one file's charges can never leak into another file's staging.
    const { emails } = await fetchEmails(env, {
      query: `to:${acct.gmail_address} newer_than:2d`,
      maxResults: Math.min(emailBudget, MAX_EMAILS_PER_RUN),
    });
    // Mailbox verification (defense in depth): the Gmail `to:` query scopes
    // server-side, but a crafted gmailAddress or a surprising Gmail match
    // (Cc, group expansion) must not stage another mailbox's alerts here.
    // Only emails naming this account's address in To/Cc are staged.
    const addr = acct.gmail_address.toLowerCase();
    const fetched = emails;
    const mine = fetched.filter(e =>
      `${e.to ?? ''} ${e.cc ?? ''}`.toLowerCase().includes(addr),
    );
    skipped += fetched.length - mine.length;
    emailBudget -= fetched.length;
    const parsers = await loadParsers(env.DB, acct.file_id);
    for (const email of mine) {
      const r = await stageEmail(env.DB, acct.file_id, email, parsers);
      staged += r.staged;
      skipped += r.skipped;
      if (!file.group_id) continue;
      // Sync-insert what this email just staged (scoped, newest first).
      // Authorizations are excluded: they enrich posted charges and are
      // never money movement (syncInsertStaged refuses them regardless).
      const ready = (
        (
          await env.DB.prepare(
            `SELECT id FROM email_transactions
             WHERE file_id = ? AND sync_state = 'ready' AND email_id = ?
               AND transaction_type != 'authorization'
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
    .prepare(`SELECT enabled, last_run_at FROM email_accounts WHERE file_id = ?`)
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
    staged: byState,
    openFlags: openFlags?.n ?? 0,
    parsers: parserCount?.n ?? 0,
  };
}
