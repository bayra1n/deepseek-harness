#!/data/data/com.termux/files/usr/bin/bash
# Build a DeepSeek Harness (dsh) release for the Termux phone INSIDE a Termux aarch64 container
# (termux/termux-docker:aarch64): the same steps and gates as dsh-update.sh on the phone
# (patch, install, android addons, build, compiled markers, linux-only branches, unit, suites, snapshot),
# then a tarball the phone unpacks into ~/workspace/docker/dsh/releases/ and boots.
#
#   build-in-termux.sh [src-dir]      src-dir = the upstream tree, already checked out (default: $CI_SRC or /ci/src;
#                                     a git checkout, read-only is fine: it is copied to the release path)
#
# Runs as the container's unprivileged user. The release is built at the phone's absolute path
# ($HOME/workspace/docker/dsh/releases/<sha12>.ci) so absolute paths baked into node_modules match.
# Env (all optional):
#   CI_IN=/ci/in                  checkout holding ci/ and termux/ (read-only is fine)
#   CI_OUT=/ci/out                where the tarball, manifest.json, .sha256 and logs/ go (must be writable)
#   UPSTREAM_REPO                 where src-dir came from, recorded in manifest.json (no clone happens here)
#   RB_REPO, RB_REF               node-addon-require-builtin source (default: deepseek-ai upstream @ a58d3599a2e5)
#   NODE_VERSION=24.22.3          node the phone runs; '' = the Termux repo's nodejs-lts. A version the repo no longer
#                                 ships is taken from termux/debs/nodejs-lts_<v>_aarch64.deb, else from NODE_DEB_URLS
#   NODE_SHA256                   sha256 of the phone's node binary (the Portal sets it). Required for a NODE_DEB_URLS
#                                 download, and checked against whatever node got installed
#   NODE_DEB_URLS                 space-separated URL templates ({v} = NODE_VERSION) for a nodejs-lts deb the official
#                                 repo dropped (default: a Termux mirror that keeps old versions)
#   ALLOW_NODE_MISMATCH=1         build with the repo's nodejs-lts when NODE_VERSION cannot be installed (recorded)
#   INSTALL_CONCURRENCY=4         pnpm --child-concurrency
#   DSH_GATE_CONCURRENCY=2        parallel build steps (tsc may take several GB each)
#   TEST_WORKERS=2                vitest workers for the gate suites
#   SUITE_ARGS                    extra vitest args for the gate suites, e.g. "--testTimeout=60000 --hookTimeout=60000"
#                                 under qemu emulation (5 s test timeouts are tuned for native speed)
#   SNAPSHOT_ARGS                 the same for the snapshot suite (its config already allows 120 s per test)
#   RUN_SNAPSHOT=1                run the offline snapshot suite (informative: never fails the build)
#   ACCEPT_LINUX_BRANCHES=1       new linux-only code paths are recorded (gates.linux_branches = new:<n>), not fatal
#   ZSTD_LEVEL=12                 tarball compression level
#   RUN_URL                       link to this CI run, copied into manifest.json
#   PNPM_STORE_DIR                pnpm store (e.g. a cache mount); default the container's own
#   RESUME=1                      local iteration only: keep an existing release dir of the same commit that already
#                                 passed install + addons (e.g. in a `docker commit` snapshot) and continue at the build
#   ROLLDOWN_WORKER_THREADS, ROLLDOWN_MAX_BLOCKING_THREADS, RAYON_NUM_THREADS: inherited by the bundlers; under qemu-user
#                                 tsdown/rolldown deadlocked in futex waits (0 CPU) with 64 and with 4 threads; 1 passed
set -Eeuo pipefail

