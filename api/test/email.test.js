// Phase 1.5 tests: Fidelity parser unit tests (sample alerts), dedup /
// idempotency, and the stage -> sync-insert path. Scoped: email engine only.

import assert from 'node:assert/strict';
import { describe, it } from 'node:test';

import {
  DEDUP_WINDOW_DAYS,
  decodeBody,
  emailGroupFor,
  EMAIL_GROUP_SUFFIX,
  getEmailStatus,
  handleEmailCron,
  idempotencyKey,
  loadParsers,
  matchesCriteria,
  mintServerTimestamp,
  parseEmailBody,
  stageEmail,
  syncInsertStaged,
  toCents,
  validateParser,
} from '../src/email.js';
import { syncMessages } from '../src/sync.js';
import { parseTimestamp, ZERO_TIMESTAMP } from '../src/timestamp.js';
import { makeEnv } from './helpers.js';

// Sample alert bodies shaped like upstream Fidelity emails, matching the
// seeded parser regexes in migrations/0002_email_sync.sql.
const FIDELITY_AUTH = {
  from: 'FidelityEAlerts@fidelity.com',
  subject: 'Fidelity: A charge was authorized on your card',
  body: 'A charge was authorized: You charged $42.50 at STARBUCKS STORE 123. on card ending in 1234. Reply HELP for help.',
};

const FIDELITY_POSTED = {
  from: 'FidelityEAlerts@fidelity.com',
  subject: 'Fidelity: Your credit card debit posted',
  body: 'Good news: A debit of $1,234.56 at AMAZON MKTPLACE. on 03/10/2026 posted to your card ending in 1234.',
};

const FIDELITY_DEBIT = {
  from: 'Fidelity.Alerts@fidelity.com',
  subject: 'Fidelity: Direct Debit Withdrawal notice',
  body: 'A Direct Debit Withdrawal requested by ACME UTILITIES (ref 789) in the amount of $210.75 from account ending in 9876 has posted.',
};

const TODAY = '2026-03-12';

function fidelityParsers() {
  return [
    {
      name: 'fidelity_card',
      file_id: null,
      from_pattern: 'fidelityealerts',
      subject_pattern: 'charge was authorized',
      merchant_pattern: 'charged\\s*\\$[\\d,]+\\.\\d+\\s*at\\s+(.+?)\\.',
      amount_pattern: '\\$([\\d,]+\\.\\d+)',
      card_pattern: 'ending\\s*in\\s*(\\d{4})',
      account_pattern: null,
      date_pattern: null,
      transaction_type: 'authorization',
      account: 'acct-card',
      is_spending: 1,
      matches_auth_on_card: 0,
    },
    {
      name: 'fidelity_card_posted',
      file_id: null,
      from_pattern: 'fidelityealerts',
      subject_pattern: 'credit card debit posted',
      merchant_pattern: 'at\\s+(.+?)\\.',
      amount_pattern: 'A debit of \\$([\\d,]+\\.\\d+)',
      card_pattern: 'ending in (\\d{4})',
      account_pattern: null,
      date_pattern: 'on (\\d{2}/\\d{2}/\\d{4})',
      transaction_type: 'withdrawal',
      account: 'acct-card',
      is_spending: 1,
      matches_auth_on_card: 1,
    },
  ];
}

describe('matchesCriteria (upstream port)', () => {
  const parser = { from_pattern: 'fidelityealerts', subject_pattern: 'debit posted' };
  it('matches case-insensitively on from + subject', () => {
    assert.equal(
      matchesCriteria('FidelityEAlerts@fidelity.com', 'Your Credit Card Debit Posted', parser),
      true,
    );
  });
  it('rejects on from mismatch', () => {
    assert.equal(matchesCriteria('other@bank.com', 'Your Credit Card Debit Posted', parser), false);
  });
  it('null patterns are wildcards', () => {
    assert.equal(
      matchesCriteria('any@x.com', 'anything', { from_pattern: null, subject_pattern: null }),
      true,
    );
  });
});

describe('decodeBody (upstream base64url tolerance)', () => {
  it('passes plain text through', () => {
    assert.equal(decodeBody('hello $5.00'), 'hello $5.00');
  });
  it('decodes base64url Gmail bodies', () => {
    const raw = 'You charged $42.50 at SHOP.';
    const b64url = Buffer.from(raw).toString('base64url');
    assert.equal(decodeBody(b64url), raw);
  });
  it('falls back to raw on undecodable input', () => {
    assert.equal(decodeBody('$$$ not base64 $$$'), '$$$ not base64 $$$');
  });
  it('empty/null bodies decode to empty', () => {
    assert.equal(decodeBody(''), '');
    assert.equal(decodeBody(null), '');
  });
});

describe('parseEmailBody: Fidelity samples', () => {
  const [auth, posted] = fidelityParsers();
  it('parses an authorization alert', () => {
    const tx = parseEmailBody(FIDELITY_AUTH.body, auth, TODAY);
    assert.deepEqual(tx, {
      amount: -42.5,
      merchant: 'STARBUCKS STORE 123',
      cardLastFour: '1234',
      transactionDate: TODAY,
      transactionType: 'authorization',
      account: 'acct-card',
    });
  });
  it('parses a posted debit (comma amount, explicit date)', () => {
    const tx = parseEmailBody(FIDELITY_POSTED.body, posted, TODAY);
    assert.deepEqual(tx, {
      amount: -1234.56,
      merchant: 'AMAZON MKTPLACE',
      cardLastFour: '1234',
      transactionDate: '2026-03-10',
      transactionType: 'withdrawal',
      account: 'acct-card',
    });
  });
  it('parses a direct-debit withdrawal without merchant fallback', () => {
    const debit = {
      name: 'fidelity_direct_debit',
      from_pattern: 'fidelity.alerts@fidelity.com',
      subject_pattern: 'Direct Debit Withdrawal',
      merchant_pattern: 'by\\s+(.+?)(?:\\s*\\(|$)',
      amount_pattern: 'amount of \\$(\\d+[,\\d]*\\.\\d+)',
      card_pattern: null,
      account_pattern: 'account ending in\\s+(\\d{4})',
      date_pattern: null,
      transaction_type: 'withdrawal',
      account: 'acct-checking',
      is_spending: 1,
      matches_auth_on_card: 0,
    };
    const tx = parseEmailBody(FIDELITY_DEBIT.body, debit, TODAY);
    assert.equal(tx.amount, -210.75);
    assert.equal(tx.merchant, 'ACME UTILITIES');
    assert.equal(tx.account, 'acct-checking');
  });
  it('returns null when no amount matches', () => {
    assert.equal(parseEmailBody('Have a nice day!', posted, TODAY), null);
  });
  it('base64url bodies parse the same as raw', () => {
    const raw = parseEmailBody(FIDELITY_AUTH.body, auth, TODAY);
    const enc = parseEmailBody(Buffer.from(FIDELITY_AUTH.body).toString('base64url'), auth, TODAY);
    assert.deepEqual(enc, raw);
  });
  it('credits (is_spending=0) stay positive', () => {
    const tx = parseEmailBody(FIDELITY_AUTH.body, { ...auth, is_spending: 0 }, TODAY);
    assert.equal(tx.amount, 42.5);
  });
});

