#!/usr/bin/env bash
# ============================================================
# taskpapr Android app test — builds the staging-flavour app (a Trusted Web
# Activity plus the Today home-screen widget, see android/), installs it on
# the test host's emulator, checks that it launches into taskpapr, and drives
# the widget against a throwaway server.
#
# Usage: MOBILE_TEST_HOST=user@test-host bash test/android.sh
#
# Uses the same test host, emulator, lock and droid.sh as test/mobile.sh (see
# test/mobile/README.md). The app opens the real staging site, but only its
# public sign-in page: nothing signs in and no data is read or written.
#
# What it checks:
#   1. the staging release APK builds and is signed (signing is configured on
#      the host; see android/README.md)
#   2. it installs, launches, and Chrome shows the taskpapr sign-in page
#   3. whether Chrome verified the app against the site's
#      /.well-known/assetlinks.json: verified = full-screen, no URL bar.
#      Unverified only fails when ANDROID_EXPECT_VERIFIED=1, because it
#      depends on the deployed server's ANDROID_APP_LINKS, not on this code.
#   4. the home-screen widget, using the *debug* build (separate app ID,
#      server origin overridable, plain HTTP to localhost allowed) against a
#      THROWAWAY server on the test host (temp DB, never a real instance),
#      reached from the emulator as http://localhost:PORT via adb reverse:
#      connect with a real tp_ API key, add the widget, compare its list with
#      the API, tick a task (checked through the API), + opens quick capture,
#      opening the app refreshes it, Bearer auth with sign-in required, an
#      unreachable server shows "couldn't refresh", a revoked key shows
#      "Reconnect needed", and the periodic refresh is scheduled.
#
# Environment:
#   MOBILE_TEST_HOST         ssh target of the test host (required)
#   ANDROID_REMOTE_DIR       build directory on the host (default taskpapr-android-build)
#   ANDROID_EXPECT_VERIFIED  1 = fail if the URL bar is showing
#   ANDROID_PORT             throwaway server port on the host (default 3099)
#   ANDROID_LOCAL_PORT       local end of the ssh tunnel for API checks (default 3198)
#   ANDROID_LOCK_HELD        1 = the caller (e.g. test/mobile.sh) already holds
#                            the emulator lock and owns the emulator: don't take
#                            or release the lock, and never stop the emulator
#   MOBILE_SHOTS_DIR         where screenshots land (default test/mobile/screenshots)
#   MOBILE_LOCK_WAIT / MOBILE_LOCK_STALE   as in test/mobile.sh
#
# Exit code: 0 = all passed, 1 = a check failed, 2 = setup problem.
# ============================================================

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOST="${MOBILE_TEST_HOST:-}"
REMOTE_DIR="${ANDROID_REMOTE_DIR:-taskpapr-android-build}"   # relative to the host's $HOME
SHOTS_DIR="${MOBILE_SHOTS_DIR:-$ROOT/test/mobile/screenshots}"
LOCK_WAIT="${MOBILE_LOCK_WAIT:-900}"
LOCK_STALE="${MOBILE_LOCK_STALE:-3600}"
EXPECT_VERIFIED="${ANDROID_EXPECT_VERIFIED:-0}"
LOCK_HELD="${ANDROID_LOCK_HELD:-0}"

PORT="${ANDROID_PORT:-3099}"
LOCAL_PORT="${ANDROID_LOCAL_PORT:-3198}"
API="http://localhost:$LOCAL_PORT"     # the throwaway server, through the ssh tunnel
BASE="http://localhost:$PORT"          # the same server as the emulator sees it

PKG="com.taskpapr.app.staging"
DEBUG_PKG="com.taskpapr.app.staging.debug"
SETUP="com.taskpapr.app.widget.SetupActivity"
DEBUG_APK="android/app/build/outputs/apk/staging/debug/app-staging-debug.apk"
LAUNCHER="com.google.androidbrowserhelper.trusted.LauncherActivity"
APK="android/app/build/outputs/apk/staging/release/app-staging-release.apk"
SIGN_IN="Sign in with GitHub"   # on the staging sign-in page

