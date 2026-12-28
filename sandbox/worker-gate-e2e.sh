#!/usr/bin/env bash
# Worker gate E2E (KIP-35 Phase 1): the standalone Worker's full Actor
# lifecycle against a real gVisor — the test the fake-runsc unit tests
# cannot provide (they prove the runsc command surface; this proves
# gVisor itself obeys it).
#
# Runs the core service binary (zig-out/bin/k8e-sandbox-<arch>) as a local
# daemon and drives it through the same sequence the production paths
# use:
#
#   0. host prerequisites: arch-matched runsc (GitHub release tarball),
#      cgroup v2 without internal processes (Spike A's dance), the
#      staged sandbox image
#   1. POST /v1/images               — stage the sandbox image (atomic)
#   2. POST /v1/workers + warm pool  — warm Actors with real sandboxes
#   3. POST /v1/warm-pool/claim      — claim one (no cold start: the
#      sandbox was already running)
#   4. POST /v1/actors/<id>/sleep    — runsc checkpoint (Spike C)
#   5. POST /v1/actors/<id>/wake     — runsc restore -detach
#   6. exec through the workbench proxy (/w/<id>/...) — the in-sandbox
#      workbench answers on :8796 with a 2xx and a body
#   7. GET  /v1/reconcile            — an empty drift report
#   8. DELETE /v1/actors/<id>        — runsc kill + delete + file cleanup
#
# Usage (Linux host, root or a user namespace with cgroup v2 delegation):
#   sandbox/worker-gate-e2e.sh [CORE_BIN]
#   CORE_BIN defaults to zig-out/bin/k8e-sandbox-<triple> (the `zig build
#   sandboxcore` output; see build.zig).
# Env: GV_VERSION (gVisor release tag), RUNSC_BIN, WORKDIR.
#   CORE_PORT is fixed at 7024: the core binds the compile-time constant
#   (sandboxcore/src/config.zig), so other values are rejected, not
#   silently ignored.
#   GATE_ALLOW_STATE_RESET=1 declares the host disposable and lets the
#   gate retire the registered containers and reset /var/lib/k8e-sandbox
#   (a Worker's real state — the gate refuses to touch it otherwise).
#
# Findings are recorded in docs/kip-35-sandbox-core-service-workbench.md.

set -euo pipefail

GV_VERSION="${GV_VERSION:-release-20261214.0}"
RUNSC_BIN="${RUNSC_BIN:-/usr/local/bin/runsc}"
WORKDIR_WAS_SET=0
[ -n "${WORKDIR:-}" ] && WORKDIR_WAS_SET=1
WORKDIR="${WORKDIR:-/tmp/k8e-worker-gate}"
CORE_PORT="${CORE_PORT:-7024}"

if [ "$CORE_PORT" != "7024" ]; then
  echo "CORE_PORT is fixed at 7024 (compile-time constant in sandboxcore/src/config.zig);" >&2
  echo "refusing CORE_PORT=$CORE_PORT rather than silently testing the wrong port" >&2
  exit 1
fi

ARCH="$(uname -m)"
case "$ARCH" in
  x86_64|amd64) CORE_ARCH="k8e-sandbox-x86_64-linux-musl"; GV_ARCH="x86_64" ;;
  aarch64|arm64) CORE_ARCH="k8e-sandbox-aarch64-linux-musl"; GV_ARCH="aarch64" ;;
  *) echo "unsupported arch: $ARCH" >&2; exit 1 ;;
esac