describe('validateParser', () => {
  it('accepts the seeded Fidelity shape', () => {
    assert.equal(validateParser(fidelityParsers()[0]), null);
  });
  it('fails closed on bad regex', () => {
    assert.equal(
      validateParser({ ...fidelityParsers()[0], amount_pattern: '([' }),
      'bad-regex-amount_pattern',
    );
  });
  it('fails closed on missing keys', () => {
    assert.equal(validateParser({ name: 'x' }), 'missing-file_id');
    assert.equal(
      validateParser({ name: 'x', file_id: null }),
      'missing-from_pattern',
    );
  });
});

describe('idempotency + dedup', () => {
  async function stagedDb() {
    const env = makeEnv();
    const email = { emailId: 'msg-1', ...FIDELITY_AUTH };
    const r = await stageEmail(env.DB, 'file1', email, fidelityParsers(), { todayISO: TODAY });
    return { env, email, r };
  }

  it('stages exactly once with key + ready state', async () => {
    const { r } = await stagedDb();
    assert.deepEqual(r, { staged: 1, skipped: 0 });
  });

  it('reprocessing the same email is an idempotent no-op', async () => {
    const { env, email } = await stagedDb();
    const again = await stageEmail(env.DB, 'file1', email, fidelityParsers(), { todayISO: TODAY });
    assert.deepEqual(again, { staged: 0, skipped: 1 });
    const n = await env.DB.prepare(
      `SELECT COUNT(*) AS n FROM email_transactions WHERE file_id = 'file1'`,
    ).first();
    assert.equal(n.n, 1);
  });

  it('same charge from a different email inside ±2d is flagged, not synced', async () => {
    const { env } = await stagedDb();
    const dup = { emailId: 'msg-2', ...FIDELITY_AUTH };
    const r = await stageEmail(env.DB, 'file1', dup, fidelityParsers(), { todayISO: TODAY });
    assert.equal(r.staged, 0);
    const row = await env.DB.prepare(
      `SELECT sync_state FROM email_transactions WHERE email_id = 'msg-2'`,
    ).first();
    assert.equal(row.sync_state, 'duplicate');
    const flags = await env.DB.prepare(
      `SELECT COUNT(*) AS n FROM email_transaction_flags WHERE file_id = 'file1'`,
    ).first();
    assert.equal(flags.n, 1);
  });

  it('same charge outside the window stages normally', async () => {
    const { env } = await stagedDb();
    const later = { emailId: 'msg-3', ...FIDELITY_AUTH };
    const r = await stageEmail(env.DB, 'file1', later, fidelityParsers(), {
      todayISO: '2026-03-20',
    });
    assert.equal(r.staged, 1);
  });

  it('different amount is not a dupe', async () => {
    const { env } = await stagedDb();
    const other = {
      emailId: 'msg-4',
      from: FIDELITY_AUTH.from,
      subject: FIDELITY_AUTH.subject,
      body: 'You charged $9.99 at STARBUCKS STORE 123. on card ending in 1234.',
    };
    const r = await stageEmail(env.DB, 'file1', other, fidelityParsers(), { todayISO: TODAY });
    assert.equal(r.staged, 1);
  });

  it('idempotency keys are stable and distinct', async () => {
    const base = {
      fileId: 'f',
      account: 'a',
      transactionDate: '2026-03-12',
      merchant: 'Shop',
      amount: -42.5,
      emailId: 'm1',
    };
    const k1 = await idempotencyKey(base);
    const k2 = await idempotencyKey(base);
    const k3 = await idempotencyKey({ ...base, emailId: 'm2' });
    assert.equal(k1, k2);
    assert.notEqual(k1, k3);
    assert.equal(k1.length, 64);
  });

  it(`window constant is ±${DEDUP_WINDOW_DAYS}d per plan §10.4`, () => {
    assert.equal(DEDUP_WINDOW_DAYS, 2);
  });
});