GREEN='\033[0;32m'; RED='\033[0;31m'; YELLOW='\033[1;33m'; NC='\033[0m'
PASS=0
ok()    { echo -e "  ${GREEN}✓${NC}  $1"; PASS=$((PASS+1)); }
info()  { echo -e "  ${YELLOW}→${NC}  $1"; }
fail()  { echo -e "  ${RED}✗${NC}  $1" >&2; exit 1; }
setup_fail() { echo -e "  ${RED}✗${NC}  setup: $1" >&2; exit 2; }

[[ -n "$HOST" ]] || setup_fail "set MOBILE_TEST_HOST=user@host (the machine running the Android emulator)"
for t in ssh rsync curl jq node; do command -v "$t" >/dev/null || setup_fail "'$t' is required locally"; done

CTL_DIR="$(mktemp -d)"
SSH=(ssh -o BatchMode=yes -o ConnectTimeout=15 -o ControlMaster=auto
     -o "ControlPath=$CTL_DIR/ctl" -o ControlPersist=120)
# The host's login shell config provides JAVA_HOME, ANDROID_HOME and the
# signing config (TASKPAPR_KEYSTORE_PROPERTIES); non-interactive zsh reads
# ~/.zshenv, so run commands through it.
r()     { "${SSH[@]}" "$HOST" "$*"; }
droid() { r "bash ~/$REMOTE_DIR/test/mobile/droid.sh $(printf '%q ' "$@")"; }
adb()   { r "\"\${ANDROID_HOME:-\$HOME/Library/Android/sdk}/platform-tools/adb\" $* </dev/null"; }

LOCKED=0; EMULATOR_WAS_RUNNING=1; INSTALLED=0; STEP=0
DEBUG_INSTALLED=0; SERVER_STARTED=0; TUNNEL=0; REVERSED=0; RUN_TMP=""

cleanup() {
  local code=$?
  set +e
  if [[ $LOCKED == 1 || $LOCK_HELD == 1 ]]; then
    echo; info "tearing down"
    mkdir -p "$SHOTS_DIR"
    rm -f "$SHOTS_DIR"/android-*.png   # only this script's screenshots
    rsync -a -e "${SSH[*]}" "$HOST:$REMOTE_DIR/.shots/" "$SHOTS_DIR/" 2>/dev/null \
      && info "screenshots: $SHOTS_DIR"
    [[ $INSTALLED == 1 ]] && adb uninstall "$PKG" >/dev/null
    # Uninstalling also removes the app's widgets from the home screen.
    [[ $DEBUG_INSTALLED == 1 ]] && adb uninstall "$DEBUG_PKG" >/dev/null
    [[ $REVERSED == 1 ]] && adb reverse --remove "tcp:$PORT" >/dev/null 2>&1
    [[ $TUNNEL == 1 ]] && "${SSH[@]}" -O cancel -L "$LOCAL_PORT:localhost:$PORT" "$HOST" 2>/dev/null
    [[ $SERVER_STARTED == 1 ]] && stop_server >/dev/null 2>&1
    [[ -n "$RUN_TMP" ]] && r "rm -rf $RUN_TMP"
    # In ANDROID_LOCK_HELD mode the caller owns the emulator; leave it running.
    [[ $EMULATOR_WAS_RUNNING == 0 && $LOCK_HELD != 1 ]] && droid stop >/dev/null
    [[ $LOCKED == 1 ]] && r "rm -rf ~/emulator.lock"
  fi
  "${SSH[@]}" -O exit "$HOST" 2>/dev/null
  rm -rf "$CTL_DIR"
  echo
  if [[ $code == 0 ]]; then echo -e "${GREEN}android: all $PASS checks passed${NC}"
  else echo -e "${RED}android: FAILED (exit $code) after $PASS passing checks${NC}"; fi
  exit $code
}
trap cleanup EXIT
trap 'exit 130' INT TERM