# Absolute before use: the gate cds into WORKDIR below, and a relative
# WORKDIR must keep resolving from the caller's directory.
case "$WORKDIR" in /*) ;; *) WORKDIR="$PWD/$WORKDIR" ;; esac

# The gVisor runtime is a Linux facility: the gate refuses to run on a
# non-Linux host rather than producing a false pass (the binaries cross-
# compile everywhere; runsc only executes on Linux).
if [ "$(uname -s)" != "Linux" ]; then
  echo "worker gate requires a Linux host (uname -s=$(uname -s)); the" >&2
  echo "binaries cross-compile everywhere but runsc only executes on Linux." >&2
  exit 1
fi
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CORE_BIN="${1:-$REPO_ROOT/zig-out/bin/k8e-sandbox-$CORE_ARCH}"
[ -x "$CORE_BIN" ] || { echo "core binary missing: $CORE_BIN (zig build sandboxcore)" >&2; exit 1; }
CORE_BIN="$(readlink -f "$CORE_BIN")"
SANDBOXD_BIN="$REPO_ROOT/zig-out/bin/sandboxd-$CORE_ARCH"

echo "== Worker gate E2E: arch=$ARCH core=$CORE_BIN runsc=$RUNSC_BIN"

# Teardown runs on every exit path: delete this run's Actors while the
# core can still runsc kill+delete them, then stop the core, then remove
# any temporary download dir. Every step tolerates failure — the gate is
# already failing or has already passed.
GV_TMP=""
CORE_PID=""
CORE_UP=""
WORKDIR_IS_TEMP=""
# Set once the gate has taken ownership of the state dir (after the
# reset): only then may the exit path retire containers from the
# registry — a gate that never started must not touch a real Worker's
# state.
GATE_OWNS_STATE=""
# Retire every container the persisted registry knows about. The core's
# own delete path is preferred (it confirms the container is gone before
# removing the record); this is the recovery path for a core that died
# first, and it must run BEFORE any file reset can orphan the containers.
retire_from_state() {
  [ -n "$GATE_OWNS_STATE" ] || return 0
  local state="/var/lib/k8e-sandbox/state.json"
  [ -f "$state" ] || return 0
  local ids id
  ids="$(grep -o '"id":"[^"]*"' "$state" | cut -d'"' -f4 || true)"
  for id in $ids; do
    # runsc's delete FlagSet defines only --force (no -f short form).
    "$RUNSC_BIN" delete --force "$id" >/dev/null 2>&1 || true
  done
}
cleanup() {
  if [ -n "$CORE_UP" ] && [ -n "$CORE_PID" ] && kill -0 "$CORE_PID" 2>/dev/null; then
    local ids id
    ids="$(curl -fsS -m 5 "http://127.0.0.1:${CORE_PORT}/v1/actors" 2>/dev/null \
      | grep -o '"id":"[^"]*"' | cut -d'"' -f4 || true)"
    for id in $ids; do
      curl -fsS -m 5 -X DELETE "http://127.0.0.1:${CORE_PORT}/v1/actors/$id" >/dev/null 2>&1 || true
    done
  fi
  retire_from_state
  [ -n "$CORE_PID" ] && kill "$CORE_PID" 2>/dev/null || true
  [ -n "$GV_TMP" ] && rm -rf "$GV_TMP" 2>/dev/null || true
  [ -n "$WORKDIR_IS_TEMP" ] && rm -rf "$WORKDIR" 2>/dev/null || true
}
trap cleanup EXIT

# ── 0. prerequisites ─────────────────────────────────────────────────────

command -v "$RUNSC_BIN" >/dev/null 2>&1 || {
  echo "runsc not at $RUNSC_BIN; installing from the gVisor release tarball"
  TARBALL="gvisor-${GV_ARCH}.tar.zstd"
  # A private directory for the download and extraction: a predictable
  # /tmp path lets another local user pre-plant an archive (or a symlink)
  # that this root-run script would then execute.
  GV_TMP="$(mktemp -d)"
  # --proto '=https' pins every redirect to https: the archive is
  # extracted and its binaries run as root, so a downgraded hop is not
  # acceptable (SonarCloud shell:S6506).
  curl -fsSL --proto '=https' "https://github.com/gvisor/gvisor/releases/download/${GV_VERSION}/${TARBALL}" -o "${GV_TMP}/${TARBALL}"
  zstd -d -f "${GV_TMP}/${TARBALL}"
  tar -xf "${GV_TMP}/gvisor-${GV_ARCH}.tar" -C "$GV_TMP" runsc containerd-shim-runsc-v1 gvisor-bin
  # Install the runtime at the exact path RUNSC_BIN names — a custom name
  # like runsc-gate must not receive a differently-named binary — and the
  # shim alongside it. A bare name resolves through PATH from the
  # conventional location.
  case "$RUNSC_BIN" in
    */*) INSTALL_DIR="$(dirname "$RUNSC_BIN")" ;;
    *) INSTALL_DIR="/usr/local/bin" ;;
  esac
  [ -d "$INSTALL_DIR" ] || { echo "runsc install dir missing: $INSTALL_DIR" >&2; exit 1; }
  [ -w "$INSTALL_DIR" ] || { echo "runsc install dir not writable: $INSTALL_DIR" >&2; exit 1; }
  case "$RUNSC_BIN" in
    */*) mv "${GV_TMP}/runsc" "$RUNSC_BIN" ;;
    *)   mv "${GV_TMP}/runsc" "$INSTALL_DIR/runsc" ;;
  esac
  mv "${GV_TMP}/containerd-shim-runsc-v1" "$INSTALL_DIR/"
  [ -d "${GV_TMP}/gvisor-bin" ] && mv "${GV_TMP}/gvisor-bin" "$INSTALL_DIR/" || true
  "$RUNSC_BIN" --version | head -1
}
# A slash-containing RUNSC_BIN must keep resolving to the same binary
# after the gate cds into WORKDIR; a bare name resolves through PATH and
# needs no rewrite.
case "$RUNSC_BIN" in
  */*) RUNSC_BIN="$(readlink -f "$RUNSC_BIN")" ;;
  *)   : ;;
