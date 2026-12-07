# DSH release build in CI (Termux aarch64 container)

The phone builds a DSH release with `dsh-update.sh` in ~50 min and Android sometimes kills it for RAM.
This builds the **same release** on a GitHub `ubuntu-24.04-arm` runner inside `termux/termux-docker:aarch64`
(bionic, `process.platform === 'android'`, Termux packages), then ships a tarball the phone unpacks and boots.

## How it works

- `build-in-termux.sh [ref]` runs **inside** the container as its unprivileged user:
  Termux toolchain (nodejs-lts pinned to the phone's version, clang, cmake, make, python, git, ripgrep, zstd),
  a copy of the already checked-out source tree (`/ci/src`) at the phone's absolute path
  `/data/data/com.termux/files/home/workspace/docker/dsh/releases/<sha12>.ci`, then the phone's gates in order:
  android.patch → `pnpm install` (CFLAGS weak-symbol fix, `CI=true`, copy import) → node engine → android
  addons (flock `system.node`, `landlock-run`, node-addon-require-builtin from source, ripgrep stand-in,
  link-compat) → `pnpm run build` → compiled markers (android branches, sharp wasm encodes, rg runs) →
  linux-only branches vs baseline → flock + link-compat unit checks → vitest suites from `gate-suites.txt` →
  snapshot suite (**informative**: failures vs `snapshot-known-failures.txt` are reported in the manifest,
  never fail the build). Any other failure stops with `[ci] FAIL: ...` and no tarball.
- `run-local.sh <ref> <termux-inputs-dir> [src-dir]` runs that container on any docker host (the workflow uses
  it too, with its checkout of `ref` as `src-dir`; locally it shallow-clones `ref` from `UPSTREAM_REPO`).
  On x86_64 register qemu once: `docker run --privileged --rm tonistiigi/binfmt --install arm64`.
- `github/dsh-build.yml` is the workflow **template**; the Portal pushes it as `.github/workflows/dsh-build.yml`
  onto `dsh-ci`, the default branch of the owner's **fork** of deepseek-harness, next to `ci/` (these scripts) and
  `termux/` (the dsh-termux inputs). The fork's `master` (upstream's default branch) is a pure mirror (synced by the Portal); the
  workflow checks out `ref` from the same repo (default `master`, normally the synced full sha) and builds it: no
  upstream clone, `manifest.upstream_repo` = the fork's URL, `upstream_sha` = the checked-out commit.

## Output (`$WORK/out`, artifact `dsh-release`)

- `dsh-<sha12>.tar.zst`: one top-level entry `<sha12>.ci/` (unpack in `~/workspace/docker/dsh/releases/`),
  with `node_modules` and compiled `lib/`, no `.git`, no hard links (Android denies them).
  `link-compat.node` (the phone keeps it in `dsh-termux/build/`) is at `<sha12>.ci/.ci/link-compat.node`.
- `dsh-<sha12>.tar.zst.sha256`, `manifest.json` (schema 1: upstream repo/sha, patch sha256s, node, pnpm,
  clang, built_at, build_seconds, release_dir, landlock_probe, gates, run_url), `logs/` (artifact
  `dsh-build-logs`, also on failure).
- `landlock_probe` is the **build host's** kernel (recorded only); the phone re-probes before use.

## Delivery

After a green build: Tailscale (OAuth client, or auth key fallback), then
`ssh -p PORT -i key USER@HOST "receive <sha12> <tarball-sha256> <bytes>" < tarball` and
`ssh ... "receive-manifest <sha12>" < manifest.json`. The phone's forced command parses exactly that argv.

## Secrets and variables

