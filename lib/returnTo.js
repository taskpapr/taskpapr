// Return-to across sign-in: when a logged-out visitor opens a page (for
// example something shared into taskpapr: /?share_text=…), requireAuth sends
// them to /login. Without this, every OAuth callback lands on '/' and the
// shared content is gone (DESIGN.md tenet 15).
//
// Why a cookie and not the session: passport 0.7's authenticate() regenerates
// the session on login, which drops anything stored in it beforehand. A short
// lived, httpOnly, SameSite=Lax cookie survives the round trip (the OAuth
// callback is a top-level GET navigation, so Lax cookies are sent).
//
// Safety (tenet 16): only same-origin paths are ever stored or followed, so
// this can't become an open redirect. Anything else falls back to '/'.

'use strict';

const COOKIE      = 'taskpapr.next';
const MAX_AGE_MS  = 15 * 60 * 1000;   // long enough to finish an OAuth round trip
// Browsers cap a cookie at about 4 KB. Base64url adds a third, so keep the
// stored path well under 3 KB.
const MAX_PATH_LEN = 2800;
const SHARE_PARAMS = ['share_text', 'share_title', 'share_url'];

// A same-origin path we're willing to redirect to after sign-in.
function isSafePath(p) {
  if (typeof p !== 'string' || !p.startsWith('/')) return false;
  if (p.startsWith('//') || p.startsWith('/\\')) return false;   // protocol-relative: another host
  if (/[\u0000-\u001f\u007f\\]/.test(p)) return false;           // control chars, CR/LF, backslashes
  if (/^\/(login|auth\/|api\/)/.test(p)) return false;            // never back into the auth flow or the API
  try {
    // Resolve against a dummy origin: a safe path must stay on it.
    return new URL(p, 'http://taskpapr.invalid').origin === 'http://taskpapr.invalid';
  } catch (_) {
    return false;
  }
}

// Shortens shared text until the path fits in a cookie, and flags it
// (share_cut=1) so the capture sheet can say the text was shortened.
// Returns null when it can't be made to fit.
function fitPath(p) {
  if (p.length <= MAX_PATH_LEN) return p;
  const url = new URL(p, 'http://taskpapr.invalid');
  for (const key of SHARE_PARAMS) {
    const value = url.searchParams.get(key);
    if (!value) continue;
    let chars = Array.from(value);
    while (chars.length) {
      chars = chars.slice(0, Math.floor(chars.length * 0.8));
      url.searchParams.set(key, chars.join(''));
      url.searchParams.set('share_cut', '1');
      const candidate = url.pathname + url.search;
      if (candidate.length <= MAX_PATH_LEN) return candidate;
    }
    url.searchParams.delete(key);
  }
  const candidate = url.pathname + url.search;
  return candidate.length <= MAX_PATH_LEN ? candidate : null;
}

function cookieOptions() {
  return {
    httpOnly: true,
    sameSite: 'lax',
    secure:   process.env.NODE_ENV === 'production',   // same as the session cookie
    path:     '/',
  };
}

// Called by requireAuth before redirecting a page request to /login.
function rememberReturnTo(req, res) {
  if (req.method !== 'GET') return;
  const p = req.originalUrl;
  if (!isSafePath(p) || p === '/') return;
  const fitted = fitPath(p);
  if (!fitted) return;
  res.cookie(COOKIE, Buffer.from(fitted, 'utf8').toString('base64url'),
    { ...cookieOptions(), maxAge: MAX_AGE_MS });
}

function readCookie(req, name) {
  const header = req.headers.cookie || '';
  for (const part of header.split(';')) {
    const i = part.indexOf('=');
    if (i > 0 && part.slice(0, i).trim() === name) return part.slice(i + 1).trim();
  }
  return null;
}

// Called by the OAuth callbacks after a successful sign-in: where to send the
// user, '/' when nothing (valid) was remembered. Always clears the cookie.
function takeReturnTo(req, res) {
  const raw = readCookie(req, COOKIE);
  if (raw === null) return '/';
  res.clearCookie(COOKIE, cookieOptions());
  let p;
  try { p = Buffer.from(raw, 'base64url').toString('utf8'); } catch (_) { return '/'; }
  return isSafePath(p) ? p : '/';
}

module.exports = { rememberReturnTo, takeReturnTo, isSafePath, fitPath, COOKIE, MAX_PATH_LEN };