esac

# cgroup v2 without internal processes (Spike A): the current cgroup must
# be empty of processes for runsc to enable subtree controllers. On a
# systemd host this is automatic; move this shell to a child cgroup
# otherwise.
if [ -f /sys/fs/cgroup/cgroup.controllers ] && [ -n "$(cat /sys/fs/cgroup/cgroup.procs 2>/dev/null || true)" ]; then
  mkdir -p /sys/fs/cgroup/init 2>/dev/null || true
  echo $$ > /sys/fs/cgroup/init/cgroup.procs 2>/dev/null || true
  echo "moved the shell to /init cgroup (root cgroup procs now: $(cat /sys/fs/cgroup/cgroup.procs 2>/dev/null | wc -l))"
fi

if [ "$WORKDIR_WAS_SET" != "1" ]; then
  # A unique private directory: a predictable /tmp path would let another
  # local account win the recreate race after the rm and own the gate's
  # files (core.log redirection included).
  WORKDIR="$(mktemp -d "$WORKDIR.XXXXXX")"
  WORKDIR_IS_TEMP=1
else
  rm -rf "$WORKDIR"
  mkdir -p "$WORKDIR"
fi
cd "$WORKDIR"

# The core service uses the production paths (fixed constants): clean
# previous runs so the gate starts from an empty registry. Those paths
# are a Worker's real state, not the gate's: a registry deleted out from
# under a stopped Worker is treated as first boot on restart, and a
# deleted checkpoint can never be restored. So the gate refuses to reset
# a non-empty state dir unless the caller explicitly declares the host
# disposable — and even then it retires the containers from the registry
# BEFORE deleting the files, so no runsc container is left orphaned.
STATE_DIR="/var/lib/k8e-sandbox"
if [ -d "$STATE_DIR" ] && [ -n "$(ls -A "$STATE_DIR" 2>/dev/null)" ]; then
  if [ "${GATE_ALLOW_STATE_RESET:-0}" != "1" ]; then
    echo "refusing to reset: $STATE_DIR is not empty (a Worker's state — staged" >&2
    echo "images, sandbox bundles, checkpoints, or the registry; a missing registry reads" >&2
    echo "as first boot on restart, and deleted checkpoints cannot be restored)" >&2
    echo "run the gate on a disposable host, or set GATE_ALLOW_STATE_RESET=1 to retire its" >&2
    echo "containers and discard the state" >&2
    exit 1
  fi
  # The caller declared this state disposable: the gate owns it from
  # here on, including the exit path.
  GATE_OWNS_STATE=1
  echo "GATE_ALLOW_STATE_RESET=1: retiring the registered containers, then discarding the state"
  retire_from_state
  # The reset may not discard state while a registered container is
  # still live: verify the retirement actually landed before the files go.
  if [ -f "$STATE_DIR/state.json" ]; then
    LIST_OUT="$("$RUNSC_BIN" list)" || { echo "runsc list failed; refusing to reset" >&2; exit 1; }
    for id in $(grep -o '"id":"[^"]*"' "$STATE_DIR/state.json" | cut -d'"' -f4); do
      if printf '%s\n' "$LIST_OUT" | grep -q "^$id "; then
        echo "container $id is still registered after retirement; refusing to discard the state" >&2
        exit 1
      fi
    done
  fi