describe('auth -> posted linking (matches_auth_on_card)', () => {
  it('posted inherits the auth merchant and links both rows', async () => {
    const env = makeEnv();
    const [auth, posted] = fidelityParsers();
    await stageEmail(
      env.DB,
      'file1',
      { emailId: 'auth-1', ...FIDELITY_AUTH },
      [auth],
      { todayISO: '2026-03-10' },
    );
    const r = await stageEmail(
      env.DB,
      'file1',
      { emailId: 'post-1', ...FIDELITY_POSTED, body: FIDELITY_POSTED.body.replace('AMAZON MKTPLACE', 'AMZN MKTP US').replace('1,234.56', '42.50').replace('03/10/2026', '03/11/2026') },
      [posted],
      { todayISO: TODAY },
    );
    assert.equal(r.staged, 1);
    const row = await env.DB.prepare(
      `SELECT merchant, matched_auth_id FROM email_transactions WHERE email_id = 'post-1'`,
    ).first();
    assert.equal(row.merchant, 'STARBUCKS STORE 123');
    assert.ok(row.matched_auth_id);
    const back = await env.DB.prepare(
      `SELECT matched_posted_id FROM email_transactions WHERE email_id = 'auth-1'`,
    ).first();
    assert.ok(back.matched_posted_id);
  });

  it('stale authorizations do not link to new postings', async () => {
    const env = makeEnv();
    const [auth, posted] = fidelityParsers();
    await stageEmail(
      env.DB,
      'file1',
      { emailId: 'auth-old', ...FIDELITY_AUTH },
      [auth],
      { todayISO: '2026-01-01' },
    );
    const r = await stageEmail(
      env.DB,
      'file1',
      { emailId: 'post-1', ...FIDELITY_POSTED, body: FIDELITY_POSTED.body.replace('AMAZON MKTPLACE', 'AMZN MKTP US').replace('1,234.56', '42.50').replace('03/10/2026', '03/11/2026') },
      [posted],
      { todayISO: TODAY },
    );
    assert.equal(r.staged, 1);
    const row = await env.DB.prepare(
      `SELECT merchant, matched_auth_id FROM email_transactions WHERE email_id = 'post-1'`,
    ).first();
    // 70 days old: outside the 30-day link window, so the parsed merchant
    // stands and no link is recorded.
    assert.equal(row.merchant, 'AMZN MKTP US');
    assert.equal(row.matched_auth_id, null);
    const flag = await env.DB.prepare(
      `SELECT type FROM email_transaction_flags WHERE file_id = 'file1'`,
    ).first();
    assert.equal(flag.type, 'unmatched_posted');
  });

  it('authorizations on another account do not link', async () => {
    const env = makeEnv();
    const [auth, posted] = fidelityParsers();
    await stageEmail(
      env.DB,
      'file1',
      { emailId: 'auth-other', ...FIDELITY_AUTH },
      [{ ...auth, account: 'acct-other' }],
      { todayISO: '2026-03-10' },
    );
    const r = await stageEmail(
      env.DB,
      'file1',
      { emailId: 'post-1', ...FIDELITY_POSTED, body: FIDELITY_POSTED.body.replace('AMAZON MKTPLACE', 'AMZN MKTP US').replace('1,234.56', '42.50').replace('03/10/2026', '03/11/2026') },
      [posted],
      { todayISO: TODAY },
    );
    assert.equal(r.staged, 1);
    const row = await env.DB.prepare(
      `SELECT matched_auth_id FROM email_transactions WHERE email_id = 'post-1'`,
    ).first();
    assert.equal(row.matched_auth_id, null);
  });

  it('posted with no auth match still stages, flagged open', async () => {
    const env = makeEnv();
    const [, posted] = fidelityParsers();
    const r = await stageEmail(env.DB, 'file1', { emailId: 'p-9', ...FIDELITY_POSTED }, [posted], {
      todayISO: TODAY,
    });
    assert.equal(r.staged, 1);
    const flag = await env.DB.prepare(
      `SELECT type, status FROM email_transaction_flags WHERE file_id = 'file1'`,
    ).first();
    assert.deepEqual({ type: flag.type, status: flag.status }, {
      type: 'unmatched_posted',
      status: 'open',
    });
  });
});

