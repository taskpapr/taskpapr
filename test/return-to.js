#!/usr/bin/env node
// Tests return-to across sign-in (lib/returnTo.js): a logged-out visitor who
// opens a page, for example something shared into taskpapr
// (/?share_text=…), lands back on it after signing in, and the mechanism
// can't be used as an open redirect.
//
//   node test/return-to.js
//
// Unit checks for the helpers, then a throwaway server (temp DB) in
// sign-in-required mode for the logged-out redirect. The OAuth callback itself
// can't run without a real provider, so its half (takeReturnTo) is exercised
// directly with the cookie the server actually set. Node built-ins only.
// Exit 0 = pass, 1 = fail.

'use strict';

const assert = require('assert/strict');
const { spawn } = require('child_process');
const fs = require('fs');
const http = require('http');
const os = require('os');
const path = require('path');
const { isSafePath, fitPath, takeReturnTo, COOKIE, MAX_PATH_LEN } = require('../lib/returnTo');

let passed = 0;
console.log('return-to');
function check(name, fn) { fn(); passed++; console.log(`  ✓  ${name}`); }

// A minimal stand-in for Express's res, recording cleared cookies.
function fakeRes() {
  return { cleared: [], clearCookie(name) { this.cleared.push(name); } };
}
function reqWithCookie(value) {
  return { headers: { cookie: value === null ? 'other=1' : `other=1; ${COOKIE}=${value}` } };
}
const enc = p => Buffer.from(p, 'utf8').toString('base64url');

// ── Helpers ───────────────────────────────────────────────────
check('same-origin paths are safe', () => {
  for (const p of ['/?share_text=hi', '/settings', '/?capture=1', '/goals?x=%2F%2Fevil.com']) {
    assert.equal(isSafePath(p), true, p);
  }
});

check('other hosts, odd schemes and the auth flow are not', () => {
  for (const p of ['//evil.com', '//evil.com/x', '/\\evil.com', 'https://evil.com', 'evil.com',
                   'javascript:alert(1)', '/x\r\nSet-Cookie: a=b', '/login', '/login?x=1',
                   '/auth/github', '/api/tasks', '', null, undefined, 42]) {
    assert.equal(isSafePath(p), false, String(p));
  }
});

check('short paths are kept as they are', () => {
  assert.equal(fitPath('/?share_text=buy%20milk'), '/?share_text=buy%20milk');
});

check('the longest field is trimmed first, so a long title does not cost the link', () => {
  const p = '/?share_title=' + encodeURIComponent('T'.repeat(3000)) + '&share_text=' + encodeURIComponent('Read https://ex.com/a');
  const q = new URL(fitPath(p), 'http://x').searchParams;
  assert.equal(q.get('share_text'), 'Read https://ex.com/a');
  assert.equal(q.get('share_cut'), '1');
  assert.ok(q.get('share_title').length > 100 && /^T+$/.test(q.get('share_title')));
});

check('a very long share is shortened to fit a cookie, and flagged', () => {
  const long = '/?share_title=T&share_text=' + encodeURIComponent('é'.repeat(3000)) + '&share_url=' + encodeURIComponent('https://example.com/a');
  const fitted = fitPath(long);
  assert.ok(fitted.length <= MAX_PATH_LEN, `fitted length ${fitted.length}`);
  const q = new URL(fitted, 'http://x').searchParams;
  assert.equal(q.get('share_cut'), '1');
  assert.equal(q.get('share_title'), 'T');
  assert.equal(q.get('share_url'), 'https://example.com/a');
  assert.ok(q.get('share_text').length > 100 && /^é+$/.test(q.get('share_text')));
});

check('takeReturnTo: no cookie → /, nothing cleared', () => {
  const res = fakeRes();
  assert.equal(takeReturnTo(reqWithCookie(null), res), '/');
  assert.deepEqual(res.cleared, []);
});

check('takeReturnTo: a remembered path comes back once and the cookie is cleared', () => {
  const res = fakeRes();
  assert.equal(takeReturnTo(reqWithCookie(enc('/?share_text=hello')), res), '/?share_text=hello');
  assert.deepEqual(res.cleared, [COOKIE]);
});

check('takeReturnTo: a tampered cookie pointing elsewhere falls back to /', () => {
  for (const bad of [enc('//evil.com'), enc('https://evil.com'), enc('/login'), 'not base64 at all!!']) {
    const res = fakeRes();
    assert.equal(takeReturnTo(reqWithCookie(bad), res), '/', bad);
    assert.deepEqual(res.cleared, [COOKIE]);
  }
});