fi
rm -rf "$STATE_DIR/state.json" "$STATE_DIR/sandboxes" "$STATE_DIR/images"
mkdir -p "$STATE_DIR"
GATE_OWNS_STATE=1

# A staged sandbox image. The bundle contract (sandboxcore/src/runtime.zig
# createBundle) launches /usr/local/bin/sandboxd as the sandbox init, and
# the workbench proxy (sandboxcore/src/api.zig /w/{id}/) execs /usr/bin/
# curl inside the sandbox against the workbench on :8796 (supervised by
# sandboxd from /usr/local/bin/loopx). The rootfs therefore carries the
# real supervisor, a real curl, and a workbench — plain Alpine or a
# renamed core binary would fail the lifecycle's own assertions.
echo "== staging the sandbox image"
# The image requires the workbench token at build time (sandbox/
# Dockerfile ARG LOOPX_WORKBENCH_TOKEN, no default): generate one per
# run and reuse it for the core service below, so the /w/{id}/ proxy
# presents the same credential the image's workbench enforces (the
# busybox stand-in in the fallback rootfs ignores the header).
if command -v openssl >/dev/null 2>&1; then
  WB_TOKEN="$(openssl rand -hex 24)"
else
  WB_TOKEN="$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')"
fi
if command -v docker >/dev/null 2>&1; then
  echo "docker present: building the gate image from sandbox/Dockerfile"
  CTX="$WORKDIR/docker-context"
  mkdir -p "$CTX/bin"
  # The Dockerfile's picker stage unconditionally COPYs BOTH architecture
  # binaries; the context must carry the full set, not just this host's.
  for t in x86_64-linux-musl aarch64-linux-musl; do
    [ -f "$REPO_ROOT/zig-out/bin/sandboxd-$t" ] || { echo "sandboxd binary missing: $REPO_ROOT/zig-out/bin/sandboxd-$t (zig build sandboxd)" >&2; exit 1; }
    cp "$REPO_ROOT/zig-out/bin/sandboxd-$t" "$CTX/bin/sandboxd-$t"
  done
  # First build pulls node:24-bookworm-slim and installs the agent stack;
  # later runs are cache hits.
  DOCKER_BUILDKIT=1 docker build --platform "linux/$GV_ARCH" \
    --build-arg LOOPX_WORKBENCH_TOKEN="$WB_TOKEN" \
    -f "$REPO_ROOT/sandbox/Dockerfile" -t k8e-worker-gate-rootfs "$CTX" >&2
  IMG_CID="workergate-rootfs"
  docker rm -f "$IMG_CID" >/dev/null 2>&1 || true
  docker create --name "$IMG_CID" k8e-worker-gate-rootfs >/dev/null
  # The image ships sandboxd at /sandboxd (its ENTRYPOINT); the bundle
  # contract launches /usr/local/bin/sandboxd — align the two.
  docker cp "$SANDBOXD_BIN" "$IMG_CID:/usr/local/bin/sandboxd"
  docker export "$IMG_CID" -o "$WORKDIR/image.tar"
  docker rm -f "$IMG_CID" >/dev/null