shot() {
  STEP=$((STEP+1))
  droid shot "$REMOTE_DIR/.shots/$(printf 'android-%02d-%s.png' "$STEP" "$1")" || true
}

# ── Lock ──────────────────────────────────────────────────────
# Taken before syncing and building: two runs share ~/$REMOTE_DIR, so a
# second run must not swap sources or the APK under the first.
echo "taskpapr android test → $HOST"
r true || setup_fail "cannot ssh to $HOST"
if [[ $LOCK_HELD != 1 ]]; then
  info "acquiring emulator lock"
  deadline=$(( SECONDS + LOCK_WAIT ))
  until r "mkdir ~/emulator.lock 2>/dev/null && echo \"\$(date +%s) android.sh from $(hostname)\" > ~/emulator.lock/owner"; do
    age=$(r "echo \$(( \$(date +%s) - \$(cut -d' ' -f1 ~/emulator.lock/owner 2>/dev/null || date +%s) ))")
    if (( age > LOCK_STALE )); then
      info "removing stale lock (${age}s old)"; r "rm -rf ~/emulator.lock"; continue
    fi
    (( SECONDS < deadline )) || setup_fail "emulator lock still held after ${LOCK_WAIT}s: $(r 'cat ~/emulator.lock/owner')"
    sleep 5
  done
  LOCKED=1
fi

# ── Build ─────────────────────────────────────────────────────
info "syncing android/ to ~/$REMOTE_DIR"
# (the host's shell may be zsh, where an unmatched glob is an error, so no globs)
r "rm -rf ~/$REMOTE_DIR/.shots && mkdir -p ~/$REMOTE_DIR/test/mobile ~/$REMOTE_DIR/.shots" \
  || setup_fail "cannot create ~/$REMOTE_DIR on the host"
rsync -az --delete -e "${SSH[*]}" --exclude .gradle --exclude build --exclude local.properties \
  "$ROOT/android/" "$HOST:$REMOTE_DIR/android/" || setup_fail "rsync to host failed"
rsync -az -e "${SSH[*]}" "$ROOT/package.json" "$HOST:$REMOTE_DIR/package.json"
rsync -az -e "${SSH[*]}" "$ROOT/test/mobile/droid.sh" "$HOST:$REMOTE_DIR/test/mobile/droid.sh"

info "building the staging release and debug APKs (first run downloads Gradle and dependencies)"
r "cd ~/$REMOTE_DIR/android && ./gradlew --no-daemon -q -Ptaskpapr.testOrigin=http://localhost:$PORT assembleStagingRelease assembleStagingDebug </dev/null > ../build.log 2>&1" \
  || { r "tail -30 ~/$REMOTE_DIR/build.log" >&2; fail "the staging APKs did not build"; }
# apksigner exits non-zero for an unsigned APK, i.e. no signing config on the
# host. Use the newest build-tools by version (several can coexist).
r "bt=\$(ls -d \"\${ANDROID_HOME:-\$HOME/Library/Android/sdk}\"/build-tools/* | sort -V | tail -1) && \
   \"\$bt/apksigner\" verify ~/$REMOTE_DIR/$APK </dev/null" >/dev/null 2>&1 \
  || setup_fail "the APK built but isn't signed: set TASKPAPR_KEYSTORE_PROPERTIES on the host (android/README.md)"
ok "the staging release APK builds and is signed"

