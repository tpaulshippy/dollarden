// Dollar Den Phase 1 Worker -- thin Cloudflare shim replacing actual-server.
// Route map mirrors upstream mounts (sync-server/src/app.ts):
//   /sync/*   <- app-sync.ts   (protobuf sync, file blobs)
//   /account/*<- app-account.js (password auth, sessions, prefs)
// plus GET /health and GET /metrics (plan §10.5).
// Bank-provider routes (/simplefin, /gocardless, ...), /api-keys, /secret,
// /admin, /openid and /cors-proxy are intentionally absent (Phase 1.5 adds
// the email-sync cron + /email/* only; aggregators follow later).
//
// Protocol compat: unmodified upstream web client syncs against this worker.
// The expensive protocol pieces (CRDT merge, rules engine, E2E crypto, bank
// normalization) stay in the client; per request the worker only verifies a
// JWT, runs indexed D1 SELECT-since + batched INSERTs, and touches R2.

import {
  consumeRateLimit,
  getRequestToken,
  getSession,
  hashPassword,
  isValidPassword,
  recordAuthSuccess,
  signToken,
  TOKEN_TTL_SECONDS_DEFAULT,
  tooManyRequests,
  verifyPassword,
} from './auth.js';
import { authenticateDevice } from './deviceAuth.js';
import { createInvite, enrollDevice, getBinding, revokeDevice } from './devices.js';
import { E2E_HASH_RE, validateE2EPushBatch } from './e2e.js';
import { decodeSyncRequest, encodeSyncResponse } from './proto.js';
import { emailGroupFor, getEmailStatus, handleEmailCron } from './email.js';
import { resetGroup, syncMessages } from './sync.js';
import {
  isValidFileId,
  isValidGroupId,
  rowToFile,
  validateSyncedFile,
  validateUploadedFile,
} from './validation.js';

export const VERSION = '0.1.0';

// 20MB body caps (upstream defaults for file/blob uploads).
const MAX_BODY_BYTES = 20 * 1024 * 1024;
const MAX_JSON_BYTES = 1024 * 1024;

// v2 envelope body cap (1 MiB, byte-based): PUT rejects a larger
// declared Content-Length BEFORE authenticateDevice reads the body, then
// re-checks the actual byte length after reading (a lying header must not
// slip a huge body through). DELETE is gone (410) and reads no body.
const E2E_MAX_BODY_BYTES = 1_048_576;
// D1 batch chunk size for v2 envelope upserts (matches sync.js).
const E2E_UPSERT_CHUNK = 100;

const metrics = {
  startTime: Date.now(),
  syncRequests: 0,
  syncMessagesIn: 0,
  syncMessagesOut: 0,
  syncErrors: 0,
  authLogins: 0,
  emailRuns: 0,
  emailStaged: 0,
  emailInserted: 0,
  emailLastRun: null,
};

export function resetMetrics() {
  metrics.startTime = Date.now();
  metrics.syncRequests = 0;
  metrics.syncMessagesIn = 0;
  metrics.syncMessagesOut = 0;
  metrics.syncErrors = 0;
  metrics.authLogins = 0;
  metrics.emailRuns = 0;
  metrics.emailStaged = 0;
  metrics.emailInserted = 0;
  metrics.emailLastRun = null;
}

function json(data, status = 200) {
  return new Response(JSON.stringify(data), {
    status,
    headers: { 'Content-Type': 'application/json' },
  });
}

const ok = data => json({ status: 'ok', data });
const err = (reason, status = 400, extra) =>
  json({ status: 'error', reason, ...extra }, status);

function getJwtSecret(env) {
  return env.JWT_SECRET || '';
}

function getTtl(env) {
  const v = Number(env.SESSION_TTL_SECONDS);
  return Number.isFinite(v) && v > 0 ? v : TOKEN_TTL_SECONDS_DEFAULT;
}

function clientIp(req) {
  return (
    req.headers.get('cf-connecting-ip') ||
    req.headers.get('x-forwarded-for')?.split(',')[0]?.trim() ||
    'unknown'
  );
}

async function readJson(req) {
  const text = await req.text();
  if (text.length > MAX_JSON_BYTES) return { tooLarge: true };
  if (!text) return { body: {} };
  try {
    const body = JSON.parse(text);
    // JSON `null` (or a number/string/array) must not reach handlers: they
    // dereference `body.password` etc., which turned malformed input into a
    // 500. Only plain objects are valid request bodies.
    if (!body || typeof body !== 'object' || Array.isArray(body)) {
      return { invalid: true };
    }
    return { body };
  } catch {
    return { invalid: true };
  }
}

async function readBytes(req) {
  const declared = req.headers.get('content-length');
  if (declared != null && Number(declared) > MAX_BODY_BYTES) {
    return { tooLarge: true };
  }
  const buf = new Uint8Array(await req.arrayBuffer());
  if (buf.length > MAX_BODY_BYTES) return { tooLarge: true };
  return { bytes: buf };
}

// Token from JSON body (`token`, like upstream `post(..., { token })` calls)
// or from the X-ACTUAL-TOKEN header (like `postBinary`/`fetchJSON` calls).
function extractToken(req, body) {
  if (body && typeof body.token === 'string' && body.token) return body.token;
  return getRequestToken(req);
}

async function requireSession(req, env, body) {
  const secret = getJwtSecret(env);
  if (!secret) return { response: err('server-misconfigured', 500) };
  const token = extractToken(req, body);
  if (!token) {
    return {
      response: json(
        { status: 'error', reason: 'unauthorized', details: 'token-not-found' },
        401,
      ),
    };
  }
  const session = await getSession(env.DB, secret, token);
  if (!session) {
    return {
      response: json(
        { status: 'error', reason: 'unauthorized', details: 'token-not-found' },
        401,
      ),
    };
  }
  return { session };
}

async function findUser(db, userId) {
  return db.prepare('SELECT * FROM users WHERE id = ?').bind(userId).first();
}

async function defaultUser(db) {
  return db.prepare('SELECT * FROM users WHERE user_name = ?').bind('').first();
}

