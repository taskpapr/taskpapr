#!/usr/bin/env bash
# ============================================================
# taskpapr Android release — builds and signs the Android app (android/) on
# the build host that holds the release key, verifies the APK's signing
# certificate, and publishes it as a GitHub Release that Obtainium can track.
# See android/README.md ("Releases and updates") for the procedure.
#
# Usage:
#   ANDROID_RELEASE_HOST=user@build-host scripts/android-release.sh [options]
#
# Options:
#   --dry-run          build and verify, then print the release plan; don't
#                      tag or publish anything
#   --ref REF          commit to build (default: origin/staging, or
#                      origin/main with --prod). Publishing requires it to be
#                      on that branch on GitHub.
#   --allow-unchanged  publish even if nothing under android/ changed since the
#                      previous android-v* release (needed for the first one)
#   --prod             also build and publish the prod flavour
#                      (com.taskpapr.app). GATED: only once production serves
#                      ANDROID_APP_LINKS for it; see android/README.md
#   --check TAG        don't build: download TAG's APKs from GitHub and verify
#                      them (signature, certificate, package, version) on the
#                      build host
#   -h, --help         show this help
#
# Environment:
#   ANDROID_RELEASE_HOST         ssh target of the build host; falls back to
#                                MOBILE_TEST_HOST. Never committed.
#   ANDROID_RELEASE_CERT_SHA256  expected signing-certificate SHA-256
#                                (default: the taskpapr release key below)
#   ANDROID_RELEASE_REMOTE_DIR   build directory on the host, relative to its
#                                $HOME (default taskpapr-android-release)
#   ANDROID_RELEASE_MIN_FREE_GB  refuse to build below this much free disk on
#                                the host (default 8)
#   ANDROID_RELEASE_REPO         GitHub owner/repo (default: this checkout's)
#
# The host needs JDK 21, the Android SDK (ANDROID_HOME, or the default
# ~/Library/Android/sdk) and TASKPAPR_KEYSTORE_PROPERTIES, all set in its
# login environment (e.g. ~/.zshenv). The key never leaves the host: only the
# signed APK is copied back.
#
# Exit code: 0 = done, 1 = refused or a check failed, 2 = setup problem.
# ============================================================

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# The taskpapr release key's certificate. Public: Android pins the first
# install to it, and anyone can compare it with `apksigner verify --print-certs`.
DEFAULT_CERT="58:06:49:F8:F7:81:FD:1D:C9:EA:1C:79:B1:3F:07:69:E1:99:31:0E:43:2C:70:E3:C9:D7:51:A5:7E:E3:AD:3F"

HOST="${ANDROID_RELEASE_HOST:-${MOBILE_TEST_HOST:-}}"
EXPECTED_CERT="${ANDROID_RELEASE_CERT_SHA256:-$DEFAULT_CERT}"
REMOTE_DIR="${ANDROID_RELEASE_REMOTE_DIR:-taskpapr-android-release}"
MIN_FREE_GB="${ANDROID_RELEASE_MIN_FREE_GB:-8}"
REPO="${ANDROID_RELEASE_REPO:-}"

DRY_RUN=0; ALLOW_UNCHANGED=0; PROD=0; REF=""; CHECK_TAG=""

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
ok()     { echo -e "  ${GREEN}✓${NC}  $1"; }
info()   { echo -e "  ${YELLOW}→${NC}  $1"; }
refuse() { echo -e "  ${RED}✗${NC}  REFUSED: $1" >&2; exit 1; }
setup_fail() { echo -e "  ${RED}✗${NC}  setup: $1" >&2; exit 2; }
usage()  { sed -n '2,/^# =====/{/^# =====/d;s/^# \{0,1\}//;p}' "${BASH_SOURCE[0]}"; }