# ── Emulator ──────────────────────────────────────────────────
droid running || EMULATOR_WAS_RUNNING=0
info "booting emulator$([[ $EMULATOR_WAS_RUNNING == 1 ]] && echo ' (already running)')"
droid boot >/dev/null || setup_fail "emulator failed to boot"
# Wifi/data settings survive cold boots, so a run that switched the network
# off and didn't finish would leave this one offline; and right after boot
# the network can take a few seconds. Make sure it's on and working.
droid net on >/dev/null 2>&1 || true
online=0
for _ in $(seq 1 60); do
  # Android marks a network VALIDATED once its own internet check succeeds.
  conn=$(adb shell dumpsys connectivity 2>/dev/null) || conn=""
  [[ "$conn" == *NetworkAgentInfo*VALIDATED* ]] && { online=1; break; }
  sleep 1
done
[[ $online == 1 ]] \
  || setup_fail "the emulator has no internet connection (needed to reach staging)"

# ── Install + launch ──────────────────────────────────────────
adb uninstall "$PKG" >/dev/null 2>&1 || true   # start clean: no state from earlier runs
out=$(adb install "\$HOME/$REMOTE_DIR/$APK" 2>&1) || true
[[ "$out" == *Success* ]] || fail "the APK did not install: $out"
INSTALLED=1
droid has-package "^package:${PKG//./\\.}[[:space:]]*\$" || fail "$PKG is not listed after installing"
ok "installs on the emulator as $PKG"