async function isBootstrapped(db) {
  const row = await db.prepare('SELECT COUNT(*) AS n FROM users').first();
  return (row?.n ?? 0) > 0;
}

function fileAccessError(file, userId) {
  // Phase 1 is single-user: the owner check subsumes upstream's owner-or-
  // shared-access rule (no user_access table yet).
  if (!file) return 'file-not-found';
  if (file.owner !== userId) return 'file-access-not-allowed';
  return null;
}

// --- /account/* ---

async function handleNeedsBootstrap(req, env) {
  void req;
  const bootstrapped = await isBootstrapped(env.DB);
  return ok({
    bootstrapped,
    loginMethod: 'password',
    availableLoginMethods: bootstrapped
      ? [{ method: 'password', active: true, displayName: 'Password' }]
      : [],
    multiuser: false,
  });
}

async function handleLoginMethods() {
  return json({
    status: 'ok',
    methods: [{ method: 'password', displayName: 'Password', active: true }],
  });
}

async function issueSession(env, userId) {
  const secret = getJwtSecret(env);
  const ttl = getTtl(env);
  const token = await signToken({ secret, userId, ttlSeconds: ttl });
  const expiresAt = Math.floor(Date.now() / 1000) + ttl;
  await env.DB.prepare(
    'INSERT INTO sessions (token, user_id, expires_at, auth_method) VALUES (?, ?, ?, ?)',
  )
    .bind(token, userId, expiresAt, 'password')
    .run();
  return token;
}

async function handleBootstrap(req, env) {
  if (!getJwtSecret(env)) return err('server-misconfigured', 500);
  const ip = clientIp(req);
  if (!consumeRateLimit(`bootstrap:${ip}`)) return tooManyRequests();
  const { body, invalid, tooLarge } = await readJson(req);
  if (invalid || tooLarge) {
    return err('invalid-login-settings');
  }
  // Fast path; the INSERT below is conditional on the table being empty, so
  // concurrent first requests cannot create two users (single statement =
  // atomic claim, no check-then-insert race).
  if (await isBootstrapped(env.DB)) {
    return err('already-bootstrapped');
  }
  if (!isValidPassword(body.password)) {
    return err('invalid-password');
  }
  const userId = crypto.randomUUID();
  const passwordHash = await hashPassword(body.password);
  const claimed = await env.DB.prepare(
    `INSERT INTO users (id, user_name, display_name, password_hash, role, enabled, owner)
     SELECT ?, '', '', ?, 'ADMIN', 1, 1 WHERE NOT EXISTS (SELECT 1 FROM users)`,
  )
    .bind(userId, passwordHash)
    .run();
  if (claimed.meta.changes !== 1) {
    return err('already-bootstrapped');
  }
  const token = await issueSession(env, userId);
  recordAuthSuccess(`bootstrap:${ip}`);
  metrics.authLogins += 1;
  return ok({ token });
}

async function handleLogin(req, env) {
  if (!getJwtSecret(env)) return err('server-misconfigured', 500);
  const ip = clientIp(req);
  if (!consumeRateLimit(`login:${ip}`)) return tooManyRequests();
  const { body, invalid, tooLarge } = await readJson(req);
  if (invalid || tooLarge) {
    return err('invalid-password');
  }
  const fail = () => {
    return err('invalid-password');
  };
  if (!isValidPassword(body.password)) return fail();
  const user = await defaultUser(env.DB);
  if (!user || !user.password_hash) return fail();
  if (!(await verifyPassword(body.password, user.password_hash))) return fail();
  const token = await issueSession(env, user.id);
  recordAuthSuccess(`login:${ip}`);
  metrics.authLogins += 1;
  return ok({ token });
}

async function handleLogout(req, env) {
  const { body, invalid, tooLarge } = await readJson(req);
  if (invalid || tooLarge) return err('invalid-token');
  const token = extractToken(req, body);
  if (typeof token !== 'string' || !token) return err('invalid-token');
  await env.DB.prepare('DELETE FROM sessions WHERE token = ?')
    .bind(token)
    .run();
  return ok({});
}

async function handleChangePassword(req, env) {
  const ip = clientIp(req);
  // Guessing the current password with a valid session is otherwise
  // unlimited: same failure budget as login (upstream throttles login;
  // change-password gets the identical per-IP window here).
  if (!consumeRateLimit(`change-password:${ip}`)) return tooManyRequests();
  const { body, invalid, tooLarge } = await readJson(req);
  if (invalid || tooLarge) return err('invalid-password');
  const { session, response } = await requireSession(req, env, body);
  if (!session) return response;
  const user = await findUser(env.DB, session.user_id);
  if (!user || !user.password_hash) return err('invalid-password');
  if (!isValidPassword(body.currentPassword)) {
    return err('invalid-current-password');
  }
  if (!(await verifyPassword(body.currentPassword, user.password_hash))) {
    return err('invalid-current-password');
  }
  if (!isValidPassword(body.password)) return err('invalid-password');
  const next = await hashPassword(body.password);
  await env.DB.batch([
    env.DB.prepare('UPDATE users SET password_hash = ? WHERE id = ?').bind(
      next,
      user.id,
    ),
    env.DB.prepare(
      "DELETE FROM sessions WHERE user_id = ? AND auth_method = 'password'",
    ).bind(user.id),
  ]);
  recordAuthSuccess(`change-password:${ip}`);
  return ok({});
}

async function handleValidate(req, env) {
  const { session, response } = await requireSession(req, env, null);
  if (!session) return response;
  const user = await findUser(env.DB, session.user_id);
  if (!user) return err('unauthorized', 401);
  const prefsRows =
    (await env.DB.prepare('SELECT key, value FROM server_prefs').all())
      .results ?? [];
  const prefs = {};
  for (const r of prefsRows) prefs[r.key] = r.value;
  return ok({
    validated: true,
    userName: user.user_name,
    permission: user.role,
    userId: user.id,
    displayName: user.display_name,
    loginMethod: 'password',
    passwordNeedsUpgrade: false,
    prefs,
  });
}