| Name | Kind | Default | Use |
|---|---|---|---|
| `TS_OAUTH_CLIENT_ID`, `TS_OAUTH_SECRET` | secret | | Tailscale OAuth client (`auth_keys` scope) |
| `TS_AUTHKEY` | secret | | fallback when the OAuth secrets are empty |
| `TS_TAGS` | var | `tag:ci` | tags of the ephemeral runner node |
| `PHONE_SSH_KEY` | secret | | private key allowed by the phone's forced command |
| `PHONE_KNOWN_HOSTS` | secret or var | | known_hosts line(s); port 8022 needs the `[host]:8022 ...` form |
| `PHONE_HOST` | var | | phone's tailnet name or IP |
| `PHONE_PORT`, `PHONE_USER` | var | `8022`, `u` | ssh port / user |
| `RUNNER` | var | `ubuntu-24.04-arm` | runner label |
| `NODE_VERSION` | var | set by the Portal's Sync | the phone's node (e.g. `24.22.3`). Termux keeps only the newest deb: an older one comes from `termux/debs/nodejs-lts_<v>_aarch64.deb`, else from `NODE_DEB_URLS` (needs `NODE_SHA256`), else the build fails |
| `NODE_SHA256` | var | set by the Portal's Sync | sha256 of the phone's node binary; whatever node the build installs must match it byte for byte |
| `ALLOW_NODE_MISMATCH` | var | | `1`: build with the repo's node when `NODE_VERSION` is unavailable (recorded in the manifest) |
| `ACCEPT_LINUX_BRANCHES` | var | | `1`: new linux-only branches are recorded (`new:<n>`) instead of failing |
| `RUN_SNAPSHOT` | var | `1` | `0` skips the informative snapshot suite |

Inputs of the workflow: `ref` (default `master`), `deliver` (default true). Trigger: `workflow_dispatch` only.
The fork is public, so its logs are: the phone's host/port/user are masked in the first step, nothing runs
under `set -x`, and the ssh key / known_hosts exist only as umask-077 files removed by an `always()` step.

## Local run

```sh
docker run --privileged --rm tonistiigi/binfmt --install arm64      # x86_64 hosts, once per boot
WORK=/tmp/dsh-ci CACHE_DIR=/tmp/dsh-ci-cache NODE_VERSION=24.22.3 \
  ci/run-local.sh da0d9842537f4ce472691d53ad9467eaa5a0b0a8 /path/to/dsh-termux-inputs   # full sha, or [src-dir]
```

Under qemu (x86_64 host) the build is slow (~2 h) and has two emulation-only traps; pass
`SUITE_ARGS="--testTimeout=60000 --hookTimeout=60000"` (upstream's 5 s test timeouts fail under emulation;
`SNAPSHOT_ARGS` is the snapshot suite's own, whose config already allows 120 s) and
`ROLLDOWN_WORKER_THREADS=1 ROLLDOWN_MAX_BLOCKING_THREADS=2 RAYON_NUM_THREADS=1` (tsdown/rolldown deadlocked
in futex waits: once with 64 threads, once more with 4; =1 passed. If a bundler sits at 0 CPU, kill it and resume). `RESUME=1` with `TERMUX_IMAGE=<a docker commit of a failed build container>`
continues an interrupted local build at `pnpm run build` (incremental) instead of starting over.

Other knobs (env, passed into the container): `UPSTREAM_REPO` (local clone source + manifest), `RB_REPO`, `RB_REF` (node-addon-require-builtin source,
default upstream @ `a58d3599a2e5`, what the phone uses), `INSTALL_CONCURRENCY` (4), `DSH_GATE_CONCURRENCY` (2),
`TEST_WORKERS` (2), `ZSTD_LEVEL` (12), `TERMUX_IMAGE` (pinned digest).

## Private repo (mirror mode)

GitHub does not allow a private fork of a public repo. For private runs and logs, create an empty **private** repo
and enter it in the Portal (Upstream: `deepseek-ai/deepseek-harness`). The bridge sees it is not a fork and:
- seeds an empty repo with one placeholder commit (removed again once `dsh-ci` is the default branch);
- sets the secret `SYNC_TOKEN` (the Portal's token) and the vars `UPSTREAM_REPO` and `MIRROR_BRANCH`;
- on Build, reads upstream's head and dispatches that sha. The workflow's `mirror` job fetches upstream and
  fast-forwards `master` here (full history, never forced: a diverged mirror fails), cancels the runs that push
  started and disables upstream's workflows, then `build` checks out the sha from this repo.
Private repos get 2-vCPU arm runners and spend the plan's Actions minutes (Free: 2,000 a month); the build then
runs with concurrency 1, timeout 300 min.