T0=$(date +%s)
SRC=${1:-${CI_SRC:-/ci/src}}
CI_IN=${CI_IN:-/ci/in}
CI_OUT=${CI_OUT:-/ci/out}
UPSTREAM_REPO=${UPSTREAM_REPO:-}
RB_REPO=${RB_REPO:-https://github.com/deepseek-ai/dsh-node-addon-require-builtin.git}
RB_REF=${RB_REF:-a58d3599a2e551d7d706d1ff796c9fd4bbaff63c}
NODE_VERSION=${NODE_VERSION-24.22.3}
INSTALL_CONCURRENCY=${INSTALL_CONCURRENCY:-4}
export DSH_GATE_CONCURRENCY=${DSH_GATE_CONCURRENCY:-2}
TEST_WORKERS=${TEST_WORKERS:-2}
RUN_SNAPSHOT=${RUN_SNAPSHOT:-1}
ZSTD_LEVEL=${ZSTD_LEVEL:-12}
RUN_URL=${RUN_URL:-}
NODE_SHA256=${NODE_SHA256:-}
# quoted: an unquoted {v} would close the ${...} early (the URL became nodejs-lts_{v_aarch64.deb}, a 404)
NODE_DEB_URLS=${NODE_DEB_URLS:-"https://termux.librehat.com/apt/termux-main/pool/main/n/nodejs-lts/nodejs-lts_{v}_aarch64.deb"}

export PREFIX=${PREFIX:-/data/data/com.termux/files/usr} HOME=${HOME:-/data/data/com.termux/files/home}
export PATH="$HOME/.local/bin:$PREFIX/bin:$PATH" TMPDIR="$PREFIX/tmp" COREPACK_ENABLE_DOWNLOAD_PROMPT=0
export DEBIAN_FRONTEND=noninteractive
# The Termux app preloads termux-exec (the phone has LD_PRELOAD set): it maps `#!/usr/bin/env` shebangs into $PREFIX.
# The container's entrypoint starts with a clean env, and without it every such script (pnpm's node-gyp-bin, ...)
# fails with "not found": there is no /usr in the container.
[ -f "$PREFIX/lib/libtermux-exec-ld-preload.so" ] && export LD_PRELOAD=$PREFIX/lib/libtermux-exec-ld-preload.so
DOCKER=$HOME/workspace/docker
RELEASES=$DOCKER/dsh/releases
TERMUX=$DOCKER/dsh-termux                     # same layout as the phone: inputs + build/link-compat.node
RB=$DOCKER/dsh-node-addon-require-builtin
LOGS=$CI_OUT/logs
export DSH_ENTRY=apps/cli/lib/bin.js

say() { printf '\n[ci] %s\n' "$*"; }
die() { printf '\n[ci] FAIL: %s\n' "$*" >&2; exit 1; }
trap 'rc=$?; printf "[ci] FAIL: line %s exited %s: %s\n" "$LINENO" "$rc" "$BASH_COMMAND" >&2' ERR

declare -A G=([markers]=pending [linux_branches]=pending [unit]=pending [suites]=pending [snapshot]=skipped)
LANDLOCK=skipped

[ "$(uname -m)" = aarch64 ] || die "not an aarch64 container ($(uname -m))"
[ -d "$CI_IN/termux" ] || die "inputs missing: $CI_IN/termux (android.patch, link-compat.*, gate files, tests/)"
for f in android.patch require-builtin-android.patch link-compat.c link-compat.mjs gate-suites.txt \
         linux-branches.baseline snapshot-known-failures.txt tests/flock-check.mjs tests/link-check.mjs; do
  [ -f "$CI_IN/termux/$f" ] || die "input missing: termux/$f"
done
mkdir -p "$CI_OUT" "$LOGS" 2>/dev/null; touch "$CI_OUT/.w" 2>/dev/null && rm -f "$CI_OUT/.w" || die "$CI_OUT is not writable by $(id -un)"

# --- toolchain -----------------------------------------------------------------------------
say "1/10 toolchain (Termux packages)"
apt-get update -q >/dev/null || apt-get update
# what the phone has for the build: koffi (cmake), node-pty (node-gyp: python, make), addons (clang).
# npm: pnpm runs node-gyp from npm's bundled node-gyp-bin (there is no node-gyp on PATH, on the phone either).
PKGS="npm clang lld cmake make pkg-config python git ripgrep zstd patch tar procps coreutils findutils curl"
NODE_PKG=nodejs-lts
fetch_node_deb() {   # NODE_DEB_URLS, first that downloads; the binary itself is checked against NODE_SHA256 after install
  local t u
  for t in $NODE_DEB_URLS; do
    u=${t//\{v\}/$NODE_VERSION}
    if curl -fsSL --retry 2 --max-time 300 -o "$1" "$u"; then echo "node: the Termux repo ships nodejs-lts $cand; using $NODE_VERSION from $u (verified after install)"; return 0; fi
  done
  rm -f "$1"; return 1
}
if [ -n "$NODE_VERSION" ]; then
  cand=$(apt-cache policy nodejs-lts | awk '/Candidate:/ {print $2}')
  deb=$CI_IN/termux/debs/nodejs-lts_${NODE_VERSION}_aarch64.deb
  if [ "$cand" = "$NODE_VERSION" ]; then NODE_PKG="nodejs-lts=$NODE_VERSION"
  elif [ -f "$deb" ]; then cp "$deb" "$TMPDIR/"; NODE_PKG="$TMPDIR/$(basename "$deb")"
       echo "node: the Termux repo ships nodejs-lts $cand; installing the vendored $NODE_VERSION"
  elif [ -n "$NODE_SHA256" ] && fetch_node_deb "$TMPDIR/nodejs-lts_${NODE_VERSION}_aarch64.deb"; then
       NODE_PKG="$TMPDIR/nodejs-lts_${NODE_VERSION}_aarch64.deb"
  elif [ "${ALLOW_NODE_MISMATCH:-}" = 1 ]; then echo "node: WARNING $NODE_VERSION unavailable (repo: $cand); building with $cand (ALLOW_NODE_MISMATCH=1)"
  else die "node $NODE_VERSION (the phone's) is not in the Termux repo any more (it ships $cand) and neither termux/debs/$(basename "$deb") nor NODE_DEB_URLS (with NODE_SHA256) gave it. Sync again in the Portal (it ships the phone's own deb in termux/debs/; see its \"node deb:\" line), upgrade nodejs-lts on the phone, or set ALLOW_NODE_MISMATCH=1"
  fi
fi
# shellcheck disable=SC2086
apt-get install -y -q -o Dpkg::Options::=--force-confnew "$NODE_PKG" $PKGS >"$LOGS/apt.log" 2>&1 \
  || { tail -20 "$LOGS/apt.log"; die "Termux packages did not install"; }
command -v corepack >/dev/null || npm install -g corepack@0.36.0 >/dev/null || die "corepack unavailable"
mkdir -p "$HOME/.local/bin"
corepack enable --install-directory "$HOME/.local/bin" pnpm
NODE_V=$(node -v)
CLANG_V=$(clang --version | sed -n 1p | sed -E 's/.*version ([0-9.]+).*/\1/')
echo "node $NODE_V ($(node -p process.platform)/$(node -p process.arch)), npm $(npm -v), clang $CLANG_V, $(git --version), $(rg --version | sed -n 1p), $(python3 --version)"
if [ -n "$NODE_VERSION" ] && [ "$NODE_V" != "v$NODE_VERSION" ] && [ "${ALLOW_NODE_MISMATCH:-}" != 1 ]; then
  die "node is $NODE_V, expected v$NODE_VERSION"
fi
if [ -n "$NODE_SHA256" ] && [ "$NODE_V" = "v$NODE_VERSION" ]; then
  got=$(sha256sum "$(readlink -f "$(command -v node)")" | cut -d' ' -f1)
  [ "$got" = "$NODE_SHA256" ] || die "node $NODE_V here is not the phone's binary (sha256 ${got:0:12}, phone ${NODE_SHA256:0:12})"
  echo "node: binary identical to the phone's (sha256 ${got:0:12})"
fi
[ "$(node -p process.platform)" = android ] || die "node does not report platform android"

# --- inputs at the phone's paths -------------------------------------------------------------
rm -rf "$TERMUX"; mkdir -p "$TERMUX/build"
cp -r "$CI_IN/termux/." "$TERMUX/"; rm -rf "$TERMUX/debs"
PATCH=$TERMUX/android.patch
PATCH_SHA=$(sha256sum "$PATCH" | cut -d' ' -f1)
RBPATCH_SHA=$(sha256sum "$TERMUX/require-builtin-android.patch" | cut -d' ' -f1)

# --- source tree -> release path ----------------------------------------------------------
say "2/10 source tree $SRC"
[ -d "$SRC/.git" ] || [ -f "$SRC/.git" ] || die "$SRC is not a git checkout of the upstream tree"
git config --global --add safe.directory '*'      # the checkout belongs to the runner's uid, not ours
SHA=$(git -C "$SRC" rev-parse HEAD) || die "cannot read the commit of $SRC"
[ -z "$(git -C "$SRC" status --porcelain --untracked-files=no)" ] || die "$SRC has local changes: build a clean upstream commit"
SHORT=${SHA:0:12}
REL=$SHORT.ci
DIR=$RELEASES/$REL
mkdir -p "$RELEASES"
RESUMED=0
if [ "${RESUME:-}" = 1 ] && [ -f "$DIR/.ci/link-compat.node" ] && [ "$(git -C "$DIR" rev-parse HEAD 2>/dev/null)" = "$SHA" ]; then
  RESUMED=1; echo "resume: keeping $DIR (patched, installed, addons built); continuing at the build"
else
  rm -rf "$DIR"; cp -a "$SRC" "$DIR"
fi
echo "upstream: $SHA ($(git -C "$DIR" log -1 --format='%cd %s' --date=short))${UPSTREAM_REPO:+ from $UPSTREAM_REPO}"
echo "release dir: $DIR"

# --- gates (mirrors dsh-update.sh) ----------------------------------------------------------
PNPM_V=$(cd "$DIR" && pnpm -v)
if [ "$RESUMED" = 1 ]; then
  cp "$DIR/.ci/link-compat.node" "$TERMUX/build/link-compat.node"
  L=$DIR/native/system/packages/entry/prebuilds/android-arm64/landlock-run
  if [ -x "$L" ]; then if "$L" --probe >"$LOGS/landlock-probe.log" 2>&1; then LANDLOCK=ok; else LANDLOCK=fail; fi; fi
else
say "3/10 android patch"
if git -C "$DIR" apply --check "$PATCH" 2>/dev/null; then git -C "$DIR" apply "$PATCH"; echo "patch: applied"
elif git -C "$DIR" apply -R --check "$PATCH" 2>/dev/null; then echo "patch: already present upstream (nothing to apply)"
else git -C "$DIR" apply --check -v "$PATCH" 2>&1 | tail -15 || true
     die "android.patch no longer applies to $SHORT: re-port it"
fi

say "4/10 install (pnpm $PNPM_V)"
(cd "$DIR"
  # koffi: bionic declares statx() only for API>=30; Termux clang targets 24.
  export CFLAGS=-D__ANDROID_UNAVAILABLE_SYMBOLS_ARE_WEAK__ CXXFLAGS=-D__ANDROID_UNAVAILABLE_SYMBOLS_ARE_WEAK__
  # CI=true: skip lefthook. copy: the phone cannot hard-link, so the release must not depend on store links.
  CI=true pnpm install --frozen-lockfile --child-concurrency="$INSTALL_CONCURRENCY" --reporter=append-only \
    --package-import-method=copy ${PNPM_STORE_DIR:+--store-dir="$PNPM_STORE_DIR"} >"$LOGS/install.log" 2>&1 ) \
  || { grep -v '^Progress' "$LOGS/install.log" | tail -30; die "pnpm install failed (logs/install.log)"; }
grep -v '^Progress' "$LOGS/install.log" | tail -5

(cd "$DIR" && node -e '
  const range = require("./package.json").engines?.node
  if (!range) { console.log("engine: none declared"); process.exit(0) }
  const semver = require(require.resolve("semver", { paths: [process.cwd() + "/node_modules/.pnpm/node_modules"] }))
  const ok = semver.satisfies(process.versions.node, range)
  console.log(`engine: node ${process.versions.node} vs ${range} -> ${ok ? "ok" : "MISMATCH"}`)
  process.exit(ok ? 0 : 1)') || die "node engine check failed"

say "5/10 android addons"
E=$DIR/native/system/packages/entry
if grep -q "platform === 'android'" "$E/src/flock.ts"; then
  mkdir -p "$E/prebuilds/android-arm64"
  clang -std=c11 -O2 -Wall -Wextra -Werror -fPIC -fvisibility=hidden -DNAPI_VERSION=8 \
    -I "$PREFIX/include/node" -shared -o "$E/prebuilds/android-arm64/system.node" "$E/src/flock.c"
fi
if grep -q "platform === 'android'" "$E/src/index.ts"; then
  mkdir -p "$E/prebuilds/android-arm64"
  clang -std=c11 -Os -Wall -Wextra -Werror -o "$E/prebuilds/android-arm64/landlock-run" "$E/src/main.c"
  # the probe tests THIS (build host) kernel; the phone re-probes. Recorded, never fatal here.
  if "$E/prebuilds/android-arm64/landlock-run" --probe >"$LOGS/landlock-probe.log" 2>&1; then LANDLOCK=ok; else LANDLOCK=fail; fi
  echo "landlock-run --probe on the build host: $LANDLOCK ($(tr '\n' ' ' < "$LOGS/landlock-probe.log" | cut -c1-200))"
fi
# node-addon-require-builtin: no android prebuild; built from source with the 1-line build-script patch
rm -rf "$RB"
git clone -q "$RB_REPO" "$RB" && git -C "$RB" -c advice.detachedHead=false checkout -q "$RB_REF" || die "cannot get $RB_REPO @ $RB_REF"
(cd "$RB" && { git apply -R --check "$TERMUX/require-builtin-android.patch" 2>/dev/null || git apply "$TERMUX/require-builtin-android.patch"; }) \
  || die "require-builtin-android.patch does not apply to $RB_REF"
(cd "$RB" && ELECTRON_SKIP_BINARY_DOWNLOAD=1 CI=true pnpm install --frozen-lockfile --ignore-scripts --reporter=append-only \
   ${PNPM_STORE_DIR:+--store-dir="$PNPM_STORE_DIR"} >"$LOGS/require-builtin-install.log" 2>&1 \
  && NARB_PRODUCT=require-builtin NARB_BACKEND=napi pnpm build:native >>"$LOGS/require-builtin-install.log" 2>&1) \
  || { tail -20 "$LOGS/require-builtin-install.log"; die "node-addon-require-builtin did not build"; }
RBN=$RB/packages/require-builtin/entry/build/napi/napi-v9-android-arm64/require_builtin.node
[ -f "$RBN" ] || die "require_builtin.node not at the expected path ($RBN)"
n=0
for pkg in "$DIR"/node_modules/.pnpm/node-addon-require-builtin@*/node_modules/node-addon-require-builtin; do
  [ -d "$pkg" ] || continue
  mkdir -p "$pkg/build/napi/napi-v9-android-arm64"; cp "$RBN" "$pkg/build/napi/napi-v9-android-arm64/"; n=$((n + 1))
done
[ "$n" -gt 0 ] || die "node-addon-require-builtin not found in node_modules (upstream changed its native deps: review)"
# ripgrep stand-in: @vscode/ripgrep-android-arm64 does not exist; bin/rg -> Termux rg (same path on the phone)
rgn=0
for pkg in "$DIR"/node_modules/.pnpm/@vscode+ripgrep@*/node_modules/@vscode/ripgrep; do
  [ -d "$pkg" ] || continue
  rgdir=$(dirname "$pkg")/ripgrep-android-arm64; mkdir -p "$rgdir/bin"
  printf '{ "name": "@vscode/ripgrep-android-arm64", "version": "0.0.0-termux", "private": true }\n' > "$rgdir/package.json"
  ln -sfn "$PREFIX/bin/rg" "$rgdir/bin/rg"; rgn=$((rgn + 1))
done
# link-compat: shared by all releases on the phone (dsh-termux/build/); shipped in the tarball at .ci/
clang -std=c11 -O2 -Wall -Wextra -Werror -fPIC -fvisibility=hidden -DNAPI_VERSION=8 \
  -I "$PREFIX/include/node" -shared -o "$TERMUX/build/link-compat.node" "$TERMUX/link-compat.c"
mkdir -p "$DIR/.ci"; cp "$TERMUX/build/link-compat.node" "$DIR/.ci/link-compat.node"
echo "addons: flock + landlock-run + require-builtin ($n) + ripgrep shim ($rgn) + link-compat built"

fi   # RESUMED

say "6/10 build"
(cd "$DIR" && pnpm run build >"$LOGS/build.log" 2>&1) || { tail -40 "$LOGS/build.log"; die "pnpm run build failed (logs/build.log)"; }
tail -5 "$LOGS/build.log"

say "7/10 compiled markers"
grep -q "android" "$DIR/native/system/packages/entry/lib/flock.js" || die "compiled flock.js lacks the android branch"
[ -f "$DIR/$DSH_ENTRY" ] || die "compiled CLI entry $DSH_ENTRY missing"
grep -lq "platform === \"android\"\|platform === 'android'" "$DIR"/packages/subprocess/subprocess-local/lib/*.js \
  || die "compiled subprocess-local lacks the android process-inspector branch"
grep -q "android" "$DIR/native/system/packages/entry/lib/index.js" || die "compiled launcher lacks the android path"
grep -lq "android" "$DIR"/packages/sandbox/sandbox-local/lib/*.js || die "compiled sandbox-local lacks the android chain"
sharp_user=$(grep -l '"sharp"' "$DIR"/packages/*/*/package.json | sed -n 1p || true)
[ -n "$sharp_user" ] || die "no workspace package depends on sharp any more: review image handling"
(cd "$(dirname "$sharp_user")" && node -e '
   const sharp = require("sharp")
   sharp({ create: { width: 2, height: 2, channels: 3, background: "#f00" } }).png().toBuffer()
     .then(b => console.log(`images: sharp ${sharp.versions?.sharp ?? ""} encodes (${b.length} B png)`))
     .catch(e => { console.error(e.message); process.exit(1) })') || die "sharp (image processing) does not load on android"
search_pkg=$(grep -l '"@vscode/ripgrep"' "$DIR"/packages/*/*/package.json | sed -n 1p || true)
if [ -n "$search_pkg" ]; then
  (cd "$(dirname "$search_pkg")" && node --input-type=module -e '
     const { rgPath } = await import("@vscode/ripgrep")
     const { execFileSync } = await import("node:child_process")
     console.log("search: " + execFileSync(rgPath, ["--version"]).toString().split("\n")[0])') \
    || die "ripgrep (glob/grep tools) does not resolve or run on android"
fi
G[markers]=ok; echo "markers: android branches present in compiled lib/"

say "8/10 linux-only branches"
linux_branches() {
  (cd "$1" && grep -rnE "(platform|process\.platform)\s*(===|!==)\s*'linux'|case 'linux'" \
      --include=*.ts packages apps/cli vendor native/system/packages/entry/src 2>/dev/null \
    | grep -v "/tests/\|\.spec\.\|\.test\.\|/test-support/\|/scripts/\|/experimental/\|webworker" \
    | sed -E 's/^([^:]+):[0-9]+:\s*/\1\t/' | LC_ALL=C sort -u)
}
linux_branches "$DIR" > "$LOGS/linux-branches.now"
new=$(LC_ALL=C comm -13 "$TERMUX/linux-branches.baseline" "$LOGS/linux-branches.now" || true)
if [ -z "$new" ]; then G[linux_branches]=ok; echo "linux-only branches: no new ones"
else
  printf '%s\n' "$new" | sed 's/^/  NEW  /'
  cnt=$(printf '%s\n' "$new" | wc -l)
  [ "${ACCEPT_LINUX_BRANCHES:-}" = 1 ] || die "upstream added $cnt linux-only code paths (above) that android will skip: review, extend android.patch, or rerun with ACCEPT_LINUX_BRANCHES=1 (logs/linux-branches.now is the new baseline)"
  G[linux_branches]="new:$cnt"; echo "linux-only branches: $cnt new, accepted (ACCEPT_LINUX_BRANCHES=1)"
fi

say "9/10 unit + upstream suites"
node "$TERMUX/tests/flock-check.mjs" "$DIR/native/system/packages/entry/lib/flock.js" || die "flock unit check failed"
node --import "$TERMUX/link-compat.mjs" "$TERMUX/tests/link-check.mjs" || die "link-compat unit check failed"
G[unit]=ok
suites=$(grep -v '^\s*#' "$TERMUX/gate-suites.txt" | xargs)
log=$LOGS/gate-suites.log
# shellcheck disable=SC2086
(cd "$DIR" && NODE_OPTIONS="--import $TERMUX/link-compat.mjs" \
   pnpm exec vitest run --maxWorkers="$TEST_WORKERS" ${SUITE_ARGS:-} $suites 2>&1 | sed 's/\x1b\[[0-9;]*m//g' > "$log") \
  || { grep -E "^ FAIL |^ *(Test Files|Tests) " "$log" | sed -n 1,30p || true; die "upstream test suites failed on android (logs/gate-suites.log)"; }
grep -E "^ *(Test Files|Tests) " "$log"
G[suites]=$(grep -E "^ *Tests " "$log" | tail -1 | sed -E 's/^ +//; s/ +/ /g')

if [ "$RUN_SNAPSHOT" = 1 ]; then
  log=$LOGS/gate-snapshot.log
  (cd "$DIR" && NODE_OPTIONS="--import $TERMUX/link-compat.mjs" DSH_SNAPSHOT_SKIP_WEB_ADAPTERS=1 \
     DSH_SNAPSHOT_MAX_CONCURRENCY=1 DSH_SNAPSHOT_MAX_WORKERS=1 \
     pnpm exec vitest run --config vitest.snapshot.config.ts ${SNAPSHOT_ARGS:-} 2>&1 | sed 's/\x1b\[[0-9;]*m//g' > "$log") || true
  if grep -qE "^ *Tests " "$log"; then
    grep -E "^ *(Test Files|Tests) " "$log"
    now=$(grep -E "^ FAIL " "$log" | sed -E 's/^ FAIL +//; s/ +[0-9]+ms$//' | sed '/^$/d' | LC_ALL=C sort -u || true)
    known=$(sed '/^$/d' "$TERMUX/snapshot-known-failures.txt" | LC_ALL=C sort -u)
    snew=$(LC_ALL=C comm -13 <(printf '%s\n' "$known") <(printf '%s\n' "$now") | sed '/^$/d' || true)
    sfixed=$(LC_ALL=C comm -23 <(printf '%s\n' "$known") <(printf '%s\n' "$now") | sed '/^$/d' | wc -l)
    [ -n "$snew" ] && printf '%s\n' "$snew" | sed 's/^/  NEW FAIL (informative)  /'
    printf '%s\n' "$now" | sed '/^$/d' > "$LOGS/snapshot-failures.now"
    G[snapshot]="$(grep -E "^ *Tests " "$log" | tail -1 | sed -E 's/^ +//; s/ +/ /g'); new vs known: $(printf '%s' "$snew" | sed '/^$/d' | wc -l); known now passing: $sfixed"
  else
    tail -15 "$log"; G[snapshot]="did not run (logs/gate-snapshot.log)"
  fi
  echo "snapshot (informative): ${G[snapshot]}"
fi

# --- package -------------------------------------------------------------------------------
say "10/10 package"
OUTNAME=dsh-$SHORT.tar.zst
# No .git (a worktree link on the phone; useless here), no caches. --hard-dereference: Android denies hard links.
tar -C "$RELEASES" --hard-dereference --exclude="$REL/.git" \
    --exclude="$REL/node_modules/.cache" --exclude="$REL/node_modules/.vite" --exclude="$REL/.turbo" \
    --exclude="$REL/.vitest" --exclude="$REL/coverage" --exclude='*.tsbuildinfo.tmp*' \
    -cf - "$REL" | zstd -q -T0 -"$ZSTD_LEVEL" -o "$CI_OUT/$OUTNAME" -f
(cd "$CI_OUT" && sha256sum "$OUTNAME" > "$OUTNAME.sha256")
TAR_SHA=$(cut -d' ' -f1 "$CI_OUT/$OUTNAME.sha256")
BYTES=$(stat -c %s "$CI_OUT/$OUTNAME")
T1=$(date +%s)
export M_REPO="$UPSTREAM_REPO" M_SHA="$SHA" M_PSHA="$PATCH_SHA" M_RBSHA="$RBPATCH_SHA" M_NODE="$NODE_V" M_PNPM="$PNPM_V" \
  M_CLANG="$CLANG_V" M_SECS="$((T1 - T0))" M_REL="$REL" M_LL="$LANDLOCK" M_RUN="$RUN_URL" M_GM="${G[markers]}" \
  M_GL="${G[linux_branches]}" M_GU="${G[unit]}" M_GS="${G[suites]}" M_GSN="${G[snapshot]}"
node -e '
  const e = process.env
  const m = { schema: 1, upstream_repo: e.M_REPO, upstream_sha: e.M_SHA, android_patch_sha256: e.M_PSHA,
    require_builtin_patch_sha256: e.M_RBSHA, node: e.M_NODE, pnpm: e.M_PNPM, clang: e.M_CLANG,
    built_at: new Date().toISOString().replace(/\.\d{3}Z$/, "Z"), build_seconds: Number(e.M_SECS), release_dir: e.M_REL,
    landlock_probe: e.M_LL,
    gates: { markers: e.M_GM, linux_branches: e.M_GL, unit: e.M_GU, suites: e.M_GS, snapshot: e.M_GSN },
    run_url: e.M_RUN }
  process.stdout.write(JSON.stringify(m, null, 2) + "\n")' > "$CI_OUT/manifest.json"
trap - ERR
say "OK: $OUTNAME ($((BYTES / 1048576)) MiB, sha256 $TAR_SHA) in $((T1 - T0)) s"
cat "$CI_OUT/manifest.json"