else
  echo "docker absent: hand-building a minimal rootfs (sandboxd + curl + workbench)"
  ROOTFS="$WORKDIR/rootfs"
  mkdir -p "$ROOTFS/bin" "$ROOTFS/usr/bin" "$ROOTFS/usr/local/bin" \
           "$ROOTFS/etc" "$ROOTFS/tmp" "$ROOTFS/dev" "$ROOTFS/proc" \
           "$ROOTFS/sys" "$ROOTFS/var/log/sandboxd" "$ROOTFS/www"
  # Copy a host binary plus, when dynamic, its interpreter and shared
  # libraries at their absolute paths so it runs inside the rootfs.
  copy_with_libs() {
    local src="$1" dst="$2" lib
    cp "$src" "$dst"
    for lib in $(ldd "$src" 2>/dev/null); do
      case "$lib" in /*) ;; *) continue ;; esac
      [ -f "$lib" ] || continue
      mkdir -p "$ROOTFS$(dirname "$lib")"
      cp "$lib" "$ROOTFS$lib"
    done
  }
  [ -f /bin/busybox ] || { echo "no /bin/busybox for the fallback rootfs" >&2; exit 1; }
  copy_with_libs /bin/busybox "$ROOTFS/bin/busybox"
  for app in sh echo cat ls; do
    ln -sf busybox "$ROOTFS/bin/$app"
  done
  # The real sandbox supervisor at the bundle contract path — NOT the
  # core service binary (the core is the fleet server; sandboxd is the
  # in-sandbox PID 1).
  [ -f "$SANDBOXD_BIN" ] || { echo "sandboxd binary missing: $SANDBOXD_BIN (zig build sandboxd)" >&2; exit 1; }
  cp "$SANDBOXD_BIN" "$ROOTFS/usr/local/bin/sandboxd"
  # The workbench proxy execs /usr/bin/curl inside the sandbox: the gate
  # host is Linux and already has curl (this script uses it).
  HOST_CURL="$(command -v curl || true)"
  [ -n "$HOST_CURL" ] || { echo "curl is required on the gate host" >&2; exit 1; }
  copy_with_libs "$HOST_CURL" "$ROOTFS/usr/bin/curl"
  # The workbench itself: the full image ships the loopx workbench; the
  # fallback stands in a loopx-compatible shim so sandboxd's
  # `loopx workbench start --port 8796` serves a static page on :8796
  # (same contract: HTTP on the port, daemonizes, grandchild serves).
  /bin/busybox httpd --help >/dev/null 2>&1 || { echo "host busybox lacks the httpd applet (needed for the fallback workbench)" >&2; exit 1; }
  cat > "$ROOTFS/usr/local/bin/loopx" <<'EOF'
#!/bin/sh
# Gate workbench stand-in (see worker-gate-e2e.sh): serve the static
# workbench page on the requested port. busybox httpd daemonizes without
# -f, matching the loopx workbench contract sandboxd supervises.
if [ "$1" = "workbench" ] && [ "$2" = "start" ] && [ "$3" = "--port" ]; then
  exec busybox httpd -p "$4" -h /www
fi
exit 0
EOF
  chmod +x "$ROOTFS/usr/local/bin/loopx"
  printf 'worker-gate-workbench\n' > "$ROOTFS/www/index.html"
  printf 'worker-gate\n' > "$ROOTFS/etc/hostname"
  tar -cf "$WORKDIR/image.tar" -C "$ROOTFS" .
  WB_EXPECT="worker-gate-workbench"
fi

# ── 1. start the core service ────────────────────────────────────────────

echo "== starting the core service on :$CORE_PORT"
export RUNSC_BIN
# The /w/{id}/ proxy presents this token to the in-sandbox workbench —
# the same value baked into the gate image above. Without it every
# proxied request would 401 against a token-enforcing workbench.
export K8E_SANDBOX_WORKBENCH_TOKEN="$WB_TOKEN"
"$CORE_BIN" > "$WORKDIR/core.log" 2>&1 &
CORE_PID=$!
# Wait for /healthz (the socket loop comes up before the state file
# loads). A core that dies during startup (e.g. another daemon already
# owns the port) must fail the gate, not let the health check pass
# against the stranger's process.
for i in $(seq 1 50); do
  kill -0 "$CORE_PID" 2>/dev/null || { echo "core exited during startup:"; cat "$WORKDIR/core.log"; exit 1; }
  if curl -fsS -m 2 "http://127.0.0.1:$CORE_PORT/healthz" >/dev/null 2>&1; then break; fi
  sleep 0.2
done
kill -0 "$CORE_PID" 2>/dev/null || { echo "core exited before becoming healthy"; cat "$WORKDIR/core.log"; exit 1; }
curl -fsS "http://127.0.0.1:$CORE_PORT/healthz" | grep -q '"status":"ok"' || {
  echo "core service did not become healthy"; cat "$WORKDIR/core.log"; exit 1;
}
CORE_UP=1
echo "core service healthy"

# One URL per call: the path joins the origin here, not as a second curl
# argument (a bare "/v1/..." argument is rejected by curl and the request
# would land on /).
core() {
  local path="$1"; shift
  curl -fsS -m 30 "$@" "http://127.0.0.1:${CORE_PORT}${path}"
}
# runsc list failure must stop the gate, not read as "no sandboxes":
# capture the output and check the exit status explicitly.
sandbox_list() {
  LIST_OUT="$("$RUNSC_BIN" list)" || { echo "runsc list failed" >&2; exit 1; }
}

# ── 2. stage the image ───────────────────────────────────────────────────

core /v1/images -X POST -H 'Content-Type: application/json' \
  -d "{\"name\":\"default\",\"tarball\":\"$WORKDIR/image.tar\"}" | grep -q '"staged":true'
echo "image staged (atomic unpack)"

# A Worker with capacity for the warm pool + the claimed Actor.
core /v1/workers -X POST -H 'Content-Type: application/json' -d '{"capacity":8}' >/dev/null
echo "worker registered (capacity 8)"

# ── 3. warm the pool and claim an Actor ──────────────────────────────────

core /v1/warm-pool/reconcile -X POST | grep -q '"started":1'
echo "warm pool topped up (1 warm Actor with a live gVisor sandbox)"

CLAIMED=$(core /v1/warm-pool/claim -X POST -H 'Content-Type: application/json' \
  -d '{"tenantId":"gate-tenant","name":"gate-agent"}')
ACTOR_ID=$(printf '%s' "$CLAIMED" | grep -o '"id":"[^"]*"' | head -1 | cut -d'"' -f4)
[ -n "$ACTOR_ID" ] || { echo "claim failed: $CLAIMED"; exit 1; }
echo "claimed warm Actor $ACTOR_ID (already running — no cold start)"

# The claimed sandbox is verifiably live in runsc.
sandbox_list
printf '%s\n' "$LIST_OUT" | grep -q "^$ACTOR_ID " || { echo "sandbox $ACTOR_ID not in runsc list"; exit 1; }
printf '%s\n' "$LIST_OUT" | grep "^$ACTOR_ID " | grep -q running || { echo "sandbox $ACTOR_ID not running"; exit 1; }
echo "runsc confirms $ACTOR_ID running"

# ── 4. sleep (checkpoint) ────────────────────────────────────────────────

# Settling: checkpointing a sandbox that is still coming up reports
# "state stopped" even though list flips to running early (Spike C).
sleep 2
SLEEP_RESP=$(core "/v1/actors/$ACTOR_ID/sleep" -X POST)
printf '%s' "$SLEEP_RESP" | grep -q '"status":"sleeping"' || {
  echo "sleep failed: $SLEEP_RESP"; exit 1;
}
sandbox_list
printf '%s\n' "$LIST_OUT" | grep "^$ACTOR_ID " | grep -q running && {
  echo "sandbox still running after checkpoint"; exit 1;
}
[ -d "/var/lib/k8e-sandbox/sandboxes/$ACTOR_ID/checkpoint" ] || {
  echo "checkpoint image missing";
  ls "/var/lib/k8e-sandbox/sandboxes/$ACTOR_ID" 2>/dev/null;
  exit 1;
}
echo "checkpoint written; sandbox stopped (Actor suspended)"

# ── 5. wake (restore) ────────────────────────────────────────────────────

core "/v1/actors/$ACTOR_ID/wake" -X POST >/dev/null
sandbox_list
printf '%s\n' "$LIST_OUT" | grep "^$ACTOR_ID " | grep -q running || {
  echo "sandbox not running after wake"; exit 1;
}
echo "restored from the checkpoint into a running sandbox"

# ── 6. workbench proxy ───────────────────────────────────────────────────

# The workbench inside the sandbox answers on :8796; the proxy rides the
# runsc exec path. Attribution: a 2xx can only come from the core's
# workbenchRequest succeeding — its code path returns 404 for a missing
# Actor without invoking runsc, 403 for an unassigned one, 503 without a
# runtime, and 502 on any transport failure. So a 2xx is a response from
# the known service inside the CLAIMED sandbox (the workbench sandboxd
# supervises on :8796), not merely from any HTTP server. The fallback
# rootfs additionally asserts its known marker content; the docker image
# serves the real loopx workbench, whose body the gate does not model.
WB_CODE=$(curl -s -o "$WORKDIR/wb-body" -w '%{http_code}' -m 30 \
  "http://127.0.0.1:$CORE_PORT/w/$ACTOR_ID/" || true)
echo "workbench proxy status: $WB_CODE (body: $(head -c 80 "$WORKDIR/wb-body" 2>/dev/null))"
case "$WB_CODE" in
  2??)
    [ -s "$WORKDIR/wb-body" ] || { echo "workbench proxy returned an empty body"; exit 1; }
    if [ -n "${WB_EXPECT:-}" ]; then
      grep -q "$WB_EXPECT" "$WORKDIR/wb-body" || {
        echo "workbench proxy body does not carry the expected marker ($WB_EXPECT)";
        exit 1;
      }
    fi
    ;;
  *) echo "workbench proxy expected a 2xx from the in-sandbox workbench, got $WB_CODE"; exit 1 ;;
esac
echo "workbench proxy reached the sandbox (status $WB_CODE)"

# ── 7. reconcile: no drift after the lifecycle ───────────────────────────

DRIFT=$(core /v1/reconcile)
echo "reconcile: $DRIFT"
# Every drift kind is a failure after a clean lifecycle: the report's
# items array must be empty (sandbox_missing, sandbox_not_running,
# orphan_container, unexpected_container — none is acceptable).
printf '%s' "$DRIFT" | grep -q '"items":\[\]' || { echo "drift after a clean lifecycle: $DRIFT"; exit 1; }
echo "no actionable drift"

# ── 8. delete ────────────────────────────────────────────────────────────

core "/v1/actors/$ACTOR_ID" -X DELETE | grep -q '"deleted":true'
sandbox_list
printf '%s\n' "$LIST_OUT" | grep -q "^$ACTOR_ID " && { echo "sandbox survived the delete"; exit 1; }
[ -d "/var/lib/k8e-sandbox/sandboxes/$ACTOR_ID" ] && { echo "Actor files survived the delete"; exit 1; }
echo "sandbox and files cleaned up"

echo
echo "Worker gate E2E PASSED: the standalone Worker's full Actor lifecycle"
echo "(stage → warm → claim → checkpoint → restore → proxy → reconcile →"
echo "delete) works against real gVisor on this host."