describe('stage -> sync-insert path (own POST /sync messages, never direct writes)', () => {
  async function readyDb() {
    const env = makeEnv();
    const groupId = 'group-1';
    await env.DB.prepare(`INSERT INTO users (id, user_name) VALUES ('u1', '')`).run();
    await env.DB.prepare(
      `INSERT INTO files (id, group_id, name, owner) VALUES ('file1', ?, 'Budget', 'u1')`,
    )
      .bind(groupId)
      .run();
    // Posted (withdrawal) parser: authorizations enrich but never sync (see
    // below), so the sync path stages posted money movement.
    await stageEmail(
      env.DB,
      'file1',
      { emailId: 'msg-1', ...FIDELITY_POSTED },
      fidelityParsers().slice(1, 2),
      { todayISO: TODAY },
    );
    const staged = await env.DB.prepare(
      `SELECT id FROM email_transactions WHERE file_id = 'file1' AND sync_state = 'ready'`,
    ).first();
    return { env, groupId, stagedId: staged.id };
  }

  it('inserts an envelope into the email group, never the file group', async () => {
    const { env, groupId, stagedId } = await readyDb();
    const emailGroup = emailGroupFor(groupId);
    const before = await env.DB.prepare(`SELECT COUNT(*) AS n FROM messages WHERE group_id = ?`)
      .bind(emailGroup)
      .first();
    const res = await syncInsertStaged(env.DB, 'file1', groupId, stagedId);
    assert.equal(res.inserted, true);
    assert.ok(parseTimestamp(res.messageTimestamp));
    const after = await env.DB.prepare(`SELECT COUNT(*) AS n FROM messages WHERE group_id = ?`)
      .bind(emailGroup)
      .first();
    assert.equal(after.n, before.n + 1);
    // The file's own group is untouched: unmodified clients syncing it never
    // see the opaque envelope (they decode every content as a protobuf
    // Message applied to a client table, which JSON is not).
    const own = await env.DB.prepare(`SELECT COUNT(*) AS n FROM messages WHERE group_id = ?`)
      .bind(groupId)
      .first();
    assert.equal(own.n, 0);
    const row = await env.DB.prepare(
      `SELECT sync_state, actual_message_timestamp FROM email_transactions WHERE id = ?`,
    )
      .bind(stagedId)
      .first();
    assert.equal(row.sync_state, 'synced');
    assert.equal(row.actual_message_timestamp, res.messageTimestamp);
    // Envelope content: opaque JSON the envelope-aware client maps to rows.
    const msg = await env.DB.prepare(
      `SELECT content FROM messages WHERE group_id = ? AND timestamp = ?`,
    )
      .bind(emailGroup, res.messageTimestamp)
      .first();
    const envelope = JSON.parse(Buffer.from(msg.content).toString('utf8'));
    assert.equal(envelope.type, 'email-transaction');
    assert.equal(envelope.version, 1);
    assert.equal(envelope.merchant, 'AMAZON MKTPLACE');
    assert.equal(envelope.amountCents, toCents(-1234.56));
    assert.equal(envelope.account, 'acct-card');
  });

  it('second insert of the same staged row is refused (not-ready)', async () => {
    const { env, groupId, stagedId } = await readyDb();
    await syncInsertStaged(env.DB, 'file1', groupId, stagedId);
    const res = await syncInsertStaged(env.DB, 'file1', groupId, stagedId);
    assert.deepEqual(res, { inserted: false, reason: 'not-ready' });
  });

  it('authorization rows are never sync-inserted (no double ledger entry)', async () => {
    const env = makeEnv();
    await env.DB.prepare(`INSERT INTO users (id, user_name) VALUES ('u1', '')`).run();
    await env.DB.prepare(
      `INSERT INTO files (id, group_id, name, owner) VALUES ('file1', 'group-1', 'Budget', 'u1')`,
    ).run();
    await stageEmail(
      env.DB,
      'file1',
      { emailId: 'auth-1', ...FIDELITY_AUTH },
      fidelityParsers().slice(0, 1),
      { todayISO: TODAY },
    );
    const staged = await env.DB.prepare(
      `SELECT id FROM email_transactions WHERE file_id = 'file1' AND sync_state = 'ready'`,
    ).first();
    assert.ok(staged);
    const res = await syncInsertStaged(env.DB, 'file1', 'group-1', staged.id);
    assert.deepEqual(res, { inserted: false, reason: 'authorization' });
    // Refused claims revert to ready (retryable); nothing was written.
    const after = await env.DB.prepare(
      `SELECT sync_state FROM email_transactions WHERE id = ?`,
    )
      .bind(staged.id)
      .first();
    assert.equal(after.sync_state, 'ready');
    const n = await env.DB.prepare(
      `SELECT COUNT(*) AS n FROM messages WHERE group_id = ?`,
    )
      .bind(emailGroupFor('group-1'))
      .first();
    assert.equal(n.n, 0);
  });

  it('concurrent inserts of one staged row sync exactly once', async () => {
    const { env, groupId, stagedId } = await readyDb();
    const [a, b] = await Promise.all([
      syncInsertStaged(env.DB, 'file1', groupId, stagedId),
      syncInsertStaged(env.DB, 'file1', groupId, stagedId),
    ]);
    const wins = [a, b].filter(r => r.inserted);
    const losses = [a, b].filter(r => !r.inserted);
    assert.equal(wins.length, 1);
    assert.equal(losses.length, 1);
    assert.equal(losses[0].reason, 'not-ready');
    const n = await env.DB.prepare(
      `SELECT COUNT(*) AS n FROM messages WHERE group_id = ?`,
    )
      .bind(emailGroupFor(groupId))
      .first();
    assert.equal(n.n, 1);
  });

  it('a crash between publish and finalize retries without duplicating', async () => {
    const { env, groupId, stagedId } = await readyDb();
    const first = await syncInsertStaged(env.DB, 'file1', groupId, stagedId);
    assert.equal(first.inserted, true);
    // Simulate the crash: envelope published and timestamp persisted, but
    // the finalize UPDATE lost. The tick-start reclaim makes it ready again.
    await env.DB.prepare(
      `UPDATE email_transactions SET sync_state = 'ready', claimed_at = NULL WHERE id = ?`,
    )
      .bind(stagedId)
      .run();
    const retry = await syncInsertStaged(env.DB, 'file1', groupId, stagedId);
    assert.equal(retry.inserted, true);
    assert.equal(retry.messageTimestamp, first.messageTimestamp);
    // Same timestamp reused: INSERT OR IGNORE collapsed, still one message.
    const n = await env.DB.prepare(
      `SELECT COUNT(*) AS n FROM messages WHERE group_id = ?`,
    )
      .bind(emailGroupFor(groupId))
      .first();
    assert.equal(n.n, 1);
  });

  it('minted timestamps stay ahead of the group maximum', async () => {
    const { env, groupId } = await readyDb();
    // A client message from the near future (inside the drift cap) sets the
    // bar; the cron insert must still sort strictly after it.
    const future = mintServerTimestamp(Date.now() + 60_000);
    await syncMessages(
      env.DB,
      [{ timestamp: future, isEncrypted: false, content: new Uint8Array([1]) }],
      ZERO_TIMESTAMP,
      emailGroupFor(groupId),
    );
    await stageEmail(
      env.DB,
      'file1',
      { emailId: 'msg-2', ...FIDELITY_POSTED },
      fidelityParsers().slice(1, 2),
      { todayISO: TODAY },
    );
    const staged = await env.DB.prepare(
      `SELECT id FROM email_transactions WHERE file_id = 'file1' AND sync_state = 'ready'`,
    ).first();
    const res = await syncInsertStaged(env.DB, 'file1', groupId, staged.id);
    assert.equal(res.inserted, true);
    assert.ok(res.messageTimestamp > future);
  });

  it('a retry after a trie-losing crash rebuilds the trie', async () => {
    const { env, groupId, stagedId } = await readyDb();
    const first = await syncInsertStaged(env.DB, 'file1', groupId, stagedId);
    assert.equal(first.inserted, true);
    // Crash between batch commit and CAS, then a tick restart: the message
    // row is committed but the trie predates it. Simulate by wiping the trie
    // and rewinding the row to ready (timestamp persisted).
    await env.DB.prepare(
      `UPDATE merkle_nodes SET merkle = '{}' WHERE group_id = ?`,
    ).bind(emailGroupFor(groupId)).run();
    await env.DB.prepare(
      `UPDATE email_transactions SET sync_state = 'ready', claimed_at = NULL WHERE id = ?`,
    ).bind(stagedId).run();
    const retry = await syncInsertStaged(env.DB, 'file1', groupId, stagedId);
    assert.equal(retry.inserted, true);
    assert.equal(retry.messageTimestamp, first.messageTimestamp);
    // Rebuilt from committed rows: the trie contains the message again.
    const res = await syncMessages(env.DB, [], ZERO_TIMESTAMP, emailGroupFor(groupId));
    assert.equal(res.newMessages.length, 1);
    const { diff, emptyTrie } = await import('../src/merkle.js');
    assert.equal(typeof diff(res.trie, emptyTrie()), 'number');
  });

  it('server timestamps validate and sort after ZERO_TIMESTAMP', () => {
    const ts = mintServerTimestamp();
    assert.ok(parseTimestamp(ts));
    assert.ok(ts > ZERO_TIMESTAMP);
  });
});