async function handleServerPrefs(req, env) {
  const { body, invalid, tooLarge } = await readJson(req);
  if (invalid || tooLarge) return err('invalid-prefs');
  const { session, response } = await requireSession(req, env, body);
  if (!session) return response;
  const prefs = body.prefs;
  if (!prefs || typeof prefs !== 'object') return err('invalid-prefs');
  const stmts = Object.entries(prefs).map(([k, v]) =>
    env.DB.prepare(
      'INSERT INTO server_prefs (key, value) VALUES (?, ?) ON CONFLICT (key) DO UPDATE SET value = excluded.value',
    ).bind(String(k), String(v)),
  );
  if (stmts.length > 0) await env.DB.batch(stmts);
  return ok({});
}

// --- /sync/* ---

async function getFile(env, fileId, { includeDeleted = false } = {}) {
  const row = await env.DB.prepare(
    includeDeleted
      ? 'SELECT * FROM files WHERE id = ?'
      : 'SELECT * FROM files WHERE id = ? AND deleted = 0',
  )
    .bind(fileId)
    .first();
  return rowToFile(row);
}

function r2Key(fileId) {
  return `files/${fileId}.blob`;
}

async function handleSync(req, env) {
  const { session, response } = await requireSession(req, env, null);
  if (!session) return response;
  metrics.syncRequests += 1;

  const { bytes, tooLarge } = await readBytes(req);
  if (tooLarge) {
    metrics.syncErrors += 1;
    return new Response('file-too-large', { status: 413 });
  }
  let pb;
  try {
    pb = decodeSyncRequest(bytes);
  } catch (e) {
    console.log('Error parsing sync request', e);
    metrics.syncErrors += 1;
    return json({ status: 'error', reason: 'internal-error' }, 500);
  }

  const fileId = pb.fileId || null;
  const groupId = pb.groupId || null;
  const keyId = pb.keyId || null;
  const since = pb.since || null;
  const messages = pb.messages;

  if (!since) {
    metrics.syncErrors += 1;
    return json(
      {
        details: 'since-required',
        reason: 'unprocessable-entity',
        status: 'error',
      },
      422,
    );
  }

  if (typeof fileId !== 'string' || !isValidFileId(fileId)) {
    metrics.syncErrors += 1;
    return new Response('invalid fileId', { status: 400 });
  }
  const currentFile = await getFile(env, fileId);
  if (!currentFile) {
    metrics.syncErrors += 1;
    return new Response('file-not-found', { status: 400 });
  }
  const access = fileAccessError(currentFile, session.user_id);
  if (access) {
    metrics.syncErrors += 1;
    return new Response(access, { status: 403 });
  }

  const validationError = validateSyncedFile(groupId, keyId, currentFile);
  if (validationError) {
    metrics.syncErrors += 1;
    return new Response(validationError, { status: 400 });
  }

  const result = await syncMessages(env.DB, messages, since, groupId);
  if (result.error) {
    metrics.syncErrors += 1;
    return new Response(result.error, { status: 400 });
  }

  metrics.syncMessagesIn += messages.length;
  metrics.syncMessagesOut += result.newMessages.length;

  const body = encodeSyncResponse({
    messages: result.newMessages.map(m => ({
      timestamp: m.timestamp,
      isEncrypted: m.isEncrypted,
      content: m.content,
    })),
    merkle: JSON.stringify(result.trie),
  });
  return new Response(body, {
    status: 200,
    headers: {
      'Content-Type': 'application/actual-sync',
      'X-ACTUAL-SYNC-METHOD': 'simple',
    },
  });
}