while (( $# )); do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --allow-unchanged) ALLOW_UNCHANGED=1 ;;
    --prod) PROD=1 ;;
    --ref) [[ $# -ge 2 ]] || setup_fail "--ref needs a value"; REF="$2"; shift ;;
    --check) [[ $# -ge 2 ]] || setup_fail "--check needs a tag"; CHECK_TAG="$2"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) setup_fail "unknown option '$1' (see --help)" ;;
  esac
  shift
done

[[ -n "$HOST" ]] || setup_fail "set ANDROID_RELEASE_HOST=user@host (the build host with the release key)"
for t in git gh ssh rsync; do command -v "$t" >/dev/null || setup_fail "'$t' is required locally"; done
[[ "$REMOTE_DIR" =~ ^[A-Za-z0-9._/-]+$ && "$REMOTE_DIR" != *..* ]] \
  || setup_fail "ANDROID_RELEASE_REMOTE_DIR must be a plain relative path"

# Certificates compare as lowercase hex without colons.
norm_cert() { tr -d ': ' <<<"$1" | tr '[:upper:]' '[:lower:]'; }
EXPECTED_HEX="$(norm_cert "$EXPECTED_CERT")"
[[ "$EXPECTED_HEX" =~ ^[0-9a-f]{64}$ ]] || setup_fail "expected certificate is not a SHA-256 fingerprint: $EXPECTED_CERT"

sha256_local() {
  if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1
  else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

cd "$ROOT"
[[ -n "$REPO" ]] || REPO="$(gh repo view --json nameWithOwner -q .nameWithOwner)" \
  || setup_fail "can't tell which GitHub repo this is; set ANDROID_RELEASE_REPO"

# ── Build host ────────────────────────────────────────────────
CTL_DIR="$(mktemp -d)"
OUT_DIR="$(mktemp -d)"
SSH=(ssh -o BatchMode=yes -o ConnectTimeout=15 -o ControlMaster=auto
     -o "ControlPath=$CTL_DIR/ctl" -o ControlPersist=120)
LOCKED=0
# Commands run through the host's login shell, which sets JAVA_HOME,
# ANDROID_HOME and TASKPAPR_KEYSTORE_PROPERTIES. Keep them glob-free: the
# shell may be zsh, where an unmatched glob is an error.
r() { "${SSH[@]}" "$HOST" "$*"; }
# Runs a bash script from stdin on the host, with arguments. Every command in
# it that might read stdin needs </dev/null, or it swallows the script.
rbash() { "${SSH[@]}" "$HOST" "bash -s -- $(printf '%q ' "$@")"; }

cleanup() {
  local code=$?
  set +e
  [[ $LOCKED == 1 ]] && r "rmdir ~/$REMOTE_DIR/.lock" 2>/dev/null
  "${SSH[@]}" -O exit "$HOST" 2>/dev/null
  rm -rf "$CTL_DIR"
  [[ $code != 0 ]] && rm -rf "$OUT_DIR"
  exit "$code"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

host_connect() {
  r true || setup_fail "cannot ssh to $HOST"
  r "mkdir -p ~/$REMOTE_DIR" || setup_fail "cannot create ~/$REMOTE_DIR on the host"
  r "mkdir ~/$REMOTE_DIR/.lock" 2>/dev/null \
    || setup_fail "another release run holds ~/$REMOTE_DIR/.lock on the host (remove it if that run is gone)"
  LOCKED=1
}

# verify_apk REMOTE_PATH PACKAGE VERSION — on the host: the APK verifies, has
# exactly one signer whose certificate is the expected one, is the expected
# package and version, and isn't debuggable. Prints the APK's SHA-256.
verify_apk() {
  local apk="$1" pkg="$2" version="$3" out badging hex code maj min pat
  IFS=. read -r maj min pat <<<"$version"
  code=$(( maj * 1000000 + min * 1000 + pat ))
  out=$(rbash "$apk" <<'EOF'
set -euo pipefail
sdk="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
# Several build-tools versions can coexist; take the newest by version.
bt="$sdk/build-tools/$(ls "$sdk/build-tools" | sort -V | tail -1)"
apk="$HOME/$1"
[ -f "$apk" ] || { echo "MISSING $apk"; exit 0; }
echo "== apksigner"; "$bt/apksigner" verify --print-certs -v "$apk" </dev/null 2>&1 || echo "APKSIGNER-FAILED"
echo "== badging";   "$bt/aapt2" dump badging "$apk" </dev/null 2>&1 || echo "AAPT2-FAILED"
echo "== sha256";    shasum -a 256 "$apk" | cut -d' ' -f1
EOF
) || setup_fail "couldn't run apksigner/aapt2 on the host"
  [[ "$out" != MISSING* ]] || refuse "no APK at ~/$apk on the host"
  local signer="${out#*== apksigner}"; signer="${signer%%== badging*}"
  badging="${out#*== badging}"; badging="${badging%%== sha256*}"
  APK_SHA256="$(tail -1 <<<"$out")"

  [[ "$signer" == *$'\nVerifies'* && "$signer" != *APKSIGNER-FAILED* ]] \
    || refuse "$apk does not verify (unsigned or corrupt):${signer}"
  [[ "$signer" == *"Number of signers: 1"* ]] || refuse "$apk must have exactly one signer"
  # One line per signature scheme ("V2 Signer: certificate SHA-256 digest: ..."
  # with -v, "Signer #1 certificate ..." without): all must be the same cert.
  hex=$(sed -n 's/^.*[Ss]igner.* certificate SHA-256 digest: *//p' <<<"$signer" | sort -u)
  [[ "$hex" == "$EXPECTED_HEX" ]] \
    || refuse "$apk is signed by certificate ${hex:-<none>}, expected $EXPECTED_HEX. Not publishing."
  ok "signature verifies; signing certificate SHA-256 matches $EXPECTED_CERT"

  [[ "$badging" == *"package: name='$pkg' versionCode='$code' versionName='$version'"* ]] \
    || refuse "$apk is not $pkg $version ($code): $(grep -m1 '^package:' <<<"$badging" || echo "$badging" | head -3)"
  [[ "$badging" != *application-debuggable* ]] || refuse "$apk is debuggable"
  ok "package $pkg, versionName $version, versionCode $code, not debuggable"
  [[ "$APK_SHA256" =~ ^[0-9a-f]{64}$ ]] || setup_fail "couldn't hash $apk on the host"
}

flavours() { echo staging; [[ $PROD == 1 ]] && echo prod; return 0; }
pkg_for()  { if [[ $1 == prod ]]; then echo com.taskpapr.app; else echo com.taskpapr.app.staging; fi; }
asset_for() { echo "taskpapr-$1-$2.apk"; }   # flavour, version

# ── --check: verify a published release ───────────────────────
if [[ -n "$CHECK_TAG" ]]; then
  [[ "$CHECK_TAG" =~ ^android-v([0-9]+\.[0-9]+\.[0-9]+)$ ]] || setup_fail "--check takes a tag like android-v0.46.9"
  VERSION="${BASH_REMATCH[1]}"
  echo "taskpapr android: checking release $CHECK_TAG on $REPO"
  gh release download "$CHECK_TAG" -R "$REPO" -p 'taskpapr-*.apk' -D "$OUT_DIR" \
    || refuse "couldn't download $CHECK_TAG's APKs from $REPO"
  host_connect
  r "rm -rf ~/$REMOTE_DIR/check && mkdir -p ~/$REMOTE_DIR/check"
  found=0
  for flavour in staging prod; do
    asset="$(asset_for "$flavour" "$VERSION")"
    [[ -f "$OUT_DIR/$asset" ]] || continue
    found=1
    info "$asset (downloaded from GitHub)"
    rsync -a -e "${SSH[*]}" "$OUT_DIR/$asset" "${HOST}:$REMOTE_DIR/check/$asset" || setup_fail "rsync to host failed"
    verify_apk "$REMOTE_DIR/check/$asset" "$(pkg_for "$flavour")" "$VERSION"
    [[ "$APK_SHA256" == "$(sha256_local "$OUT_DIR/$asset")" ]] || refuse "$asset changed in transit to the host"
    ok "SHA-256 $APK_SHA256"
  done
  [[ $found == 1 ]] || refuse "$CHECK_TAG has no taskpapr-staging-$VERSION.apk or taskpapr-prod-$VERSION.apk asset"
  r "rm -rf ~/$REMOTE_DIR/check"
  rm -rf "$OUT_DIR"
  echo -e "${GREEN}$CHECK_TAG: published APKs verified${NC}"
  exit 0
fi

# ── What to release ───────────────────────────────────────────
BRANCH=staging; [[ $PROD == 1 ]] && BRANCH=main
git fetch -q origin "$BRANCH" || setup_fail "git fetch origin $BRANCH failed"
REF="${REF:-origin/$BRANCH}"
SHA="$(git rev-parse --verify "$REF^{commit}" 2>/dev/null)" || setup_fail "unknown ref '$REF'"
VERSION="$(git show "$SHA:package.json" | sed -n 's/^ *"version": *"\([^"]*\)".*/\1/p' | head -1)"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
  || refuse "package.json at $REF has version '$VERSION'; releases need a plain X.Y.Z (the app's versionName drops any suffix, and Obtainium compares it with the tag)"
TAG="android-v$VERSION"
echo "taskpapr android release $TAG from ${SHA:0:12} ($REF) → $REPO$([[ $DRY_RUN == 1 ]] && echo '  [dry run]')"
[[ $PROD == 1 ]] && info "--prod: the prod flavour is included. Production must serve ANDROID_APP_LINKS for com.taskpapr.app (android/README.md)."

# Changed since the latest android-v* release? Markdown under android/
# doesn't count: releases are for native changes only.
PREV_TAG=""; PREV_SHA=""
while read -r sha ref; do
  [[ "$ref" == *'^{}' ]] && continue
  PREV_TAG="${ref#refs/tags/}"; PREV_SHA="$sha"
done < <(git ls-remote --tags origin 'refs/tags/android-v*' | sort -t$'\t' -k2,2V)
if [[ -n "$PREV_TAG" ]]; then
  git fetch -q origin "refs/tags/$PREV_TAG:refs/tags/$PREV_TAG" || setup_fail "couldn't fetch $PREV_TAG"
  PREV_SHA="$(git rev-parse "$PREV_TAG^{commit}")"
  # Android (and Obtainium) only install a higher versionCode over an older one.
  prev_version="${PREV_TAG#android-v}"
  if [[ "$prev_version" != "$VERSION" && "$(printf '%s\n%s\n' "$prev_version" "$VERSION" | sort -V | tail -1)" != "$VERSION" ]]; then
    refuse "$VERSION is older than the latest release ($PREV_TAG); phones won't install a downgrade"
  fi
  CHANGES="$(git log --format='- %s (%h)' "$PREV_SHA..$SHA" -- android/ ':(exclude)android/*.md' ':(exclude)android/**/*.md')"
  if git diff --quiet "$PREV_SHA" "$SHA" -- android/ ':(exclude)android/*.md' ':(exclude)android/**/*.md'; then
    if [[ $ALLOW_UNCHANGED == 1 ]]; then info "nothing under android/ changed since $PREV_TAG; releasing anyway (--allow-unchanged)"
    else refuse "nothing under android/ changed since $PREV_TAG (${PREV_SHA:0:12}), so there's no new app to release. Web changes reach the app without one. Override with --allow-unchanged."; fi
  else
    ok "android/ changed since $PREV_TAG"
  fi
else
  CHANGES="$(git log --format='- %s (%h)' -n 15 "$SHA" -- android/ ':(exclude)android/*.md' ':(exclude)android/**/*.md')"
  [[ $ALLOW_UNCHANGED == 1 ]] \
    || refuse "no previous android-v* release to compare with. For the first release, pass --allow-unchanged."
  info "first android release (no previous android-v* tag)"
fi

# Never reuse or move a tag: refuse if it exists, or a release (even a draft)
# already claims it.
[[ -z "$(git ls-remote --tags origin "refs/tags/$TAG")" ]] || refuse "tag $TAG already exists on GitHub; tags are never moved or reused. Bump package.json's version."
if gh release view "$TAG" -R "$REPO" >/dev/null 2>&1; then
  refuse "a release named $TAG already exists on $REPO (maybe a draft from a failed run: check, then delete it by hand)"
fi
ok "tag $TAG is unused"

if git merge-base --is-ancestor "$SHA" "origin/$BRANCH"; then
  ok "${SHA:0:12} is on origin/$BRANCH"
elif [[ $DRY_RUN == 1 ]]; then
  info "NOTE: ${SHA:0:12} is not on origin/$BRANCH; a real run would refuse"
else
  refuse "${SHA:0:12} is not on origin/$BRANCH. Releases are built from reviewed, merged code."
fi

# ── Build and sign on the host ────────────────────────────────
echo "build host: $HOST (~/$REMOTE_DIR)"
host_connect
free_kb=$(r "df -k /System/Volumes/Data 2>/dev/null || df -k ~" | awk 'NR==2 {print $4}')
[[ "$free_kb" =~ ^[0-9]+$ ]] || setup_fail "couldn't read free disk space on the host"
(( free_kb >= MIN_FREE_GB * 1024 * 1024 )) \
  || setup_fail "only $(( free_kb / 1024 / 1024 )) GB free on the host (need ${MIN_FREE_GB} GB)"
ok "$(( free_kb / 1024 / 1024 )) GB free on the host"

# A clean tree of exactly this commit (no local edits, no stale build output)
# in a directory no test harness touches.
info "copying android/ and package.json at ${SHA:0:12} to the host"
r "rm -rf ~/$REMOTE_DIR/src && mkdir -p ~/$REMOTE_DIR/src" || setup_fail "cannot reset ~/$REMOTE_DIR/src"
git archive --format=tar "$SHA" android package.json | "${SSH[@]}" "$HOST" "tar -xf - -C ~/$REMOTE_DIR/src" \
  || setup_fail "copying the source to the host failed"

tasks=(); for f in $(flavours); do tasks+=("assemble${f^}Release"); done
info "building ${tasks[*]} (a clean build takes a few minutes)"
r "cd ~/$REMOTE_DIR/src/android && [ -n \"\$TASKPAPR_KEYSTORE_PROPERTIES\" ] && ./gradlew --no-daemon -q ${tasks[*]} </dev/null > ../../build.log 2>&1" \
  || { r "tail -30 ~/$REMOTE_DIR/build.log" >&2 || true
       setup_fail "the build failed (or TASKPAPR_KEYSTORE_PROPERTIES isn't set on the host); log: ~/$REMOTE_DIR/build.log"; }
ok "built"

ASSETS=(); declare -A SUMS=()
for flavour in $(flavours); do
  asset="$(asset_for "$flavour" "$VERSION")"
  info "$asset"
  verify_apk "$REMOTE_DIR/src/android/app/build/outputs/apk/$flavour/release/app-$flavour-release.apk" \
    "$(pkg_for "$flavour")" "$VERSION"
  rsync -a -e "${SSH[*]}" "${HOST}:$REMOTE_DIR/src/android/app/build/outputs/apk/$flavour/release/app-$flavour-release.apk" \
    "$OUT_DIR/$asset" || setup_fail "copying $asset back failed"
  [[ "$(sha256_local "$OUT_DIR/$asset")" == "$APK_SHA256" ]] || refuse "$asset changed in transit from the host"
  ok "copied back; SHA-256 $APK_SHA256"
  ASSETS+=("$OUT_DIR/$asset"); SUMS[$asset]="$APK_SHA256"
done

# ── Release notes ─────────────────────────────────────────────
# Staging-only releases are prereleases: GitHub's "Latest" release (and
# Obtainium with prereleases off) stays the one with a prod APK.
PRERELEASE=1; [[ $PROD == 1 ]] && PRERELEASE=0
NOTES="$OUT_DIR/notes.md"
{
  echo "taskpapr's Android app, $VERSION, built from $SHA."
  echo
  for a in "${ASSETS[@]}"; do
    a="${a##*/}"; f="${a#taskpapr-}"; f="${f%%-*}"
    echo "- \`$a\`: $(pkg_for "$f"), opens $([[ $f == prod ]] && echo app.taskpapr.com || echo staging.taskpapr.com). SHA-256 \`${SUMS[$a]}\`"
  done
  echo
  echo "Signing certificate SHA-256: \`$EXPECTED_CERT\`"
  echo
  if [[ -n "$PREV_TAG" ]]; then echo "Changes under android/ since $PREV_TAG:"
  else echo "First release. Recent changes under android/:"; fi
  echo
  echo "${CHANGES:-- (none: released with --allow-unchanged)}"
  echo
  echo "Install and update with Obtainium: see android/README.md."
} > "$NOTES"
TITLE="Android $VERSION$([[ $PRERELEASE == 1 ]] && echo ' (staging)')"

echo
echo "Release plan:"
echo "  repo:       $REPO"
echo "  tag:        $TAG → $SHA (created on publish)"
echo "  title:      $TITLE"
echo "  prerelease: $([[ $PRERELEASE == 1 ]] && echo yes || echo no)"
for a in "${ASSETS[@]}"; do echo "  asset:      ${a##*/}"; done
echo "  notes:"; sed 's/^/    | /' "$NOTES"

if [[ $DRY_RUN == 1 ]]; then
  echo
  echo -e "${GREEN}dry run: built and verified; nothing published.${NC} APKs: $OUT_DIR"
  exit 0
fi

# ── Publish ───────────────────────────────────────────────────
# As a draft first: GitHub creates the tag only when the draft is published,
# so a failed upload leaves no tag behind.
info "creating draft release with assets"
pre=(); [[ $PRERELEASE == 1 ]] && pre=(--prerelease)
gh release create "$TAG" -R "$REPO" --draft "${pre[@]}" --target "$SHA" \
  --title "$TITLE" --notes-file "$NOTES" "${ASSETS[@]}" >/dev/null \
  || refuse "creating the draft failed; if a draft $TAG was left behind, delete it on GitHub before retrying"
gh release edit "$TAG" -R "$REPO" --draft=false >/dev/null || refuse "publishing the draft $TAG failed; publish or delete it on GitHub"
tag_sha="$(git ls-remote --tags origin "refs/tags/$TAG" | cut -f1)"
[[ "$tag_sha" == "$SHA" ]] || refuse "$TAG on GitHub points at '${tag_sha:-nothing}', not $SHA: investigate before anyone installs it"
URL="$(gh release view "$TAG" -R "$REPO" --json url -q .url)"
ok "published $URL"
r "rmdir ~/$REMOTE_DIR/.lock" && LOCKED=0
rm -rf "$OUT_DIR"

echo "verifying the published assets:"
"${BASH_SOURCE[0]}" --check "$TAG"
