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
// The web share target's parameters (public/manifest.webmanifest; the client
// side reads the same names in public/app.js, SHARE_PARAMS).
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

// Shortens shared content until the path fits in a cookie, and flags it
// (share_cut=1) so the capture sheet can say the text was shortened. Always
// trims whichever shared field is longest, so a long title doesn't cost the
// link in the text. Returns null when it can't be made to fit.
function fitPath(p) {
  if (p.length <= MAX_PATH_LEN) return p;
  const url = new URL(p, 'http://taskpapr.invalid');
  const fields = SHARE_PARAMS.filter(k => url.searchParams.get(k));
  const pathOf = () => url.pathname + url.search;
  while (pathOf().length > MAX_PATH_LEN && fields.length) {
    // the field taking up the most room once encoded
    const key = fields.reduce((a, b) =>
      encodeURIComponent(url.searchParams.get(a)).length >= encodeURIComponent(url.searchParams.get(b)).length ? a : b);
    const chars = Array.from(url.searchParams.get(key));   // never split an emoji
    const kept = chars.slice(0, Math.floor(chars.length * 0.8));
    if (kept.length) url.searchParams.set(key, kept.join(''));
    else { url.searchParams.delete(key); fields.splice(fields.indexOf(key), 1); }
    url.searchParams.set('share_cut', '1');
  }
  return pathOf().length <= MAX_PATH_LEN ? pathOf() : null;
}

// Only a page the user opened is worth coming back to. requireAuth also sees
// the logged-out requests for scripts, styles and icons (static files are
// served behind it), e.g. the service worker refreshing its cache on /login,
// and those must not replace the remembered page.
function isPageNavigation(req) {
  const mode = req.get('Sec-Fetch-Mode');
  if (mode) return mode === 'navigate' && (req.get('Sec-Fetch-Dest') || 'document') === 'document';
  return /text\/html/.test(req.get('Accept') || '');   // older browsers: no fetch metadata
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
  if (req.method !== 'GET' || !isPageNavigation(req)) return;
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