async function handleUploadUserFile(req, env) {
  const { session, response } = await requireSession(req, env, null);
  if (!session) return response;

  const rawName = req.headers.get('x-actual-name');
  if (typeof rawName !== 'string') {
    return new Response('single x-actual-name is required', { status: 400 });
  }
  const name = decodeURIComponent(rawName);
  const fileId = req.headers.get('x-actual-file-id');
  if (!fileId || typeof fileId !== 'string') {
    return new Response('fileId is required', { status: 400 });
  }
  if (!isValidFileId(fileId)) {
    return new Response('invalid fileId', { status: 400 });
  }
  const groupIdHeader = req.headers.get('x-actual-group-id');
  const encryptMeta = req.headers.get('x-actual-encrypt-meta');
  const syncFormatVersion = req.headers.get('x-actual-format');

  let groupId = null;
  if (groupIdHeader != null) {
    if (!isValidGroupId(groupIdHeader)) {
      return new Response('invalid groupId', { status: 400 });
    }
    groupId = groupIdHeader;
  }

  let keyId = null;
  if (encryptMeta) {
    try {
      keyId = JSON.parse(encryptMeta).keyId ?? null;
    } catch {
      return new Response('invalid encrypt meta', { status: 400 });
    }
  }
  const { bytes, tooLarge } = await readBytes(req);
  if (tooLarge) return new Response('file-too-large', { status: 413 });

  // Soft-deleted rows are invisible everywhere else, but upload must still
  // see them: re-uploading a deleted fileId resurrects it (and a blind
  // INSERT would violate the files PK). Resurrection always mints a fresh
  // group -- the tombstoned group and its changelog stay untouched.
  let currentFile = await getFile(env, fileId, { includeDeleted: true });
  const resurrecting = currentFile && currentFile.deleted ? true : false;
  if (currentFile) {
    const access = fileAccessError(currentFile, session.user_id);
    if (access) return new Response(access, { status: 403 });
  }

  if (!resurrecting) {
    const validationError = validateUploadedFile(groupId, keyId, currentFile);
    if (validationError) {
      return new Response(validationError, { status: 400 });
    }
  }

  if (!currentFile || resurrecting) {
    const newGroupId = crypto.randomUUID();
    groupId = newGroupId;
    if (!currentFile) {
      try {
        await env.BUDGET_BLOBS.put(r2Key(fileId), bytes);
      } catch (e) {
        console.log('Error writing file', e);
        return json({ status: 'error' }, 500);
      }
      await env.DB.prepare(
        `INSERT INTO files (id, group_id, sync_version, name, encrypt_meta, encrypt_key_id, owner)
         VALUES (?, ?, ?, ?, ?, ?, ?)`,
      )
        .bind(
          fileId,
          newGroupId,
          syncFormatVersion != null ? Number(syncFormatVersion) : null,
          name,
          encryptMeta,
          keyId,
          session.user_id,
        )
        .run();
    } else {
      // Conditional claim: concurrent re-uploads of the same tombstone each
      // mint a group, but only the winner's UPDATE commits (deleted = 1).
      // Losers reload the now-live row and return ITS group, so a retry can
      // never strand the client on a reset group that loses the last-write
      // race in D1. The blob write happens AFTER the claim: a pre-claim put
      // would let the loser overwrite the winner's bytes while the row keeps
      // the winner's meta (blob/meta from different uploads).
      const won = await env.DB.prepare(
        `UPDATE files SET group_id = ?, sync_version = ?, name = ?,
         encrypt_meta = ?, encrypt_key_id = ?, deleted = 0 WHERE id = ? AND deleted = 1`,
      )
        .bind(
          newGroupId,
          syncFormatVersion != null ? Number(syncFormatVersion) : null,
          name,
          encryptMeta,
          keyId,
          fileId,
        )
        .run();
      if ((won.meta?.changes ?? 0) !== 1) {
        const live = await getFile(env, fileId);
        return ok({ groupId: live ? live.groupId : newGroupId });
      }
      try {
        await env.BUDGET_BLOBS.put(r2Key(fileId), bytes);
      } catch (e) {
        console.log('Error writing file', e);
        // Compensation: the claim above already committed, so roll the row
        // back to its pre-upload state instead of leaving a live file
        // pointing at the tombstone's stale bytes. The retry then behaves
        // like a first attempt.
        await env.DB.prepare(
          `UPDATE files SET group_id = ?, sync_version = ?, name = ?,
           encrypt_meta = ?, encrypt_key_id = ?, deleted = 1 WHERE id = ?`,
        )
          .bind(
            currentFile.groupId,
            currentFile.syncVersion,
            currentFile.name,
            currentFile.encryptMeta,
            currentFile.encryptKeyId,
            fileId,
          )
          .run();
        return json({ status: 'error' }, 500);
      }
    }
    return ok({ groupId });
  }

  if (!groupId) {
    groupId = crypto.randomUUID();
    const minted = await env.DB.prepare(
      'UPDATE files SET group_id = ? WHERE id = ? AND deleted = 0',
    )
      .bind(groupId, fileId)
      .run();
    if ((minted.meta?.changes ?? 0) !== 1) {
      // Tombstoned after the initial read: the file is gone, so report that
      // instead of a groupId whose list/download/sync calls all 404.
      const live = await getFile(env, fileId);
      if (!live) return new Response('file-not-found', { status: 400 });
      groupId = live.groupId;
    }
  }
  // Persist the parsed encrypt key id alongside the meta: user-create-key
  // is not the only writer, and validateSyncedFile compares the two -- an
  // upload carrying encryptMeta without this write would fail every later
  // sync with file-key-mismatch. (Validation above guarantees keyId equals
  // the stored key here, so this write is a no-op except to heal rows
  // written before this fix.) Guarded on deleted = 0: a concurrent delete
  // tombstoning the file after the initial read must not resurrect its data
  // under a groupId the client can never use (list/download/sync all treat
  // tombstones as missing). The blob write runs AFTER the guarded UPDATEs so
  // the guard covers the bytes too -- a tombstoned file's blob is never
  // overwritten (same rule as the resurrection claim above). The put runs
  // after the guarded UPDATE because only a committed row may gain bytes;
  // if the put then fails, the row is compensated below instead of pointing
  // at stale bytes.
  const updated = await env.DB.prepare(
    'UPDATE files SET sync_version = ?, encrypt_meta = ?, encrypt_key_id = ?, name = ? WHERE id = ? AND deleted = 0',
  )
    .bind(
      syncFormatVersion != null ? Number(syncFormatVersion) : null,
      encryptMeta,
      keyId,
      name,
      fileId,
    )
    .run();
  if ((updated.meta?.changes ?? 0) !== 1) {
    return new Response('file-not-found', { status: 400 });
  }
  try {
    await env.BUDGET_BLOBS.put(r2Key(fileId), bytes);
  } catch (e) {
    console.log('Error writing file', e);
    // Compensation: the guarded UPDATE above already committed, so roll the
    // row back to its pre-upload values instead of leaving it pointing at
    // the previous blob. The retry then behaves like a first attempt.
    await env.DB.prepare(
      `UPDATE files SET group_id = ?, sync_version = ?, encrypt_meta = ?,
       encrypt_key_id = ?, name = ? WHERE id = ?`,
    )
      .bind(
        currentFile.groupId,
        currentFile.syncVersion,
        currentFile.encryptMeta,
        currentFile.encryptKeyId,
        currentFile.name,
        fileId,
      )
      .run();
    return json({ status: 'error' }, 500);
  }
  return ok({ groupId });
}

async function handleDownloadUserFile(req, env) {
  const { session, response } = await requireSession(req, env, null);
  if (!session) return response;
  const fileId = req.headers.get('x-actual-file-id');
  if (typeof fileId !== 'string') {
    return new Response('Single file ID is required', { status: 400 });
  }
  if (!isValidFileId(fileId)) {
    return new Response('invalid fileId', { status: 400 });
  }
  const file = await getFile(env, fileId);
  if (!file) {
    return new Response('User or file not found', { status: 400 });
  }
  const access = fileAccessError(file, session.user_id);
  if (access) return new Response(access, { status: 403 });

  const obj = await env.BUDGET_BLOBS.get(r2Key(fileId));
  if (!obj) return err('file-not-found', 404);
  return new Response(await obj.arrayBuffer(), {
    status: 200,
    headers: {
      'Content-Type': 'application/octet-stream',
      'Content-Disposition': `attachment;filename=${fileId}`,
    },
  });
}

function fileToListRow(file) {
  return {
    deleted: file.deleted ? 1 : 0,
    fileId: file.id,
    groupId: file.groupId,
    name: file.name,
    encryptKeyId: file.encryptKeyId ?? null,
    owner: file.owner,
    usersWithAccess: [],
  };
}

