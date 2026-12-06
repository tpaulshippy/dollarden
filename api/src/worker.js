// Nickel Note Phase 1 Worker -- thin Cloudflare shim replacing actual-server.
// Route map mirrors upstream mounts (sync-server/src/app.ts):
//   /sync/*   <- app-sync.ts   (protobuf sync, file blobs)
//   /account/*<- app-account.js (password auth, sessions, prefs)
// plus GET /health and GET /metrics (plan §10.5).
// Bank-provider routes (/simplefin, /gocardless, ...), /api-keys, /secret,
// /admin, /openid and /cors-proxy are intentionally absent (Phase 1.5+).
//
// Protocol compat: unmodified upstream web client syncs against this worker.
// The expensive protocol pieces (CRDT merge, rules engine, E2E crypto, bank
// normalization) stay in the client; per request the worker only verifies a
// JWT, runs indexed D1 SELECT-since + batched INSERTs, and touches R2.

import {
  checkRateLimit,
  getRequestToken,
  getSession,
  hashPassword,
  isValidPassword,
  recordAuthFailure,
  recordAuthSuccess,
  signToken,
  TOKEN_TTL_SECONDS_DEFAULT,
  tooManyRequests,
  verifyPassword,
} from './auth.js';
import { decodeSyncRequest, encodeSyncResponse } from './proto.js';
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

const metrics = {
  startTime: Date.now(),
  syncRequests: 0,
  syncMessagesIn: 0,
  syncMessagesOut: 0,
  syncErrors: 0,
  authLogins: 0,
};

export function resetMetrics() {
  metrics.startTime = Date.now();
  metrics.syncRequests = 0;
  metrics.syncMessagesIn = 0;
  metrics.syncMessagesOut = 0;
  metrics.syncErrors = 0;
  metrics.authLogins = 0;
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
    return { body: JSON.parse(text) };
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
  if (!checkRateLimit(`bootstrap:${ip}`)) return tooManyRequests();
  const { body, invalid, tooLarge } = await readJson(req);
  if (invalid || tooLarge) {
    recordAuthFailure(`bootstrap:${ip}`);
    return err('invalid-login-settings');
  }
  if (await isBootstrapped(env.DB)) {
    recordAuthFailure(`bootstrap:${ip}`);
    return err('already-bootstrapped');
  }
  if (!isValidPassword(body.password)) {
    recordAuthFailure(`bootstrap:${ip}`);
    return err('invalid-password');
  }
  const userId = crypto.randomUUID();
  const passwordHash = await hashPassword(body.password);
  await env.DB.batch([
    env.DB.prepare(
      `INSERT INTO users (id, user_name, display_name, password_hash, role, enabled, owner)
       VALUES (?, '', '', ?, 'ADMIN', 1, 1)`,
    ).bind(userId, passwordHash),
  ]);
  const token = await issueSession(env, userId);
  recordAuthSuccess(`bootstrap:${ip}`);
  metrics.authLogins += 1;
  return ok({ token });
}

async function handleLogin(req, env) {
  if (!getJwtSecret(env)) return err('server-misconfigured', 500);
  const ip = clientIp(req);
  if (!checkRateLimit(`login:${ip}`)) return tooManyRequests();
  const { body, invalid, tooLarge } = await readJson(req);
  if (invalid || tooLarge) {
    recordAuthFailure(`login:${ip}`);
    return err('invalid-password');
  }
  const fail = () => {
    recordAuthFailure(`login:${ip}`);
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
  const { body, invalid } = await readJson(req);
  if (invalid) return err('invalid-token');
  const token = extractToken(req, body);
  if (typeof token !== 'string' || !token) return err('invalid-token');
  await env.DB.prepare('DELETE FROM sessions WHERE token = ?')
    .bind(token)
    .run();
  return ok({});
}

async function handleChangePassword(req, env) {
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
  const { body, invalid } = await readJson(req);
  if (invalid) return err('invalid-prefs');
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

async function getFile(env, fileId) {
  const row = await env.DB.prepare('SELECT * FROM files WHERE id = ?')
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

  let currentFile = await getFile(env, fileId);
  if (currentFile) {
    const access = fileAccessError(currentFile, session.user_id);
    if (access) return new Response(access, { status: 403 });
  }

  const validationError = validateUploadedFile(groupId, keyId, currentFile);
  if (validationError) {
    return new Response(validationError, { status: 400 });
  }

  try {
    await env.BUDGET_BLOBS.put(r2Key(fileId), bytes);
  } catch (e) {
    console.log('Error writing file', e);
    return json({ status: 'error' }, 500);
  }

  if (!currentFile) {
    const newGroupId = crypto.randomUUID();
    groupId = newGroupId;
    await env.DB.prepare(
      `INSERT INTO files (id, group_id, sync_version, name, encrypt_meta, owner)
       VALUES (?, ?, ?, ?, ?, ?)`,
    )
      .bind(
        fileId,
        newGroupId,
        syncFormatVersion != null ? Number(syncFormatVersion) : null,
        name,
        encryptMeta,
        session.user_id,
      )
      .run();
    return ok({ groupId });
  }

  if (!groupId) {
    groupId = crypto.randomUUID();
    await env.DB.prepare('UPDATE files SET group_id = ? WHERE id = ?')
      .bind(groupId, fileId)
      .run();
  }
  await env.DB.prepare(
    'UPDATE files SET sync_version = ?, encrypt_meta = ?, name = ? WHERE id = ?',
  )
    .bind(
      syncFormatVersion != null ? Number(syncFormatVersion) : null,
      encryptMeta,
      name,
      fileId,
    )
    .run();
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
  const rows =
    (
      await env.DB.prepare('SELECT * FROM files WHERE owner = ?')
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
  const { body, invalid } = await readJson(req);
  if (invalid) return err('invalid-payload');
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
  const { body, invalid } = await readJson(req);
  if (invalid)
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
  const file = await getFile(env, fileId);
  if (!file) return new Response('file-not-found', { status: 400 });
  if (file.owner !== session.user_id) {
    return new Response('file-access-not-allowed', { status: 403 });
  }
  await env.DB.batch([
    env.DB.prepare('UPDATE files SET deleted = 1 WHERE id = ?').bind(fileId),
  ]);
  return ok({});
}

async function handleResetUserFile(req, env) {
  const { body, invalid } = await readJson(req);
  if (invalid) return err('invalid-payload');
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
  }
  return ok({});
}

async function handleUserGetKey(req, env) {
  const { body, invalid } = await readJson(req);
  if (invalid) return err('invalid-payload');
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
  const { body, invalid } = await readJson(req);
  if (invalid) return err('invalid-payload');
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
  });
}

// --- router ---

export async function handleRequest(req, env) {
  const url = new URL(req.url);
  const path = url.pathname.replace(/\/+$/, '') || '/';
  const method = req.method.toUpperCase();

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
    ['GET /health', handleHealth],
    ['GET /metrics', handleMetrics],
  ]);

  const handler = routes.get(`${method} ${path}`);
  if (!handler) {
    const pathExists = [...routes.keys()].some(k => k.split(' ')[1] === path);
    return err(
      pathExists ? 'method-not-allowed' : 'not-found',
      pathExists ? 405 : 404,
    );
  }
  try {
    return await handler(req, env);
  } catch (e) {
    console.log('Unhandled worker error', e);
    return json({ status: 'error', reason: 'internal-error' }, 500);
  }
}

export default {
  async fetch(req, env) {
    return handleRequest(req, env);
  },
};
