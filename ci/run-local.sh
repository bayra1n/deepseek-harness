#!/usr/bin/env bash
# Run the CI release build on a PC (or any docker host) in the Termux aarch64 container.
#
#   ci/run-local.sh <ref> <termux-inputs-dir> [src-dir]
#
# [src-dir]: an upstream checkout to build (CI passes its actions/checkout of <ref>); without it the upstream
# commit <ref> is cloned from $UPSTREAM_REPO into $WORK/src. The container gets the tree read-only at /ci/src.
# <termux-inputs-dir> holds what the phone keeps in ~/workspace/docker/dsh-termux: android.patch,
# require-builtin-android.patch, link-compat.{c,mjs}, gate-suites.txt, linux-branches.baseline,
# snapshot-known-failures.txt, tests/ (optional debs/nodejs-lts_<v>_aarch64.deb to pin node).
# Output: $WORK/out/{dsh-<sha12>.tar.zst,.sha256,manifest.json,logs/}. On an x86_64 host this needs qemu
# binfmt for aarch64 (once per boot): docker run --privileged --rm tonistiigi/binfmt --install arm64
# Env: WORK (default ./ci-work), CACHE_DIR (optional pnpm store kept between runs), TERMUX_IMAGE, and the
# build-in-termux.sh knobs (NODE_VERSION, RUN_SNAPSHOT, TEST_WORKERS, ...), passed through when set.
set -Eeuo pipefail
usage="usage: run-local.sh <ref> <termux-inputs-dir> [src-dir]"
REF=${1:?$usage}
INPUTS=$(readlink -f "${2:?$usage}")
SRC=${3:-}
UPSTREAM_REPO=${UPSTREAM_REPO:-https://github.com/deepseek-ai/deepseek-harness.git}
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(readlink -f "${WORK:-$PWD/ci-work}")
# termux-docker publishes per-arch tags; pinned by digest (aarch64 tag, 2026-12-06)
TERMUX_IMAGE=${TERMUX_IMAGE:-termux/termux-docker@sha256:cd3f166fad38077285a087a61564a1f69de87afab90312ee81033050a731f69a}

die() { printf '[ci] FAIL: %s\n' "$*" >&2; exit 1; }
[ -f "$INPUTS/android.patch" ] || die "$INPUTS has no android.patch"
if [ "$(uname -m)" != aarch64 ] && [ ! -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ]; then
  die "no qemu-aarch64 binfmt on this $(uname -m) host: docker run --privileged --rm tonistiigi/binfmt --install arm64"
fi

rm -rf "$WORK/in" "$WORK/out"; mkdir -p "$WORK/in/ci" "$WORK/out"
cp "$HERE"/*.sh "$WORK/in/ci/"; cp -r "$INPUTS" "$WORK/in/termux"
chmod -R a+rX "$WORK/in"; chmod 0777 "$WORK/out"   # the container user is uid 1000 ("system")

if [ -z "$SRC" ]; then   # local case: shallow clone of <ref> (branch, tag or full commit sha)
  SRC=$WORK/src; rm -rf "$SRC"; git init -q "$SRC"; git -C "$SRC" remote add origin "$UPSTREAM_REPO"
  git -C "$SRC" fetch -q --depth 1 origin "$REF" || die "cannot fetch $REF from $UPSTREAM_REPO (a commit needs its full sha)"
  git -C "$SRC" -c advice.detachedHead=false checkout -q FETCH_HEAD
fi
SRC=$(readlink -f "$SRC"); [ -e "$SRC/.git" ] || die "$SRC is not a git checkout"
chmod -R a+rX "$SRC"

envs=()
for v in RB_REPO RB_REF NODE_VERSION NODE_SHA256 NODE_DEB_URLS ALLOW_NODE_MISMATCH INSTALL_CONCURRENCY DSH_GATE_CONCURRENCY \
         TEST_WORKERS RUN_SNAPSHOT ACCEPT_LINUX_BRANCHES ZSTD_LEVEL RUN_URL RESUME SUITE_ARGS SNAPSHOT_ARGS \
         ROLLDOWN_WORKER_THREADS ROLLDOWN_MAX_BLOCKING_THREADS RAYON_NUM_THREADS; do
  [ -n "${!v+x}" ] && envs+=("$v=${!v}")
done
mounts=(-v "$WORK/in:/ci/in:ro" -v "$SRC:/ci/src:ro" -v "$WORK/out:/ci/out")
envs+=("UPSTREAM_REPO=$UPSTREAM_REPO")
if [ -n "${CACHE_DIR:-}" ]; then
  mkdir -p "$CACHE_DIR/pnpm-store"; chmod 0777 "$CACHE_DIR" "$CACHE_DIR/pnpm-store"
  mounts+=(-v "$(readlink -f "$CACHE_DIR"):/ci/cache"); envs+=(PNPM_STORE_DIR=/ci/cache/pnpm-store)
fi

# --privileged: termux-docker's aarch64 image needs it (personality()/seccomp), see its README.
# The entrypoint drops to the unprivileged user with a CLEAN env, so settings go through `env`.
echo "[ci] building $REF ($(git -C "$SRC" rev-parse HEAD)) in $TERMUX_IMAGE (work: $WORK)"
start=$(date +%s)
# /tmp: Android has one (shell:shell 0771: apps may enter, not list or write) and upstream tests use it as a cwd;
# the termux-docker image has none.
docker run --rm --privileged --platform linux/arm64 --name "dsh-ci-$$" --tmpfs /tmp:mode=0771,uid=2000,gid=2000 \
  "${mounts[@]}" "$TERMUX_IMAGE" \
  env CI_IN=/ci/in CI_SRC=/ci/src CI_OUT=/ci/out "${envs[@]}" bash /ci/in/ci/build-in-termux.sh /ci/src
echo "[ci] container build took $(( $(date +%s) - start )) s; output in $WORK/out"