async function handleListUserFiles(req, env) {
  const { session, response } = await requireSession(req, env, null);
  if (!session) return response;
  // Soft-deleted files are invisible: the client drives deletes locally and
  // the server must not sync or list tombstones back.
  const rows =
    (
      await env.DB.prepare(
        'SELECT * FROM files WHERE owner = ? AND deleted = 0',
      )
        .bind(session.user_id)
        .all()
    ).results ?? [];
  return ok(rows.map(r => fileToListRow(rowToFile(r))));
}

async function handleGetUserFileInfo(req, env) {
  const { session, response } = await requireSession(req, env, null);
  if (!session) return response;
  const fileId = req.headers.get('x-actual-file-id');
  const file = fileId ? await getFile(env, fileId) : null;
  if (!file) {
    return json({ status: 'error', reason: 'file-not-found' }, 400);
  }
  const access = fileAccessError(file, session.user_id);
  if (access) return new Response(access, { status: 403 });
  let encryptMeta = null;
  try {
    encryptMeta = file.encryptMeta ? JSON.parse(file.encryptMeta) : null;
  } catch {
    encryptMeta = null;
  }
  return ok({
    deleted: file.deleted ? 1 : 0,
    fileId: file.id,
    groupId: file.groupId,
    name: file.name,
    encryptMeta,
    usersWithAccess: [],
  });
}

async function handleUpdateUserFilename(req, env) {
  const { body, invalid, tooLarge } = await readJson(req);
  if (invalid || tooLarge) return err('invalid-payload');
  const { session, response } = await requireSession(req, env, body);
  if (!session) return response;
  const { fileId, name } = body;
  const file = typeof fileId === 'string' ? await getFile(env, fileId) : null;
  if (!file) return new Response('file-not-found', { status: 400 });
  const access = fileAccessError(file, session.user_id);
  if (access) return new Response(access, { status: 403 });
  await env.DB.prepare('UPDATE files SET name = ? WHERE id = ?')
    .bind(String(name ?? file.name), fileId)
    .run();
  return ok({});
}

async function handleDeleteUserFile(req, env) {
  const { body, invalid, tooLarge } = await readJson(req);
  if (invalid || tooLarge)
    return err('fileId-required', 422, { details: 'fileId-required' });
  const { session, response } = await requireSession(req, env, body);
  if (!session) return response;
  const { fileId } = body;
  if (!fileId) {
    return json(
      {
        details: 'fileId-required',
        reason: 'unprocessable-entity',
        status: 'error',
      },
      422,
    );
  }
  // includeDeleted: deleting twice (e.g. client retry after a dropped
  // response) stays idempotent instead of flipping to file-not-found.
  const file = await getFile(env, fileId, { includeDeleted: true });
  if (!file) return new Response('file-not-found', { status: 400 });
  if (file.owner !== session.user_id) {
    return new Response('file-access-not-allowed', { status: 403 });
  }
  if (!file.deleted) {
    await env.DB.batch([
      env.DB.prepare('UPDATE files SET deleted = 1 WHERE id = ?').bind(fileId),
    ]);
  }
  return ok({});
}

async function handleResetUserFile(req, env) {
  const { body, invalid, tooLarge } = await readJson(req);
  if (invalid || tooLarge) return err('invalid-payload');
  const { session, response } = await requireSession(req, env, body);
  if (!session) return response;
  const { fileId } = body;
  const file = typeof fileId === 'string' ? await getFile(env, fileId) : null;
  if (!file) {
    return new Response('User or file not found', { status: 400 });
  }
  if (file.owner !== session.user_id) {
    return new Response('file-access-not-allowed', { status: 403 });
  }
  const groupId = file.groupId;
  await env.DB.prepare('UPDATE files SET group_id = NULL WHERE id = ?')
    .bind(fileId)
    .run();
  if (groupId) {
    await resetGroup(env.DB, groupId);
    // The :email side channel belongs to the same file: wipe it together, or
    // bank-alert envelopes would survive the reset the user just asked for.
    await resetGroup(env.DB, emailGroupFor(groupId));
  }
  return ok({});
}

async function handleUserGetKey(req, env) {
  const { body, invalid, tooLarge } = await readJson(req);
  if (invalid || tooLarge) return err('invalid-payload');
  const { session, response } = await requireSession(req, env, body);
  if (!session) return response;
  const { fileId } = body;
  const file = typeof fileId === 'string' ? await getFile(env, fileId) : null;
  if (!file) return new Response('file-not-found', { status: 400 });
  const access = fileAccessError(file, session.user_id);
  if (access) return new Response(access, { status: 403 });
  return ok({
    id: file.encryptKeyId ?? null,
    salt: file.encryptSalt ?? null,
    test: file.encryptTest ?? null,
  });
}

async function handleUserCreateKey(req, env) {
  const { body, invalid, tooLarge } = await readJson(req);
  if (invalid || tooLarge) return err('invalid-payload');
  const { session, response } = await requireSession(req, env, body);
  if (!session) return response;
  const { fileId, keyId, keySalt, testContent } = body;
  const file = typeof fileId === 'string' ? await getFile(env, fileId) : null;
  if (!file) return new Response('file-not-found', { status: 400 });
  if (file.owner !== session.user_id) {
    return new Response('file-access-not-allowed', { status: 403 });
  }
  await env.DB.prepare(
    'UPDATE files SET encrypt_salt = ?, encrypt_key_id = ?, encrypt_test = ? WHERE id = ?',
  )
    .bind(keySalt ?? null, keyId ?? null, testContent ?? null, fileId)
    .run();
  return ok({});
}

// --- /email/* (Phase 1.5: alert-email bank sync, opt-in per file) ---

async function handleEmailStatus(req, env) {
  const { session, response } = await requireSession(req, env, null);
  if (!session) return response;
  const fileId = req.headers.get('x-actual-file-id');
  if (!fileId || !isValidFileId(fileId)) return err('invalid fileId', 400);
  const file = await getFile(env, fileId);
  if (!file) return err('file-not-found', 400);
  const access = fileAccessError(file, session.user_id);
  if (access) return new Response(access, { status: 403 });
  return ok(await getEmailStatus(env.DB, fileId));
}

