'use strict';
// In-process SSE connections for real-time change notifications.
// Keyed by user ID (string or number).
//
// When any write commits, `await emitUserChange(userId)`. It is the single
// choke point for "this user's data changed": it advances the user's change
// counter (user_changes.seq, read back by GET /api/last-modified) and then
// pushes a 'change' notification to every open EventSource for that user.
// The client re-fetches only when it receives the event or, on resume, when
// the counter moved — no idle DB queries.
const { queries } = require('../db');
const connections = new Map(); // userId → Set<res>
let closing = false;            // set once shutdown has begun

function addConnection(userId, res) {
  // A stream opened on an already-accepted keep-alive socket after shutdown
  // began would otherwise hold server.close() open; end it straight away.
  if (closing) { res.end(); return; }
  const key = String(userId);
  if (!connections.has(key)) connections.set(key, new Set());
  connections.get(key).add(res);
}

function removeConnection(userId, res) {
  const key = String(userId);
  const set  = connections.get(key);
  if (!set) return;
  set.delete(res);
  if (set.size === 0) connections.delete(key);
}

// Call it once the write has committed, i.e. after transaction(fn) returns,
// never inside fn: the bump would join the transaction (AsyncLocalStorage on
// Postgres), so a failed bump would abort the write with it, and the SSE push
// would go out before the commit. Never bump before the write either: a
// client could then read the new counter, re-fetch the old data and believe
// it is up to date. Bumping after the commit means the counter only ever
// advances for a change that is already visible.
async function emitUserChange(userId) {
  try {
    await queries.changes.bump.run(userId);
  } catch (err) {
    // The write itself already succeeded, so don't turn it into a 500. The
    // client's catch-up also compares the task/column stamp, and SSE still
    // fires below; log loudly so a missing migration is noticed.
    console.error('[events] change counter bump failed:', err.message);
  }
  const set = connections.get(String(userId));
  if (!set || set.size === 0) return;
  const payload = 'data: change\n\n';
  for (const res of set) {
    try { res.write(payload); } catch (_) { /* client disconnected */ }
  }
}

// Graceful shutdown: SSE responses never end on their own, so server.close()
// would wait for them forever. End every stream (clients reconnect via
// EventSource + the polling fallback) and refuse new ones from here on.
function closeAllConnections() {
  closing = true;
  for (const set of connections.values()) {
    for (const res of set) {
      try { res.end(); } catch (_) { /* already gone */ }
    }
  }
  connections.clear();
}

module.exports = { addConnection, removeConnection, emitUserChange, closeAllConnections };