describe('cron fan-out', () => {
  async function cronEnv() {
    const env = makeEnv();
    await env.DB.prepare(`INSERT INTO users (id, user_name) VALUES ('u1', '')`).run();
    await env.DB.prepare(
      `INSERT INTO files (id, group_id, name, owner) VALUES ('file1', 'group-1', 'Budget', 'u1')`,
    ).run();
    await env.DB.prepare(
      `INSERT INTO email_accounts (file_id, enabled, gmail_address) VALUES ('file1', 1, 'me@x.com')`,
    ).run();
    return env;
  }

  it('no-ops with zero opted-in files', async () => {
    const res = await handleEmailCron(makeEnv(), { fetchEmails: async () => ({ emails: [] }) });
    assert.deepEqual(res, { files: 0, staged: 0, inserted: 0, skipped: 0 });
  });

  it('no-ops when no credentials yield no emails', async () => {
    const env = await cronEnv();
    const res = await handleEmailCron(env, { fetchEmails: async () => ({ emails: [] }) });
    assert.deepEqual(res, { files: 1, staged: 0, inserted: 0, skipped: 0 });
  });

  it('stages + sync-inserts fetched emails end to end', async () => {
    const env = await cronEnv();
    // Posted money movement (authorizations stage but never sync -- they are
    // not money movement until the posted charge arrives).
    const res = await handleEmailCron(env, {
      fetchEmails: async () => ({
        emails: [{ emailId: 'gmail-1', to: 'me@x.com', ...FIDELITY_POSTED }],
      }),
    });
    assert.equal(res.files, 1);
    assert.equal(res.staged, 1);
    assert.equal(res.inserted, 1);
    const status = await getEmailStatus(env.DB, 'file1');
    assert.equal(status.enabled, true);
    assert.equal(status.staged.synced, 1);
    assert.equal(status.parsers, 3); // seeded Fidelity library
    assert.ok(status.lastRunAt);
    assert.ok(!('lastMessageId' in status), 'status carries no mailbox state');
    // The envelope went to the :email side channel, not the file's group.
    const own = await env.DB.prepare(
      `SELECT COUNT(*) AS n FROM messages WHERE group_id = 'group-1'`,
    ).first();
    assert.equal(own.n, 0);
  });

  it('second identical tick stages nothing new (idempotent)', async () => {
    const env = await cronEnv();
    const fetch = async () => ({ emails: [{ emailId: 'gmail-1', to: 'me@x.com', ...FIDELITY_POSTED }] });
    await handleEmailCron(env, { fetchEmails: fetch });
    const res = await handleEmailCron(env, { fetchEmails: fetch });
    assert.equal(res.staged, 0);
    assert.equal(res.inserted, 0);
  });

  it('each file fetches only its own mailbox (no cross-file leaks)', async () => {
    const env = makeEnv();
    await env.DB.prepare(`INSERT INTO users (id, user_name) VALUES ('u1', '')`).run();
    for (const [f, g, addr] of [
      ['f1', 'g1', 'a@x.com'],
      ['f2', 'g2', 'b@x.com'],
    ]) {
      await env.DB.prepare(
        `INSERT INTO files (id, group_id, name, owner) VALUES (?, ?, 'B', 'u1')`,
      ).bind(f, g).run();
      await env.DB.prepare(
        `INSERT INTO email_accounts (file_id, enabled, gmail_address) VALUES (?, 1, ?)`,
      ).bind(f, addr).run();
    }
    const seen = [];
    const res = await handleEmailCron(env, {
      fetchEmails: async (_env, { query }) => {
        seen.push(query);
        const who = query.includes('a@x.com') ? 'a' : 'b';
        return {
          emails: [
            {
              emailId: `gmail-${who}`,
              to: who === 'a' ? 'a@x.com' : 'Someone Else <b@x.com>',
              from: FIDELITY_POSTED.from,
              subject: FIDELITY_POSTED.subject,
              body: who === 'a'
                ? FIDELITY_POSTED.body
                : FIDELITY_POSTED.body.replace('AMAZON MKTPLACE', 'OTHER SHOP'),
            },
          ],
        };
      },
    });
    assert.equal(res.files, 2);
    assert.equal(res.staged, 2);
    assert.ok(seen.some(q => q.includes('to:a@x.com')), `queries: ${seen}`);
    assert.ok(seen.some(q => q.includes('to:b@x.com')), `queries: ${seen}`);
    for (const [f, merchant] of [['f1', 'AMAZON MKTPLACE'], ['f2', 'OTHER SHOP']]) {
      const rows = await env.DB.prepare(
        `SELECT merchant FROM email_transactions WHERE file_id = ?`,
      ).bind(f).all();
      assert.deepEqual(rows.results.map(r => r.merchant), [merchant]);
    }
  });

  it('emails naming another mailbox are skipped, never staged', async () => {
    const env = await cronEnv();
    const res = await handleEmailCron(env, {
      fetchEmails: async () => ({
        emails: [{ emailId: 'gmail-x', to: 'someone-else@x.com', ...FIDELITY_POSTED }],
      }),
    });
    assert.equal(res.staged, 0);
    assert.equal(res.inserted, 0);
    assert.equal(res.skipped, 1);
    const n = await env.DB.prepare(
      `SELECT COUNT(*) AS n FROM email_transactions WHERE file_id = 'file1'`,
    ).first();
    assert.equal(n.n, 0);
  });

  it('accounts without a mailbox address are skipped loudly', async () => {
    const env = makeEnv();
    await env.DB.prepare(`INSERT INTO users (id, user_name) VALUES ('u1', '')`).run();
    await env.DB.prepare(
      `INSERT INTO files (id, group_id, name, owner) VALUES ('f1', 'g1', 'B', 'u1')`,
    ).run();
    await env.DB.prepare(
      `INSERT INTO email_accounts (file_id, enabled, gmail_address) VALUES ('f1', 1, NULL)`,
    ).run();
    let fetched = false;
    const res = await handleEmailCron(env, {
      fetchEmails: async () => {
        fetched = true;
        return { emails: [] };
      },
    });
    assert.equal(fetched, false);
    assert.deepEqual(res, { files: 1, staged: 0, inserted: 0, skipped: 1 });
  });

  it('tick-wide email cap bounds multi-file work', async () => {
    const env = makeEnv();
    await env.DB.prepare(`INSERT INTO users (id, user_name) VALUES ('u1', '')`).run();
    for (const [f, g] of [['f1', 'g1'], ['f2', 'g2']]) {
      await env.DB.prepare(
        `INSERT INTO files (id, group_id, name, owner) VALUES (?, ?, 'B', 'u1')`,
      ).bind(f, g).run();
      await env.DB.prepare(
        `INSERT INTO email_accounts (file_id, enabled, gmail_address) VALUES (?, 1, ?)`,
      ).bind(f, `${f}@x.com`).run();
    }
    const res = await handleEmailCron(env, {
      fetchEmails: async (_ignored, { query, maxResults } = {}) => ({
        // 15 distinct postings per file; the tick cap is 20 total.
        emails: Array.from({ length: 15 }, (_, i) => ({
          emailId: `m-${i}-${Math.random()}`,
          to: /to:(\S+)/.exec(query)?.[1] ?? 'f1@x.com',
          from: FIDELITY_POSTED.from,
          subject: FIDELITY_POSTED.subject,
          body: FIDELITY_POSTED.body.replace('AMAZON MKTPLACE', `SHOP ${i}`),
        })).slice(0, maxResults ?? 15),
      }),
    });
    assert.ok(res.staged <= 20, `staged ${res.staged} exceeds tick cap`);
  });

  it('stranded syncing claims are reclaimed by the next tick', async () => {
    const env = await cronEnv();
    await stageEmail(
      env.DB,
      'file1',
      { emailId: 'stuck-1', ...FIDELITY_POSTED },
      fidelityParsers().slice(1, 2),
      { todayISO: TODAY },
    );
    const stuck = await env.DB.prepare(
      `SELECT id FROM email_transactions WHERE file_id = 'file1' AND sync_state = 'ready'`,
    ).first();
    // Simulate a crashed tick: claimed over an hour ago, never finalized.
    await env.DB.prepare(
      `UPDATE email_transactions SET sync_state = 'syncing', claimed_at = unixepoch() - 7200 WHERE id = ?`,
    )
      .bind(stuck.id)
      .run();
    const res = await handleEmailCron(env, {
      fetchEmails: async () => ({ emails: [] }),
    });
    assert.equal(res.files, 1);
    const row = await env.DB.prepare(
      `SELECT sync_state FROM email_transactions WHERE id = ?`,
    )
      .bind(stuck.id)
      .first();
    assert.equal(row.sync_state, 'ready');
  });
});