async function handleEmailOptIn(req, env) {
  const { body, invalid, tooLarge } = await readJson(req);
  if (invalid || tooLarge) return err('invalid-payload');
  const { session, response } = await requireSession(req, env, body);
  if (!session) return response;
  const { fileId, enabled = true, gmailAddress = null } = body;
  if (typeof fileId !== 'string' || !isValidFileId(fileId)) {
    return err('invalid fileId', 400);
  }
  // Strict boolean: truthiness would treat `enabled: "false"` as opted in.
  if (typeof enabled !== 'boolean') return err('invalid-payload');
  // The per-file mailbox is mandatory when opting IN: without it the cron
  // cannot scope the Gmail fetch to this file's mailbox (see handleEmailCron).
  // Disabling needs no mailbox, so `{ fileId, enabled: false }` stays light.
  // The address is validated as a single mailbox so a crafted value cannot
  // alter the Gmail search query (see the tick fetch + To/Cc verification),
  // and the TRIMMED value is stored: a padded ' me@x.com' would otherwise
  // never match the cron's To/Cc check and the file would stage nothing.
  let mailbox = null;
  if (enabled) {
    // Single mailbox, RFC 5321 cap (254 chars): an unbounded value would be
    // stored and re-sent as the Gmail `to:` query on every cron tick.
    if (
      typeof gmailAddress !== 'string' ||
      gmailAddress.trim().length > 254 ||
      !/^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$/.test(
        gmailAddress.trim(),
      )
    ) {
      return err('invalid-payload');
    }
    mailbox = gmailAddress.trim();
  }
  const file = await getFile(env, fileId);
  // Unknown files are a client error (400), matching handleEmailStatus and
  // the key handlers -- not an access error.
  if (!file) return err('file-not-found', 400);
  const access = fileAccessError(file, session.user_id);
  if (access) return new Response(access, { status: 403 });
  // Bind null (not the unvalidated input) on the disable path so a disable
  // request can never overwrite the stored mailbox; COALESCE then keeps it.
  await env.DB.prepare(
    `INSERT INTO email_accounts (file_id, enabled, gmail_address)
     VALUES (?, ?, ?)
     ON CONFLICT (file_id) DO UPDATE SET enabled = excluded.enabled,
       gmail_address = COALESCE(excluded.gmail_address, email_accounts.gmail_address)`,
  )
    .bind(fileId, enabled ? 1 : 0, mailbox)
    .run();
  return ok(await getEmailStatus(env.DB, fileId));
}

// --- /v2/* (blind E2E sync + household-bound device enrollment, additive) ---
//
// The server is blind: envelopes are opaque (header JSON + nonce +
// ciphertext). Reads are open (the 64-hex household hash is the capability);
// writes require a device signature AND a household binding: enrollment
// records devices.household_hash (migration 0004) and PUT rejects a signed
// device whose binding != the :hash path param (403). DELETE is gone (410).
// Invites are
// single-use server codes minted by a bound device
// (POST /v2/sync/:hash/invites); the first device claims a household openly
// and later joins/switches consume an invite. Existing /sync/* + /account/*
// + /email/* routes are untouched for web-client compat.

// Declared-length pre-check for v2 write handlers: reject an oversized
// Content-Length with 413 BEFORE authenticateDevice reads the body. An
// unparseable header is ignored here -- the post-read byte check below
// measures the truth (a lying header must not slip a huge body through).
function e2eDeclaredTooLarge(req) {
  const declared = req.headers.get('content-length');
  if (declared == null) return false;
  const n = Number(declared);
  return Number.isFinite(n) && n > E2E_MAX_BODY_BYTES;
}

async function handleE2EGet(req, env, hash) {
  const url = new URL(req.url);
  const afterSeqRaw = url.searchParams.get('afterSeq');
  const limitRaw = url.searchParams.get('limit');
  let limit = 500;
  if (limitRaw !== null) {
    if (!/^[0-9]+$/.test(limitRaw)) return err('invalid-limit', 400);
    limit = Number(limitRaw);
    if (!Number.isSafeInteger(limit) || limit < 1) {
      return err('invalid-limit', 400);
    }
    if (limit > 1000) limit = 1000;
  }
  let rows;
  // Seq cursor requested (null when the legacy `since` path runs): echoed
  // back as lastSeq on an empty page so the client keeps its cursor instead
  // of rewinding to 0 and re-downloading the bucket.
  let afterSeq = null;
  if (afterSeqRaw !== null) {
    // Seq cursor path: paginate by SQLite rowid (no schema change). When
    // both are present afterSeq wins and `since` is ignored.
    if (!/^[0-9]+$/.test(afterSeqRaw)) return err('invalid-afterSeq', 400);
    afterSeq = Number(afterSeqRaw);
    if (!Number.isSafeInteger(afterSeq)) return err('invalid-afterSeq', 400);
    rows =
      (
        await env.DB.prepare(
          `SELECT rowid, header, nonce, ciphertext FROM e2e_envelopes
           WHERE household_hash = ? AND rowid > ? ORDER BY rowid ASC LIMIT ?`,
        )
          .bind(hash, afterSeq, limit)
          .all()
      ).results ?? [];
  } else {
    // Legacy cursor path: envelopes with updatedAt > since, ordered.
    const since = url.searchParams.get('since');
    if (since !== null && Number.isNaN(Date.parse(since))) {
      return err('invalid-since', 400);
    }
    rows =
      (
        await env.DB.prepare(
          since === null
            ? `SELECT rowid, header, nonce, ciphertext FROM e2e_envelopes
               WHERE household_hash = ? ORDER BY rowid ASC LIMIT ?`
            : `SELECT rowid, header, nonce, ciphertext FROM e2e_envelopes
               WHERE household_hash = ? AND updated_at > ?
               ORDER BY rowid ASC LIMIT ?`,
        )
          .bind(...(since === null ? [hash, limit] : [hash, since, limit]))
          .all()
      ).results ?? [];
  }
  // Blind read: the 64-hex household hash is the capability (no logging of
  // hashes, envelope bodies, or keys anywhere on this path). Rows arrive
  // ORDER BY rowid ASC, so the last row carries the max rowid.
  const envelopes = rows.map(r => ({
    ...JSON.parse(r.header),
    nonce: r.nonce,
    ciphertext: r.ciphertext,
  }));
  return ok({
    envelopes,
    lastSeq: rows.length > 0 ? Number(rows[rows.length - 1].rowid) : (afterSeq ?? 0),
    hasMore: rows.length === limit,
  });
}

