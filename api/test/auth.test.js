// Auth flow tests: bootstrap -> needs-bootstrap -> login -> validate ->
// change-password -> logout. Covers the /account/* contract the unmodified
// web client depends on (auth/app.ts).

import assert from 'node:assert/strict';
import { describe, it } from 'node:test';

import { resetRateLimits } from '../src/auth.js';

import { getJson, makeEnv, postJson } from './helpers.js';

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

    res = await postJson('/account/logout', env, { token });
    assert.equal(res.status, 200);
    res = await getJson('/account/validate', env, { 'X-ACTUAL-TOKEN': token });
    assert.equal(res.status, 401);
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