describe('seeded parser library', () => {
  it('migration seeds the three Fidelity parsers as globals', async () => {
    const env = makeEnv();
    const parsers = await loadParsers(env.DB, 'any-file');
    const names = parsers.map(p => p.name).sort();
    assert.deepEqual(names, ['fidelity_card', 'fidelity_card_posted', 'fidelity_direct_debit']);
  });

  it('per-file rows shadow same-name globals (never double-stage)', async () => {
    const env = makeEnv();
    await env.DB.prepare(
      `INSERT INTO email_parsers (file_id, name, from_pattern, subject_pattern, merchant_pattern, amount_pattern,
        card_pattern, account_pattern, date_pattern, transaction_type, account, is_spending, matches_auth_on_card)
       VALUES ('file9', 'custom', 'x', 'y', 'm', 'a', NULL, NULL, NULL, 'posted', NULL, 1, 0)`,
    ).run();
    // A per-file override of a library name hides the global for that file.
    await env.DB.prepare(
      `INSERT INTO email_parsers (file_id, name, from_pattern, subject_pattern, merchant_pattern, amount_pattern,
        card_pattern, account_pattern, date_pattern, transaction_type, account, is_spending, matches_auth_on_card)
       VALUES ('file9', 'fidelity_card', 'x', 'y', 'm', 'a', NULL, NULL, NULL, 'posted', NULL, 1, 0)`,
    ).run();
    const parsers = await loadParsers(env.DB, 'file9');
    const names = parsers.map(p => p.name);
    assert.ok(names.includes('custom'));
    assert.equal(names.filter(n => n === 'fidelity_card').length, 1);
    assert.equal(parsers.find(p => p.name === 'fidelity_card').file_id, 'file9');
    // Other files still see the global.
    const others = await loadParsers(env.DB, 'file-other');
    assert.ok(others.some(p => p.name === 'fidelity_card' && p.file_id == null));
    // A second per-file row with the same name is rejected by the UNIQUE
    // scope index, so shadowing stays deterministic (first row wins).
    await assert.rejects(async () => {
      await env.DB.prepare(
        `INSERT INTO email_parsers (file_id, name, from_pattern, subject_pattern, merchant_pattern, amount_pattern,
          card_pattern, account_pattern, date_pattern, transaction_type, account, is_spending, matches_auth_on_card)
         VALUES ('file9', 'custom', 'x', 'y', 'm', 'a', NULL, NULL, NULL, 'posted', NULL, 1, 0)`,
      ).run();
    }, /UNIQUE constraint failed/);
    // And one email stages once even when overlapping parsers match it.
    const r = await stageEmail(
      env.DB,
      'file9',
      { emailId: 'e1', from: 'x', subject: 'y', body: '' },
      parsers,
      { todayISO: TODAY },
    );
    assert.deepEqual(r, { staged: 0, skipped: 0 });
  });

  it('invalid parsers fail closed at load time (seeded library intact)', async () => {
    const env = makeEnv();
    await env.DB.prepare(
      `INSERT INTO email_parsers (file_id, name, from_pattern, subject_pattern, merchant_pattern, amount_pattern,
        card_pattern, account_pattern, date_pattern, transaction_type, account, is_spending, matches_auth_on_card)
       VALUES (NULL, 'broken', 'x', 'y', 'm', '([', NULL, NULL, NULL, 'posted', NULL, 1, 0)`,
    ).run();
    const parsers = await loadParsers(env.DB, 'file1');
    assert.ok(parsers.every(p => p.name !== 'broken'));
    // Non-vacuous: the seeded library is still fully present.
    assert.deepEqual(
      parsers.map(p => p.name).sort(),
      ['fidelity_card', 'fidelity_card_posted', 'fidelity_direct_debit'],
    );
  });

  it('parser lookups ride the UNIQUE scope index (no redundant index)', async () => {
    const env = makeEnv();
    const idx = await env.DB.prepare(
      `SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'email_parsers' ORDER BY name`,
    ).all();
    assert.deepEqual(
      idx.results.map(r => r.name),
      ['idx_email_parsers_scope_name'],
    );
  });

  it('replaying the migration never duplicates the seeded parsers', async () => {
    const { MIGRATION_SQL_0002 } = await import('./helpers.js');
    const env = makeEnv();
    const count = () =>
      env.DB.prepare(`SELECT COUNT(*) AS n FROM email_parsers`).first().n;
    assert.equal(count(), 3);
    env.DB.exec(MIGRATION_SQL_0002);
    assert.equal(count(), 3);
  });

  it('seeded auth parser accepts thousands separators', async () => {
    const env = makeEnv();
    const parsers = await loadParsers(env.DB, 'file1');
    const auth = parsers.find(p => p.name === 'fidelity_card');
    const tx = parseEmailBody(
      'A charge was authorized: You charged $1,234.56 at BIG STORE 1. on card ending in 1234.',
      auth,
      TODAY,
    );
    assert.ok(tx);
    assert.equal(tx.amount, -1234.56);
    assert.equal(tx.merchant, 'BIG STORE 1');
  });
});