async function handleE2EPut(req, env, hash) {
  if (e2eDeclaredTooLarge(req)) return err('batch-too-large', 413);
  const auth = await authenticateDevice(req, env);
  if (!auth) return err('unauthorized', 401);
  // Household binding: a device enrolled for household A can never write
  // household B, even when it learns B's hash (GET is capability-open, so
  // hash disclosure must not imply write access). Legacy devices enrolled
  // before the binding migration have no row and are rejected until they
  // re-enroll (same deviceId, no invite needed on an empty re-claim).
  if ((await getBinding(env.DB, auth.deviceId)) !== hash) {
    return err('household-mismatch', 403);
  }
  const buf = new Uint8Array(await req.arrayBuffer());
  if (buf.length > E2E_MAX_BODY_BYTES) return err('batch-too-large', 413);
  let raw;
  try {
    raw = JSON.parse(new TextDecoder().decode(buf) || '[]');
  } catch {
    return err('invalid-payload');
  }
  let batch;
  try {
    batch = validateE2EPushBatch(hash, raw);
  } catch (e) {
    return err(e.message || 'invalid-envelope', e.status || 400);
  }
  // Atomic LWW upsert: one statement per envelope -- the WHERE guard keeps a
  // strictly older write from clobbering a newer stored row even when two
  // PUTs interleave (no read-then-write race). Guard-blocked statements
  // report meta.changes === 0 and their ids are NOT stored (stale, lost).
  // The upsert also reassigns rowid to MAX(rowid)+1 on every effective
  // write: without this, an in-place update keeps its old rowid and stays
  // hidden past an `afterSeq` cursor that already paged past it, so a
  // device would keep the stale version forever. (A plain DELETE+INSERT
  // cannot guarantee this: SQLite reuses rowid 1 when the table is empty.)
  // Atomicity is per statement: a 500-envelope PUT commits as ≤5 separate
  // batch transactions, so a mid-request failure can leave partial `stored`
  // (truthfully reported per batch for client reconciliation). Concurrent
  // different-id PUTs can theoretically collide on the same MAX+1 rowid;
  // the loser 500s its batch and the client retries with a fresh ts.
  const stmts = batch.map(item => {
    const header = JSON.stringify({
      v: item.v,
      alg: item.alg,
      kid: item.kid,
      householdHash: item.householdHash,
      id: item.id,
      entity: item.entity,
      updatedAt: item.updatedAt,
      deviceId: item.deviceId,
      deleted: item.deleted,
    });
    return env.DB.prepare(
      `INSERT INTO e2e_envelopes
         (household_hash, id, updated_at, device_id, deleted, header, nonce, ciphertext)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?)
       ON CONFLICT (household_hash, id) DO UPDATE SET
         rowid = (SELECT COALESCE(MAX(rowid), 0) + 1 FROM e2e_envelopes),
         updated_at = excluded.updated_at, device_id = excluded.device_id,
         deleted = excluded.deleted, header = excluded.header,
         nonce = excluded.nonce, ciphertext = excluded.ciphertext
       WHERE excluded.updated_at >= e2e_envelopes.updated_at`,
    ).bind(
      hash,
      item.id,
      item.updatedAt,
      item.deviceId,
      item.deleted ? 1 : 0,
      header,
      item.nonce,
      item.ciphertext,
    );
  });
  const stored = [];
  for (let i = 0; i < stmts.length; i += E2E_UPSERT_CHUNK) {
    const results = await env.DB.batch(stmts.slice(i, i + E2E_UPSERT_CHUNK));
    results.forEach((r, j) => {
      if ((r.meta?.changes ?? 0) === 1) stored.push(batch[i + j].id);
    });
  }
  return ok({ stored });
}

async function handleE2EDelete() {
  // Removed: a one-call bucket wipe authenticated only as "any enrolled
  // device" let any enrolled device (enrollment is open) wipe any household
  // whose 64-hex hash it knew. Wipe via per-envelope tombstones instead:
  // PUT [{...deleted:true}] with a newer updatedAt, which the LWW guard
  // scopes per id and keeps auditable. Kept as an explicit 410 (not 404) so
  // old clients fail closed with a searchable reason instead of silently
  // assuming the bucket was wiped.
  return err('gone-tombstone-via-put', 410);
}

// --- health / metrics ---

async function handleHealth() {
  return ok({ version: VERSION, time: new Date().toISOString() });
}

async function handleMetrics() {
  return ok({
    version: VERSION,
    uptimeMs: Date.now() - metrics.startTime,
    syncRequests: metrics.syncRequests,
    syncMessagesIn: metrics.syncMessagesIn,
    syncMessagesOut: metrics.syncMessagesOut,
    syncErrors: metrics.syncErrors,
    authLogins: metrics.authLogins,
    emailRuns: metrics.emailRuns,
    emailStaged: metrics.emailStaged,
    emailInserted: metrics.emailInserted,
    emailLastRun: metrics.emailLastRun,
  });
}

// Single hourly cron (wrangler.toml [triggers]) fanning out over opted-in
// files. Network wait (Gmail) costs no CPU; each file is file_id-scoped.
export async function handleScheduled(env) {
  const result = await handleEmailCron(env);
  metrics.emailRuns += 1;
  metrics.emailStaged += result.staged;
  metrics.emailInserted += result.inserted;
  metrics.emailLastRun = new Date().toISOString();
  return result;
}

// --- router ---

// Auth rides on headers, never cookies, so a wildcard origin is safe and
// lets a browser-hosted unmodified web client call the worker cross-origin
// (same-origin Electron/desktop clients are unaffected).
const CORS_ALLOW_HEADERS = [
  'Content-Type',
  'X-ACTUAL-TOKEN',
  'X-ACTUAL-FILE-ID',
  'X-ACTUAL-NAME',
  'X-ACTUAL-GROUP-ID',
  'X-ACTUAL-ENCRYPT-META',
  'X-ACTUAL-FORMAT',
  'X-DEVICE-ID',
  'X-DEVICE-TS',
  'X-DEVICE-SIG',
].join(', ');