adb shell am force-stop com.android.chrome
out=$(adb shell am start -W -n "$PKG/$LAUNCHER" 2>&1) || true
[[ "$out" == *"Status: ok"* ]] || fail "the launcher activity did not start: $out"
# Render's free tier can take ~a minute to wake staging up.
droid wait-for "$SIGN_IN" 150 || { shot no-ui; fail "the app did not show the taskpapr sign-in page"; }
top=$(droid top-activity)
[[ "$top" == com.android.chrome/*customtabs.CustomTabActivity ]] \
  || { shot wrong-activity; fail "taskpapr opened in '$top', not in a Chrome Trusted Web Activity"; }
ok "launches into taskpapr (sign-in page) inside Chrome's Trusted Web Activity"
shot launched

# ── Verified (no URL bar) or fallback ─────────────────────────
# Chrome shows a Custom Tab toolbar with a URL bar when verification fails.
adb shell uiautomator dump /sdcard/android-ui.xml >/dev/null
ui=$(adb shell cat /sdcard/android-ui.xml) || ui=""
url_bars=0
[[ "$ui" == *'com.android.chrome:id/url_bar'* ]] && url_bars=1
if [[ $url_bars == 0 ]]; then
  ok "Chrome verified the app against the site's assetlinks.json: full-screen, no URL bar"
elif [[ "$EXPECT_VERIFIED" == 1 ]]; then
  shot url-bar
  fail "a URL bar is showing: the site's /.well-known/assetlinks.json doesn't list $PKG with this signing key (check ANDROID_APP_LINKS on the server)"
else
  echo -e "  ${YELLOW}–${NC}  NOTE: URL bar showing (site not verified for $PKG yet). Set ANDROID_APP_LINKS on the server, then rerun with ANDROID_EXPECT_VERIFIED=1"
fi

# ══ Home-screen widget (debug build, throwaway server) ════════
echo
info "widget: setting up a throwaway server on the host"

# Server code + dependencies, cached between runs by package-lock hash.
rsync -az --delete -e "${SSH[*]}" \
  --exclude .git --exclude node_modules --exclude data --exclude '.env*' --exclude .claude \
  --exclude android --exclude test/mobile/screenshots --exclude .lockhash \
  "$ROOT/" "$HOST:$REMOTE_DIR/server/" || setup_fail "rsync of the server code failed"
node_ok=$(r "node -e 'const [a,b]=process.versions.node.split(\".\").map(Number);console.log(a>22||(a==22&&b>=5)?\"yes\":process.version)'" 2>/dev/null || echo missing)
[[ "$node_ok" == yes ]] || setup_fail "host needs Node 22.5+ on PATH (found: $node_ok)"
r "cd ~/$REMOTE_DIR/server && h=\$(shasum package-lock.json | cut -d' ' -f1) && \
   if [ -d node_modules ] && [ \"\$(cat .lockhash 2>/dev/null)\" = \"\$h\" ]; then echo deps-cached; \
   else npm ci --omit=dev --no-audit --no-fund --loglevel=error >/dev/null && echo \$h > .lockhash && echo deps-installed; fi" \
  | sed 's/^/  →  /' || setup_fail "npm ci failed on the host"

r "curl -fs localhost:$PORT/health >/dev/null" \
  && setup_fail "something is already listening on the host's port $PORT (ANDROID_PORT to change)"
RUN_TMP=$(r "mktemp -d /tmp/taskpapr-android.XXXXXX")

# The debug build declares http://localhost:PORT as its site (asset
# statements), so when the throwaway server vouches for it with the debug
# APK's own fingerprint, Chrome opens it verified: full-screen, no URL bar,
# the same path as the release app on a phone.
certs=$(r "bt=\$(ls -d \"\${ANDROID_HOME:-\$HOME/Library/Android/sdk}\"/build-tools/* | sort -V | tail -1) && \
           \"\$bt/apksigner\" verify --print-certs ~/$REMOTE_DIR/$DEBUG_APK </dev/null") \
  || setup_fail "could not read the debug APK's signing certificate"
digest=$(sed -n 's/.*SHA-256 digest: *\([0-9a-fA-F]\{64\}\).*/\1/p' <<<"$certs" | head -1)
[[ -n "$digest" ]] || setup_fail "could not read the debug APK's signing fingerprint"
APP_LINKS="$DEBUG_PKG=$(tr '[:lower:]' '[:upper:]' <<<"$digest" | sed 's/../&:/g; s/:$//')"

# start_server single|signin — same temp DB both times. Single-user mode lets
# the test create a real API key without OAuth; restarting with sign-in
# required (fake GitHub credentials, nothing contacts GitHub) then exercises
# real Bearer-key auth, as on staging and production.
start_server() {
  local env="SINGLE_USER_MODE=true"
  [[ $1 == signin ]] && env="SINGLE_USER_MODE=false GITHUB_CLIENT_ID=android-test GITHUB_CLIENT_SECRET=android-test"
  r "cd ~/$REMOTE_DIR/server && ($env PORT=$PORT DB_PATH=$RUN_TMP/test.db ANDROID_APP_LINKS='$APP_LINKS' \
     nohup node server.js >> $RUN_TMP/server.log 2>&1 </dev/null &)"
  SERVER_STARTED=1
  r "for i in \$(seq 1 30); do curl -fs localhost:$PORT/health >/dev/null && exit 0; sleep 1; done; exit 1" \
    || { r "tail -20 $RUN_TMP/server.log" >&2; setup_fail "throwaway server did not become healthy"; }
}
# SIGKILL by port: the graceful SIGTERM path waits for open connections.
stop_server() {
  r "p=\$(lsof -tiTCP:$PORT -sTCP:LISTEN 2>/dev/null); [ -n \"\$p\" ] && kill -9 \$p; \
     for i in \$(seq 1 20); do curl -fs localhost:$PORT/health >/dev/null || exit 0; sleep 0.5; done; exit 1"
}
start_server single

curl -fs "$API/health" >/dev/null 2>&1 && setup_fail "local port $LOCAL_PORT is busy (ANDROID_LOCAL_PORT to change)"
"${SSH[@]}" -O forward -L "$LOCAL_PORT:localhost:$PORT" "$HOST" 2>/dev/null || setup_fail "ssh port forward failed"
TUNNEL=1
curl -fs "$API/health" >/dev/null || setup_fail "server not reachable through the tunnel"

KEY=$(curl -fs -X POST "$API/api/keys" -H 'Content-Type: application/json' -d '{"name":"android widget test"}' | jq -r .key)
[[ "$KEY" == tp_* ]] || setup_fail "could not create an API key on the throwaway server"
AUTH=(-H "Authorization: Bearer $KEY")
api()      { curl -fs "${AUTH[@]}" "$API$1"; }
api_json() { curl -fs "${AUTH[@]}" -X "$1" -H 'Content-Type: application/json' -d "$3" "$API$2"; }
new_task() {  # title [patch-json] → id
  local id
  id=$(api_json POST /api/tasks "$(jq -nc --arg t "$1" --argjson c "$COL" '{title:$t,column_id:$c}')" | jq -r .id)
  [[ -n "${2:-}" ]] && api_json PATCH "/api/tasks/$id" "$2" >/dev/null
  echo "$id"
}
# Today's not-done titles in the web app's order (todayTasksSorted() in
# public/app.js): today_order first (unset last), then position.
expected_today() {
  api /api/tasks | jq -r '[.[] | select((.today_flag == 1 or .today_flag == true) and .status != "done")]
    | sort_by([(.today_order // 9999), .position]) | .[].title'
}

COL=$(api /api/columns | jq -r '.[0].id')
new_task "Widget A" '{"today_flag":true,"today_order":1}' >/dev/null
B_ID=$(new_task "Widget B" '{"today_flag":true,"today_order":0}')
new_task "Widget C" '{"today_flag":true}' >/dev/null
new_task "Not in Today" >/dev/null
new_task "Done in Today" '{"today_flag":true,"status":"done"}' >/dev/null

droid reverse "$PORT" || setup_fail "adb reverse failed"
REVERSED=1

# UI helpers for labels that change (footer times): match by prefix.
ui_nodes() {
  adb shell uiautomator dump /sdcard/android-ui.xml >/dev/null 2>&1
  adb shell cat /sdcard/android-ui.xml | tr '>' '\n' | grep -v 'bounds="\[0,0\]\[0,0\]"'
}
has_prefix() { local out; out=$(ui_nodes); [[ "$out" == *"text=\"$1"* ]]; }
wait_prefix() {  # PREFIX [SECONDS]
  local deadline=$(( SECONDS + ${2:-30} ))
  while (( SECONDS < deadline )); do has_prefix "$1" && return 0; sleep 1; done
  return 1
}
tap_prefix() {
  local node b
  node=$(ui_nodes | grep -F "text=\"$1" | head -1)
  b=$(grep -oE 'bounds="\[[0-9]+,[0-9]+\]\[[0-9]+,[0-9]+\]"' <<<"$node" | grep -oE '[0-9]+' | tr '\n' ' ')
  # shellcheck disable=SC2086  # four numbers, split on purpose
  set -- $b
  [[ $# -eq 4 ]] || return 1
  adb shell input tap $(( ($1 + $3) / 2 )) $(( ($2 + $4) / 2 ))
}
wait_gone() {  # LABEL [SECONDS]
  local deadline=$(( SECONDS + ${2:-30} ))
  while (( SECONDS < deadline )); do droid has "$1" || return 0; sleep 1; done
  return 1
}
# Titles the widget shows, top to bottom (from each tick's content-desc).
widget_titles() {
  ui_nodes | grep -oE 'content-desc="Complete [^"]*"' | sed -e 's/^content-desc="Complete //' -e 's/"$//'
}

# 1. Connect with the key on the setup screen (debug builds take the test
#    server's origin as an intent extra).
adb uninstall "$DEBUG_PKG" >/dev/null 2>&1 || true
out=$(adb install "\$HOME/$REMOTE_DIR/$DEBUG_APK" 2>&1) || true
[[ "$out" == *Success* ]] || fail "the debug APK did not install: $out"
DEBUG_INSTALLED=1
adb shell am start -n "$DEBUG_PKG/$SETUP" --es origin "$BASE" >/dev/null
droid wait-for "Connect" 30 || { shot setup-missing; fail "the widget setup screen did not open"; }
droid tap-text "Paste your API key (tp_…)"
droid type "$KEY"
droid tap-text "Connect"
droid wait-for "Connected as Local User." 30 \
  || { shot setup-failed; fail "the setup screen did not accept a valid API key"; }
shot widget-setup
ok "widget setup: a pasted tp_ key is checked against the server and accepted"

# 2. Add the widget from the setup screen and compare it with the API.
droid tap-text "Add widget to home screen"
droid wait-for "Add to home screen" 20 || { shot pin-dialog; fail "the launcher did not offer to add the widget"; }
droid tap-text "Add to home screen"
sleep 2; droid key 3
mapfile -t want < <(expected_today)
(( ${#want[@]} == 3 )) || fail "test setup: expected 3 tasks in Today, the API has ${#want[@]}"
droid wait-for "Today (3)" 40 || { shot widget-missing; fail "the widget did not appear on the home screen showing Today (3)"; }
mapfile -t got < <(widget_titles)
[[ "${got[*]}" == "${want[*]}" ]] \
  || { shot widget-order; fail "widget shows [${got[*]}], the API's Today is [${want[*]}]"; }
droid has "Not in Today"  && fail "the widget shows a task that isn't in Today"
droid has "Done in Today" && fail "the widget shows a task that's already done"
has_prefix "Updated " || fail "the widget has no 'Updated …' footer"
shot widget-added
ok "widget lists Today's not-done tasks in the API's Today order (${want[*]}), with an 'Updated' time"

# 3. Tick a task: done in the API, gone from the widget.
droid tap-text "Complete Widget B"
done_ok=0
for _ in $(seq 1 20); do
  [[ "$(api "/api/tasks" | jq -r --argjson id "$B_ID" '.[] | select(.id == $id) | .status')" == "done" ]] && { done_ok=1; break; }
  sleep 1
done
[[ $done_ok == 1 ]] || { shot tick; fail "ticking 'Widget B' on the widget did not mark it done in the API"; }
wait_gone "Widget B" 20 || { shot tick; fail "'Widget B' is done in the API but still on the widget"; }
droid wait-for "Today (2)" 10 || fail "the widget's count did not update after the tick"
shot widget-ticked
ok "ticking a task completes it through the API and the widget updates"

# 4. + opens quick capture in the app.
droid tap-text "Add task"
droid dismiss-popups
droid wait-for "What needs doing?" 60 || { shot capture; fail "the widget's + did not open quick capture"; }
top=$(droid top-activity)
[[ "$top" == com.android.chrome/*customtabs.CustomTabActivity ]] || fail "+ opened '$top', not the app's Trusted Web Activity"
ui=$(ui_nodes)
[[ "$ui" != *com.android.chrome:id/url_bar* ]] \
  || { shot capture-url-bar; fail "+ opened capture with a URL bar: the app wasn't verified against the test server. Chrome caches failed verifications per app and origin; if an earlier run launched this app before the server published assetlinks.json, clear it with: adb shell pm clear com.android.chrome"; }
shot widget-capture
ok "+ opens the web app's quick capture, full-screen in the verified app"

# 5. Opening the app refreshes the widget: change Today behind its back,
#    open the app from the widget header, come back.
droid key 3
new_task "Added while away" '{"today_flag":true,"today_order":5}' >/dev/null
droid wait-for "Open taskpapr" 20 || fail "the widget header is missing"
droid has "Added while away" && fail "test setup: the widget refreshed before the app was opened"
droid tap-text "Open taskpapr"
droid wait-for "Show board" 60 || { shot open-app; fail "the widget header did not open the taskpapr app"; }
droid key 3
droid wait-for "Added while away" 30 || { shot open-refresh; fail "opening the app did not refresh the widget"; }
ok "the header opens the app, and opening the app refreshes the widget"

# 6. With sign-in required (as on staging/production): Bearer key auth.
stop_server || setup_fail "could not stop the throwaway server"
start_server signin
[[ "$(curl -s -o /dev/null -w '%{http_code}' "$API/api/tasks")" == 401 ]] \
  || fail "test setup: the restarted server doesn't require sign-in"
new_task "Signed-in change" '{"today_flag":true,"today_order":6}' >/dev/null
tap_prefix "Updated " || fail "could not tap the widget's footer to refresh"
droid wait-for "Signed-in change" 30 || { shot signin; fail "the widget did not refresh with its API key when sign-in is required"; }
ok "with sign-in required, the widget refreshes using its API key (footer: tap to refresh)"

# 7. Server unreachable: an error line, and the list stays labelled with
#    the time it was fetched (never shown as current).
stop_server || setup_fail "could not stop the throwaway server"
tap_prefix "Updated " || fail "could not tap the widget's footer to refresh"
wait_prefix "Couldn’t refresh" 30 || { shot offline; fail "the widget did not report that it couldn't refresh"; }
has_prefix "Couldn’t refresh (offline or server unreachable). Showing " \
  || fail "the refresh error doesn't say which fetch the list is from"
droid has "Signed-in change" || fail "the widget dropped the last good list instead of labelling it"
shot widget-offline
ok "an unreachable server shows 'Couldn't refresh … Showing <time>' and keeps the labelled list"
start_server signin

# 8. Revoke the key: the list is replaced by "Reconnect needed".
key_id=$(api /api/keys | jq -r '.[0].id')
api_json DELETE "/api/keys/$key_id" '{}' >/dev/null || fail "test setup: could not revoke the API key"
[[ "$(curl -s -o /dev/null -w '%{http_code}' "${AUTH[@]}" "$API/api/tasks")" == 401 ]] \
  || fail "test setup: the revoked key still works"
tap_prefix "Couldn’t refresh" || fail "could not tap the widget's footer to retry"
droid wait-for "Reconnect needed" 30 || { shot revoked; fail "a revoked key did not show 'Reconnect needed'"; }
droid has "Widget A" && fail "the widget still shows tasks after its key was revoked"
shot widget-revoked
ok "a revoked key replaces the list with 'Reconnect needed'"

# 9. The 15-minute background refresh is scheduled with WorkManager, only
#    when there's a network. Read what the app asked WorkManager for from its
#    database (no_backup/androidx.work.workdb, readable in debug builds with
#    `run-as`); JobScheduler's own job list is no good for this, since
#    WorkManager re-registers the job after each run.
WM_DIR=$(mktemp -d)
for f in androidx.work.workdb androidx.work.workdb-wal androidx.work.workdb-shm; do
  r "\"\${ANDROID_HOME:-\$HOME/Library/Android/sdk}/platform-tools/adb\" exec-out run-as $DEBUG_PKG cat no_backup/$f </dev/null" \
    > "$WM_DIR/$f" 2>/dev/null || rm -f "$WM_DIR/$f"
done
wm=$(node --no-warnings -e '
  const { DatabaseSync } = require("node:sqlite");
  const db = new DatabaseSync(process.argv[1], { readOnly: true });
  const rows = db.prepare("SELECT worker_class_name AS c, interval_duration AS i, required_network_type AS n, state AS s FROM workspec").all();
  console.log(JSON.stringify(rows));
' "$WM_DIR/androidx.work.workdb" 2>&1) || wm="error: $wm"
sizes=$(cd "$WM_DIR" && wc -c -- * 2>/dev/null | tr '\n' ' ')
rm -rf "$WM_DIR"
# interval_duration in ms; required_network_type 1 = CONNECTED; state 0/1 = enqueued/running
periodic=$(jq -r '[.[] | select((.c | endswith(".RefreshWorker")) and .i == 900000 and .n == 1 and .s <= 1)] | length' <<<"$wm" 2>/dev/null) || periodic=0
[[ "${periodic:-0}" -ge 1 ]] \
  || { echo "  WorkManager database ($sizes): $wm" >&2; fail "no 15-minute, network-only periodic refresh is enqueued in WorkManager"; }
ok "a 15-minute periodic refresh is scheduled, only when there's a network"