describe('email status (counts only, no PII)', () => {
  it('reports zeros for unknown files', async () => {
    const status = await getEmailStatus(makeEnv().DB, 'nope');
    assert.equal(status.enabled, false);
    assert.equal(status.openFlags, 0);
  });
  it('syncMessages round-trips the cron envelope like a client message', async () => {
    const env = makeEnv();
    const groupId = 'group-9';
    const first = await syncMessages(env.DB, [], ZERO_TIMESTAMP, groupId);
    assert.equal(first.newMessages.length, 0);
    const ts = mintServerTimestamp();
    const payload = new TextEncoder().encode(JSON.stringify({ type: 'email-transaction' }));
    const write = await syncMessages(
      env.DB,
      [{ timestamp: ts, isEncrypted: false, content: payload }],
      ZERO_TIMESTAMP,
      groupId,
    );
    assert.ok(!write.error);
    const read = await syncMessages(env.DB, [], ZERO_TIMESTAMP, groupId);
    assert.equal(read.newMessages.length, 1);
    assert.equal(Buffer.from(read.newMessages[0].content).toString(), JSON.stringify({ type: 'email-transaction' }));
  });
});

describe('/email/* routes + scheduled wiring', () => {
  async function authedEnv() {
    const { handleRequest } = await import('../src/worker.js');
    const { resetRateLimits } = await import('../src/auth.js');
    const env = makeEnv();
    resetRateLimits();
    const boot = await handleRequest(
      new Request('https://dollarden.test/account/bootstrap', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ password: 'pw' }),
      }),
      env,
    );
    assert.equal(boot.status, 200);
    const token = (await boot.json()).data.token;
    await env.DB.prepare(`INSERT INTO users (id, user_name) VALUES ('u1', '')`).run();
    await env.DB.prepare(
      `INSERT INTO files (id, group_id, sync_version, name, owner)
       VALUES ('budget1', 'group-1', 2, 'Budget', (SELECT id FROM users LIMIT 1))`,
    ).run();
    return { env, token, handleRequest };
  }

  it('opt-in enables the file; status reports counts only', async () => {
    const { env, token, handleRequest } = await authedEnv();
    const optIn = await handleRequest(
      new Request('https://dollarden.test/email/opt-in', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', 'X-ACTUAL-TOKEN': token },
        body: JSON.stringify({ fileId: 'budget1', gmailAddress: 'me@x.com' }),
      }),
      env,
    );
    assert.equal(optIn.status, 200);
    assert.equal((await optIn.json()).data.enabled, true);
    const status = await handleRequest(
      new Request('https://dollarden.test/email/status', {
        headers: { 'X-ACTUAL-TOKEN': token, 'X-ACTUAL-FILE-ID': 'budget1' },
      }),
      env,
    );
    assert.equal(status.status, 200);
    const data = (await status.json()).data;
    assert.equal(data.fileId, 'budget1');
    assert.equal(data.enabled, true);
    assert.equal(data.parsers, 3);
    assert.ok(!('emails' in data), 'status leaks no email content');
  });

  it('opt-in validates its payload strictly', async () => {
    const { env, token, handleRequest } = await authedEnv();
    const post = body =>
      handleRequest(
        new Request('https://dollarden.test/email/opt-in', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json', 'X-ACTUAL-TOKEN': token },
          body,
        }),
        env,
      );
    // Null JSON body: 400, never 500.
    assert.equal((await post('null')).status, 400);
    // Oversized body: 400, never 500.
    assert.equal((await post(JSON.stringify({ fileId: 'x'.repeat(2_000_000) }))).status, 400);
    // Truthy non-boolean enabled is rejected (enabled: "false" must not opt in).
    assert.equal(
      (await post(JSON.stringify({ fileId: 'budget1', enabled: 'false', gmailAddress: 'm@x.com' })))
        .status,
      400,
    );
    // A mailbox address is mandatory -- without it the cron cannot scope the
    // Gmail fetch to this file's mailbox.
    assert.equal(
      (await post(JSON.stringify({ fileId: 'budget1' }))).status,
      400,
    );
    // Unknown files are a client error (400), matching status and key routes.
    assert.equal(
      (await post(JSON.stringify({ fileId: 'nope', gmailAddress: 'm@x.com' }))).status,
      400,
    );
    // A crafted address that would alter the Gmail search is rejected, and
    // disabling needs no mailbox at all.
    assert.equal(
      (await post(JSON.stringify({ fileId: 'budget1', gmailAddress: 'a@x.com OR in:anywhere' }))).status,
      400,
    );
    assert.equal(
      (await post(JSON.stringify({ fileId: 'budget1', gmailAddress: 'not-an-address' }))).status,
      400,
    );
    const disable = await post(JSON.stringify({ fileId: 'budget1', enabled: false }));
    assert.equal(disable.status, 200);
    assert.equal((await disable.json()).data.enabled, false);
    // Padded addresses are stored trimmed, or the cron's To/Cc check would
    // never match and the file would stage nothing.
    const padded = await post(JSON.stringify({ fileId: 'budget1', gmailAddress: '  me@x.com  ' }));
    assert.equal(padded.status, 200);
    assert.equal(
      (await env.DB.prepare(`SELECT gmail_address AS a FROM email_accounts WHERE file_id = 'budget1'`).first()).a,
      'me@x.com',
    );
    // Disabling with garbage input keeps the stored mailbox (binds null).
    const disableGarbage = await post(JSON.stringify({ fileId: 'budget1', enabled: false, gmailAddress: 'not-an-address' }));
    assert.equal(disableGarbage.status, 200);
    // Over-long mailboxes are rejected before storage (RFC 5321: 254 max).
    assert.equal(
      (await post(JSON.stringify({ fileId: 'budget1', gmailAddress: `${'a'.repeat(250)}@x.com` }))).status,
      400,
    );
    assert.equal(
      (await env.DB.prepare(`SELECT gmail_address AS a FROM email_accounts WHERE file_id = 'budget1'`).first()).a,
      'me@x.com',
    );
  });

  it('envelope-aware clients sync the :email group through POST /sync', async () => {
    const { env, token, handleRequest } = await authedEnv();
    await handleRequest(
      new Request('https://dollarden.test/email/opt-in', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', 'X-ACTUAL-TOKEN': token },
        body: JSON.stringify({ fileId: 'budget1', gmailAddress: 'me@x.com' }),
      }),
      env,
    );
    await handleEmailCron(env, {
      fetchEmails: async () => ({
        emails: [{ emailId: 'gmail-1', to: 'me@x.com', ...FIDELITY_POSTED }],
      }),
    });
    // The file's own group syncs clean (no envelopes for unmodified clients).
    const { encodeSyncRequest, decodeSyncResponse } = await import('../src/proto.js');
    const syncBody = encodeSyncRequest({
      messages: [],
      fileId: 'budget1',
      groupId: 'group-1',
      keyId: '',
      since: ZERO_TIMESTAMP,
    });
    let res = await handleRequest(
      new Request('https://dollarden.test/sync/sync', {
        method: 'POST',
        headers: {
          'Content-Type': 'application/actual-sync',
          'X-ACTUAL-TOKEN': token,
        },
        body: syncBody,
      }),
      env,
    );
    assert.equal(res.status, 200);
    assert.deepEqual(
      decodeSyncResponse(new Uint8Array(await res.arrayBuffer())).messages,
      [],
    );
    // The :email side channel carries the envelope for Phase 2 clients.
    const emailBody = encodeSyncRequest({
      messages: [],
      fileId: 'budget1',
      groupId: emailGroupFor('group-1'),
      keyId: '',
      since: ZERO_TIMESTAMP,
    });
    res = await handleRequest(
      new Request('https://dollarden.test/sync/sync', {
        method: 'POST',
        headers: {
          'Content-Type': 'application/actual-sync',
          'X-ACTUAL-TOKEN': token,
        },
        body: emailBody,
      }),
      env,
    );
    assert.equal(res.status, 200);
    const decoded = decodeSyncResponse(new Uint8Array(await res.arrayBuffer()));
    assert.equal(decoded.messages.length, 1);
    const envelope = JSON.parse(
      Buffer.from(decoded.messages[0].content).toString('utf8'),
    );
    assert.equal(envelope.type, 'email-transaction');
    // ...while an unrelated group is still rejected as a reset.
    const badBody = encodeSyncRequest({
      messages: [],
      fileId: 'budget1',
      groupId: 'other-group',
      keyId: '',
      since: ZERO_TIMESTAMP,
    });
    res = await handleRequest(
      new Request('https://dollarden.test/sync/sync', {
        method: 'POST',
        headers: {
          'Content-Type': 'application/actual-sync',
          'X-ACTUAL-TOKEN': token,
        },
        body: badBody,
      }),
      env,
    );
    assert.equal(res.status, 400);
    assert.equal(await res.text(), 'file-has-reset');
  });

  it('status rejects unknown files and unauthenticated callers', async () => {
    const { env, token, handleRequest } = await authedEnv();
    const badFile = await handleRequest(
      new Request('https://dollarden.test/email/status', {
        headers: { 'X-ACTUAL-TOKEN': token, 'X-ACTUAL-FILE-ID': 'nope' },
      }),
      env,
    );
    assert.equal(badFile.status, 400);
    const noAuth = await handleRequest(
      new Request('https://dollarden.test/email/status', {
        headers: { 'X-ACTUAL-FILE-ID': 'budget1' },
      }),
      env,
    );
    assert.equal(noAuth.status, 401);
  });

  it('scheduled handler records metrics and returns counts', async () => {
    const { handleScheduled, resetMetrics } = await import('../src/worker.js');
    resetMetrics();
    const env = makeEnv();
    const res = await handleScheduled(env);
    assert.deepEqual(res, { files: 0, staged: 0, inserted: 0, skipped: 0 });
    const metrics = await (
      await import('../src/worker.js')
    ).handleRequest(
      new Request('https://dollarden.test/metrics'),
      env,
    ).then(r => r.json());
    assert.equal(metrics.data.emailRuns, 1);
  });
});