function withCors(res) {
  res.headers.set('Access-Control-Allow-Origin', '*');
  // The sync client reads this response header after POST /sync.
  res.headers.set('Access-Control-Expose-Headers', 'X-ACTUAL-SYNC-METHOD');
  return res;
}

function corsPreflight() {
  return new Response(null, {
    status: 204,
    headers: {
      'Access-Control-Allow-Origin': '*',
      'Access-Control-Allow-Methods': 'GET, POST, PUT, DELETE, OPTIONS',
      'Access-Control-Allow-Headers': CORS_ALLOW_HEADERS,
      'Access-Control-Max-Age': '86400',
    },
  });
}

export async function handleRequest(req, env) {
  const url = new URL(req.url);
  let path = url.pathname.replace(/\/+$/, '') || '/';
  // Custom-domain prefix: the worker is routed at dollarden.app/api/*, so
  // strip one leading /api segment before routing. Root-path behavior is
  // unchanged (tests, wrangler dev, localhost clients unaffected). Only an
  // exact /api segment matches -- /apixyz is left alone.
  if (path === '/api' || path.startsWith('/api/')) {
    path = path.slice(4) || '/';
  }
  const method = req.method.toUpperCase();

  if (method === 'OPTIONS') return corsPreflight();

  const routes = new Map([
    ['GET /account/needs-bootstrap', handleNeedsBootstrap],
    ['GET /account/login-methods', handleLoginMethods],
    ['POST /account/bootstrap', handleBootstrap],
    ['POST /account/login', handleLogin],
    ['POST /account/logout', handleLogout],
    ['POST /account/change-password', handleChangePassword],
    ['GET /account/validate', handleValidate],
    ['POST /account/server-prefs', handleServerPrefs],
    ['POST /sync/sync', handleSync],
    ['POST /sync/upload-user-file', handleUploadUserFile],
    ['GET /sync/download-user-file', handleDownloadUserFile],
    ['GET /sync/get-user-file-info', handleGetUserFileInfo],
    ['GET /sync/list-user-files', handleListUserFiles],
    ['POST /sync/update-user-filename', handleUpdateUserFilename],
    ['POST /sync/delete-user-file', handleDeleteUserFile],
    ['POST /sync/reset-user-file', handleResetUserFile],
    ['POST /sync/user-get-key', handleUserGetKey],
    ['POST /sync/user-create-key', handleUserCreateKey],
    ['GET /email/status', handleEmailStatus],
    ['POST /email/opt-in', handleEmailOptIn],
    ['GET /health', handleHealth],
    ['GET /metrics', handleMetrics],
  ]);

  const handler = routes.get(`${method} ${path}`);
  if (!handler) {
    // Additive v2 routes (blind E2E sync + device enrollment). Param
    // segments need prefix matching the exact Map above cannot express.
    if (method === 'POST' && path === '/v2/devices') {
      try {
        return withCors(await enrollDevice(req, env));
      } catch (e) {
        console.log('Unhandled worker error', e);
        return withCors(json({ status: 'error', reason: 'internal-error' }, 500));
      }
    }
    const revokeMatch = /^\/v2\/devices\/([^/]+)\/revoke$/.exec(path);
    if (revokeMatch) {
      if (method !== 'POST') {
        return withCors(err('method-not-allowed', 405));
      }
      try {
        return withCors(await revokeDevice(req, env, revokeMatch[1]));
      } catch (e) {
        console.log('Unhandled worker error', e);
        return withCors(json({ status: 'error', reason: 'internal-error' }, 500));
      }
    }
    const syncMatch = /^\/v2\/sync\/([^/]+)$/.exec(path);
    const inviteMatch = /^\/v2\/sync\/([^/]+)\/invites$/.exec(path);
    if (inviteMatch) {
      // Invite minting is a sub-route of the sync bucket: validate the hash
      // shape before auth (same order as the bucket routes below). Errors
      // are CORS-wrapped like successes so browser-hosted clients read the
      // JSON reason instead of an opaque CORS failure.
      if (method !== 'POST') {
        return withCors(err('method-not-allowed', 405));
      }
      if (!E2E_HASH_RE.test(inviteMatch[1])) {
        return withCors(err('invalid-household-hash', 400));
      }
      try {
        return withCors(await createInvite(req, env, inviteMatch[1]));
      } catch (e) {
        console.log('Unhandled worker error', e);
        return withCors(json({ status: 'error', reason: 'internal-error' }, 500));
      }
    }
    if (syncMatch) {
      const hash = syncMatch[1];
      const allowed =
        (method === 'GET' || method === 'PUT' || method === 'DELETE');
      if (!allowed) {
        return withCors(err('method-not-allowed', 405));
      }
      if (!E2E_HASH_RE.test(hash)) {
        return withCors(err('invalid-household-hash', 400));
      }
      try {
        if (method === 'GET') return withCors(await handleE2EGet(req, env, hash));
        if (method === 'PUT') return withCors(await handleE2EPut(req, env, hash));
        return withCors(await handleE2EDelete());
      } catch (e) {
        console.log('Unhandled worker error', e);
        return withCors(json({ status: 'error', reason: 'internal-error' }, 500));
      }
    }
    const pathExists = [...routes.keys()].some(k => k.split(' ')[1] === path);
    return withCors(
      err(
        pathExists ? 'method-not-allowed' : 'not-found',
        pathExists ? 405 : 404,
      ),
    );
  }
  try {
    return withCors(await handler(req, env));
  } catch (e) {
    console.log('Unhandled worker error', e);
    return withCors(json({ status: 'error', reason: 'internal-error' }, 500));
  }
}

export default {
  async fetch(req, env) {
    return handleRequest(req, env);
  },
  async scheduled(event, env, ctx) {
    void event;
    const work = handleScheduled(env);
    if (ctx?.waitUntil) ctx.waitUntil(work);
    else await work;
  },
};