// ── Server: the logged-out redirect sets the cookie ──────────────
async function withServer(fn) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'taskpapr-returnto-'));
  const port = 20000 + Math.floor(Math.random() * 20000);
  const child = spawn(process.execPath, ['server.js'], {
    cwd: path.join(__dirname, '..'),
    env: {
      ...process.env,
      SINGLE_USER_MODE: 'false', SESSION_SECRET: 'test', GITHUB_CLIENT_ID: 'x', GITHUB_CLIENT_SECRET: 'x',
      PORT: String(port), DB_PATH: path.join(dir, 'test.db'),
    },
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  let log = '';
  child.stdout.on('data', d => { log += d; });
  child.stderr.on('data', d => { log += d; });
  const base = `http://localhost:${port}`;
  try {
    for (let i = 0; ; i++) {
      try { if ((await fetch(`${base}/health`)).ok) break; } catch { /* not up yet */ }
      if (i > 60) throw new Error(`server did not start:\n${log}`);
      await new Promise(r => setTimeout(r, 250));
    }
    await fn(base);
  } finally {
    child.kill('SIGKILL');
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

// node:http rather than fetch: fetch (undici) sets its own Sec-Fetch-Mode,
// and these checks need to send what a browser would. Resolves to
// { status, location, setCookies }.
function get(url, { method = 'GET', headers = {} } = {}) {
  return new Promise((resolve, reject) => {
    const req = http.request(url, { method, headers }, res => {
      res.resume();
      res.on('end', () => resolve({ status: res.statusCode, location: res.headers.location || '',
                                    setCookies: res.headers['set-cookie'] || [] }));
    });
    req.on('error', reject);
    req.end();
  });
}

function returnCookie(res) {
  const all = res.setCookies;
  const c = all.find(s => s.startsWith(`${COOKIE}=`));
  if (!c) return null;
  return { value: c.slice(COOKIE.length + 1).split(';')[0], attrs: c };
}

(async () => {
  await withServer(async (base) => {
    const shared = '/?share_title=Example&share_text=' + encodeURIComponent('Look at this') +
                   '&share_url=' + encodeURIComponent('https://example.com/a?b=1&c=2');
    // What a browser sends when the user opens a page (fetch metadata).
    const page = { 'Sec-Fetch-Mode': 'navigate', 'Sec-Fetch-Dest': 'document', Accept: 'text/html' };
    const res = await get(base + shared, { headers: page });
    const cookie = returnCookie(res);
    check('logged-out share: redirected to /login with the return-to cookie set', () => {
      assert.equal(res.status, 302);
      assert.match(res.location, /\/login$/);
      assert.ok(cookie, 'no return-to cookie');
      assert.match(cookie.attrs, /HttpOnly/i);
      assert.match(cookie.attrs, /SameSite=Lax/i);
      assert.match(cookie.attrs, /Max-Age=\d+/i);
    });
    check('after sign-in, the callback would land back on the exact shared URL', () => {
      const back = takeReturnTo(reqWithCookie(cookie.value), fakeRes());
      assert.equal(back, shared);
      const q = new URL(back, 'http://x').searchParams;
      assert.equal(q.get('share_url'), 'https://example.com/a?b=1&c=2');
      assert.equal(q.get('share_text'), 'Look at this');
    });

    const long = '/?share_text=' + encodeURIComponent('x'.repeat(6000));
    const longRes = await get(base + long, { headers: page });
    const longCookie = returnCookie(longRes);
    check('logged-out share too big for a cookie: shortened and flagged, not dropped', () => {
      assert.ok(longCookie, 'no return-to cookie');
      assert.ok(longCookie.value.length < 4000, `cookie value ${longCookie.value.length} chars`);
      const back = takeReturnTo(reqWithCookie(longCookie.value), fakeRes());
      const q = new URL(back, 'http://x').searchParams;
      assert.equal(q.get('share_cut'), '1');
      assert.ok(q.get('share_text').length > 1000);
    });

    const asset = await get(`${base}/app.js`,
      { headers: { 'Sec-Fetch-Mode': 'no-cors', 'Sec-Fetch-Dest': 'script', Accept: '*/*' } });
    check('logged-out script/style requests (e.g. the service worker refreshing) are not remembered', () => {
      assert.equal(asset.status, 302);
      assert.equal(returnCookie(asset), null);
    });

    const oldBrowser = await get(`${base}/?share_text=x`, { headers: { Accept: 'text/html,*/*' } });
    check('browsers without fetch metadata: an HTML page request is still remembered', () => {
      assert.ok(returnCookie(oldBrowser), 'no return-to cookie');
    });

    const plain = await get(`${base}/`, { headers: page });
    check('plain / sets no cookie (nothing to come back to)', () => {
      assert.equal(plain.status, 302);
      assert.equal(returnCookie(plain), null);
    });

    const api = await get(`${base}/api/tasks`);
    check('API requests get 401 and no cookie', () => {
      assert.equal(api.status, 401);
      assert.equal(returnCookie(api), null);
    });

    const post = await get(`${base}/?share_text=x`, { method: 'POST', headers: page });
    check('non-GET requests are not remembered', () => assert.equal(returnCookie(post), null));
  });

  console.log(`\nreturn-to: all ${passed} checks passed`);
})().catch(err => {
  console.error(`\n  ✗  ${err.message}`);
  process.exit(1);
});
