// Auth flow tests: bootstrap -> needs-bootstrap -> login -> validate ->
// change-password -> logout. Covers the /account/* contract the unmodified
// web client depends on (auth/app.ts).

import assert from 'node:assert/strict';
import { describe, it } from 'node:test';

import { consumeRateLimit, resetRateLimits } from '../src/auth.js';
import { handleRequest } from '../src/worker.js';

import { getJson, makeEnv, postJson, url } from './helpers.js';

async function bootstrapAndLogin(password = 'correct-horse') {
  const env = makeEnv();
  resetRateLimits();
  const boot = await postJson('/account/bootstrap', env, { password });
  assert.equal(boot.status, 200);
  const { token } = (await boot.json()).data;
  assert.ok(typeof token === 'string' && token.split('.').length === 3);
  return { env, token };
}

describe('account auth', () => {
  it('needs-bootstrap is false before and true after bootstrap', async () => {
    const env = makeEnv();
    resetRateLimits();
    let res = await getJson('/account/needs-bootstrap', env);
    assert.equal(res.status, 200);
    assert.equal((await res.json()).data.bootstrapped, false);

    await postJson('/account/bootstrap', env, { password: 'pw' });
    res = await getJson('/account/needs-bootstrap', env);
    assert.equal((await res.json()).data.bootstrapped, true);
  });

  it('bootstrap twice is rejected; empty password is rejected', async () => {
    const env = makeEnv();
    resetRateLimits();
    assert.equal(
      (await postJson('/account/bootstrap', env, { password: '' })).status,
      400,
    );
    assert.equal(
      (await postJson('/account/bootstrap', env, { password: 'pw' })).status,
      200,
    );
    const again = await postJson('/account/bootstrap', env, {
      password: 'pw2',
    });
    assert.equal(again.status, 400);
    assert.equal((await again.json()).reason, 'already-bootstrapped');
  });

  it('login -> validate -> logout lifecycle', async () => {
    const { env, token } = await bootstrapAndLogin();
    resetRateLimits();

    const bad = await postJson('/account/login', env, { password: 'wrong' });
    assert.equal(bad.status, 400);

    const login = await postJson('/account/login', env, {
      password: 'correct-horse',
    });
    assert.equal(login.status, 200);
    const loginToken = (await login.json()).data.token;

    let res = await getJson('/account/validate', env, {
      'X-ACTUAL-TOKEN': loginToken,
    });
    assert.equal(res.status, 200);
    const data = (await res.json()).data;
    assert.equal(data.validated, true);
    assert.equal(data.loginMethod, 'password');
    assert.equal(data.permission, 'ADMIN');

    res = await getJson('/account/validate', env, {
      'X-ACTUAL-TOKEN': 'bogus.token.here',
    });
    assert.equal(res.status, 401);

    res = await postJson('/account/logout', env, { token: loginToken });
    assert.equal(res.status, 200);
    res = await getJson('/account/validate', env, {
      'X-ACTUAL-TOKEN': loginToken,
    });
    assert.equal(res.status, 401);
    // The bootstrap session is untouched: logout revokes the session it is
    // given, not an arbitrary other one.
    res = await getJson('/account/validate', env, { 'X-ACTUAL-TOKEN': token });
    assert.equal(res.status, 200);
  });

  it('change-password rotates the hash and revokes sessions', async () => {
    const { env, token } = await bootstrapAndLogin();
    resetRateLimits();

    let res = await postJson('/account/change-password', env, {
      token,
      password: 'new-pass',
      currentPassword: 'nope',
    });
    assert.equal(res.status, 400);

    res = await postJson('/account/change-password', env, {
      token,
      password: 'new-pass',
      currentPassword: 'correct-horse',
    });
    assert.equal(res.status, 200);

    // Old session revoked.
    res = await getJson('/account/validate', env, { 'X-ACTUAL-TOKEN': token });
    assert.equal(res.status, 401);

    // Old password fails, new password works.
    resetRateLimits();
    assert.equal(
      (await postJson('/account/login', env, { password: 'correct-horse' }))
        .status,
      400,
    );
    const login = await postJson('/account/login', env, {
      password: 'new-pass',
    });
    assert.equal(login.status, 200);
  });

  it('login is rate-limited after 5 failures', async () => {
    const { env } = await bootstrapAndLogin();
    resetRateLimits();
    for (let i = 0; i < 5; i++) {
      assert.equal(
        (await postJson('/account/login', env, { password: 'bad' })).status,
        400,
      );
    }
    const limited = await postJson('/account/login', env, { password: 'bad' });
    assert.equal(limited.status, 429);
    assert.equal((await limited.json()).reason, 'too-many-requests');
  });

  it('tampered JWT is rejected', async () => {
    const { env, token } = await bootstrapAndLogin();
    const [h, p] = token.split('.');
    const forged = `${h}.${p}.AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA`;
    const res = await getJson('/account/validate', env, {
      'X-ACTUAL-TOKEN': forged,
    });
    assert.equal(res.status, 401);
  });

  it('null-payload JWT is rejected as unauthorized, not a 500', async () => {
    // JSON.parse accepts "null": the payload segment below decodes to null,
    // which must fail closed with 401 instead of crashing on payload.exp.
    const { env } = await bootstrapAndLogin();
    const nil = Buffer.from('null').toString('base64url');
    const res = await getJson('/account/validate', env, {
      'X-ACTUAL-TOKEN': `eyJhbGciOiJIUzI1NiJ9.${nil}.AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA`,
    });
    assert.equal(res.status, 401);
  });

  it('null JSON bodies are rejected as 400s, not 500s', async () => {
    const env = makeEnv();
    resetRateLimits();
    for (const path of ['/account/bootstrap', '/account/login']) {
      const res = await handleRequest(
        new Request(url(path), {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: 'null',
        }),
        env,
      );
      assert.equal(res.status, 400);
    }
  });

  it('change-password is throttled after 5 failures', async () => {
    const { env, token } = await bootstrapAndLogin();
    resetRateLimits();
    for (let i = 0; i < 5; i++) {
      const res = await postJson('/account/change-password', env, {
        token,
        password: 'new-pass',
        currentPassword: 'nope',
      });
      assert.equal(res.status, 400);
    }
    const limited = await postJson('/account/change-password', env, {
      token,
      password: 'new-pass',
      currentPassword: 'nope',
    });
    assert.equal(limited.status, 429);
    assert.equal((await limited.json()).reason, 'too-many-requests');
    // And the session still works after the window-unrelated success path.
    resetRateLimits();
    const ok = await postJson('/account/change-password', env, {
      token,
      password: 'new-pass',
      currentPassword: 'correct-horse',
    });
    assert.equal(ok.status, 200);
  });

  it('concurrent logins cannot slip past the rate limit', async () => {
    const { env } = await bootstrapAndLogin();
    resetRateLimits();
    // Seven simultaneous bad logins: five consume the budget with 400s, the
    // rest must see 429. With the old check-then-increment (an await between
    // the check and the counter bump), all seven passed the check.
    const results = await Promise.all(
      Array.from({ length: 7 }, () =>
        postJson('/account/login', env, { password: 'bad' }),
      ),
    );
    const statuses = results.map(r => r.status).sort();
    assert.deepEqual(statuses, [400, 400, 400, 400, 400, 429, 429]);
  });

  it('rate-limit map is bounded: oldest keys are evicted', () => {
    resetRateLimits();
    for (let i = 0; i < 5; i++) consumeRateLimit('evict-probe');
    assert.equal(consumeRateLimit('evict-probe'), false);
    // Fill past the cap with distinct keys; the probe entry must be swept,
    // so the next attempt gets a fresh slot instead of staying blocked.
    for (let i = 0; i < 2500; i++) consumeRateLimit(`fill-${i}`);
    assert.equal(consumeRateLimit('evict-probe'), true);
  });

  it('server-prefs round-trip and surface in validate', async () => {
    const { env, token } = await bootstrapAndLogin();
    const res = await postJson('/account/server-prefs', env, {
      token,
      prefs: { theme: 'dark' },
    });
    assert.equal(res.status, 200);
    const v = await getJson('/account/validate', env, {
      'X-ACTUAL-TOKEN': token,
    });
    assert.equal((await v.json()).data.prefs.theme, 'dark');
  });
});
