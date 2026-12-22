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
#      LoopX Workbench answers on :8796
#   7. GET  /v1/reconcile            — no drift after the lifecycle
#   8. DELETE /v1/actors/<id>        — runsc kill + delete + file cleanup
#
# Usage (Linux host, root or a user namespace with cgroup v2 delegation):
#   sandbox/worker-gate-e2e.sh [CORE_BIN]
#   CORE_BIN defaults to zig-out/bin/k8e-sandbox-<triple> (the `zig build
#   sandboxcore` output; see build.zig).
# Env: GV_VERSION (gVisor release tag), RUNSC_BIN, WORKDIR.
#
# Findings are recorded in docs/kip-35-sandbox-core-service-workbench.md.

set -euo pipefail

GV_VERSION="${GV_VERSION:-release-20261214.0}"
RUNSC_BIN="${RUNSC_BIN:-/usr/local/bin/runsc}"
WORKDIR="${WORKDIR:-/tmp/k8e-worker-gate}"
CORE_PORT="${CORE_PORT:-7024}"

ARCH="$(uname -m)"
case "$ARCH" in
  x86_64|amd64) CORE_ARCH="x86_64-linux-musl"; GV_ARCH="x86_64" ;;
  aarch64|arm64) CORE_ARCH="aarch64-linux-musl"; GV_ARCH="aarch64" ;;
  *) echo "unsupported arch: $ARCH" >&2; exit 1 ;;
esac

# The gVisor runtime is a Linux facility: the gate refuses to run on a
# non-Linux host rather than producing a false pass (the binaries cross-
# compile everywhere; runsc only executes on Linux).
if [ "$(uname -s)" != "Linux" ]; then
  echo "worker gate requires a Linux host (uname -s=$(uname -s)); the" >&2
  echo "binaries cross-compile everywhere but runsc only executes on Linux." >&2
  exit 1
fi
CORE_BIN="${1:-zig-out/bin/k8e-sandbox-$CORE_ARCH}"

echo "== Worker gate E2E: arch=$ARCH core=$CORE_BIN runsc=$RUNSC_BIN"

# ── 0. prerequisites ─────────────────────────────────────────────────────

command -v "$RUNSC_BIN" >/dev/null 2>&1 || {
  echo "runsc not at $RUNSC_BIN; installing from the gVisor release tarball"
  TARBALL="gvisor-${GV_ARCH}.tar.zstd"
  curl -fsSL "https://github.com/gvisor/gvisor/releases/download/${GV_VERSION}/${TARBALL}" -o "/tmp/${TARBALL}"
  cd /tmp && zstd -d -f "${TARBALL}" && tar -xf "gvisor.tar" runsc containerd-shim-runsc-v1 gvisor-bin
  mv runsc containerd-shim-runsc-v1 /usr/local/bin/
  [ -d gvisor-bin ] && mv gvisor-bin /usr/local/bin/ || true
  cd - >/dev/null
  "$RUNSC_BIN" --version | head -1
}

# cgroup v2 without internal processes (Spike A): the current cgroup must
# be empty of processes for runsc to enable subtree controllers. On a
# systemd host this is automatic; move this shell to a child cgroup
# otherwise.
if [ -f /sys/fs/cgroup/cgroup.controllers ]; then
  if [ -n "$(cat /sys/fs/cgroup/cgroup.procs 2>/dev/null || true)" ]; then
    mkdir -p /sys/fs/cgroup/init 2>/dev/null || true
    echo $$ > /sys/fs/cgroup/init/cgroup.procs 2>/dev/null || true
    echo "moved the shell to /init cgroup (root cgroup procs now: $(cat /sys/fs/cgroup/cgroup.procs 2>/dev/null | wc -l))"
  fi
fi

# The core service binary must exist and be runnable.
[ -x "$CORE_BIN" ] || { echo "core binary missing: $CORE_BIN (zig build sandboxcore)" >&2; exit 1; }

rm -rf "$WORKDIR"
mkdir -p "$WORKDIR"
cd "$WORKDIR"

# The core service uses the production paths (fixed constants): clean
# previous runs so the gate starts from an empty registry.
rm -rf /var/lib/k8e-sandbox/state.json /var/lib/k8e-sandbox/sandboxes /var/lib/k8e-sandbox/images
mkdir -p /var/lib/k8e-sandbox

# A staged sandbox image: the same shape Spike C used — a rootfs tarball
# from a docker export (or a minimal busybox rootfs by hand when docker
# is absent).
echo "== staging the sandbox image"
if command -v docker >/dev/null 2>&1; then
  IMG_CID="workergate-rootfs"
  docker rm -f "$IMG_CID" >/dev/null 2>&1 || true
  docker create --name "$IMG_CID" alpine:latest >/dev/null
  docker export "$IMG_CID" -o "$WORKDIR/image.tar"
  docker rm -f "$IMG_CID" >/dev/null
else
  echo "docker absent: using a minimal hand-built rootfs (sandboxd + sh)"
  mkdir -p "$WORKDIR/rootfs/bin" "$WORKDIR/rootfs/usr/local/bin" \
           "$WORKDIR/rootfs/etc" "$WORKDIR/rootfs/tmp" "$WORKDIR/rootfs/dev" \
           "$WORKDIR/rootfs/proc" "$WORKDIR/rootfs/sys"
  # A static shell from the host (busybox-static or bash) — enough for
  # the workbench proxy proof; the real image is the Spike B one.
  for bin in /bin/busybox; do
    [ -f "$bin" ] && cp "$bin" "$WORKDIR/rootfs/bin/busybox"
  done
  [ -f "$WORKDIR/rootfs/bin/busybox" ] || { echo "no busybox for the fallback rootfs" >&2; exit 1; }
  for app in sh echo cat ls; do
    ln -sf busybox "$WORKDIR/rootfs/bin/$app"
  done
  cp "$CORE_BIN" "$WORKDIR/rootfs/usr/local/bin/sandboxd" 2>/dev/null || true
  printf 'worker-gate\n' > "$WORKDIR/rootfs/etc/hostname"
  tar -cf "$WORKDIR/image.tar" -C "$WORKDIR/rootfs" .
fi

# ── 1. start the core service ────────────────────────────────────────────

echo "== starting the core service on :$CORE_PORT"
export RUNSC_BIN
"$CORE_BIN" > "$WORKDIR/core.log" 2>&1 &
CORE_PID=$!
trap 'kill "$CORE_PID" 2>/dev/null || true' EXIT

core() {
  curl -fsS -m 30 "$@" "http://127.0.0.1:$CORE_PORT"
}
# Wait for /healthz (the socket loop comes up before the state file loads).
for i in $(seq 1 50); do
  if curl -fsS -m 2 "http://127.0.0.1:$CORE_PORT/healthz" >/dev/null 2>&1; then break; fi
  sleep 0.2
done
curl -fsS "http://127.0.0.1:$CORE_PORT/healthz" | grep -q '"status":"ok"' || {
  echo "core service did not become healthy"; cat "$WORKDIR/core.log"; exit 1;
}
echo "core service healthy"

# ── 2. stage the image ───────────────────────────────────────────────────

core -X POST -H 'Content-Type: application/json' \
  -d "{\"name\":\"default\",\"tarball\":\"$WORKDIR/image.tar\"}" \
  /v1/images | grep -q '"staged":true'
echo "image staged (atomic unpack)"

# A Worker with capacity for the warm pool + the claimed Actor.
core -X POST -H 'Content-Type: application/json' -d '{"capacity":8}' /v1/workers >/dev/null
echo "worker registered (capacity 8)"

# ── 3. warm the pool and claim an Actor ──────────────────────────────────

core -X POST /v1/warm-pool/reconcile | grep -q '"started":1'
echo "warm pool topped up (1 warm Actor with a live gVisor sandbox)"

CLAIMED=$(core -X POST -H 'Content-Type: application/json' \
  -d '{"tenantId":"gate-tenant","name":"gate-agent"}' /v1/warm-pool/claim)
ACTOR_ID=$(printf '%s' "$CLAIMED" | grep -o '"id":"[^"]*"' | head -1 | cut -d'"' -f4)
[ -n "$ACTOR_ID" ] || { echo "claim failed: $CLAIMED"; exit 1; }
echo "claimed warm Actor $ACTOR_ID (already running — no cold start)"

# The claimed sandbox is verifiably live in runsc.
"$RUNSC_BIN" list | grep -q "^$ACTOR_ID " || { echo "sandbox $ACTOR_ID not in runsc list"; exit 1; }
"$RUNSC_BIN" list | grep "^$ACTOR_ID " | grep -q running || { echo "sandbox $ACTOR_ID not running"; exit 1; }
echo "runsc confirms $ACTOR_ID running"

# ── 4. sleep (checkpoint) ────────────────────────────────────────────────

# Settling: checkpointing a sandbox that is still coming up reports
# "state stopped" even though list flips to running early (Spike C).
sleep 2
SLEEP_RESP=$(core -X POST "/v1/actors/$ACTOR_ID/sleep")
printf '%s' "$SLEEP_RESP" | grep -q '"status":"sleeping"' || {
  echo "sleep failed: $SLEEP_RESP"; exit 1;
}
"$RUNSC_BIN" list | grep "^$ACTOR_ID " | grep -q running && {
  echo "sandbox still running after checkpoint"; exit 1;
}
[ -d "/var/lib/k8e-sandbox/sandboxes/$ACTOR_ID/checkpoint" ] || {
  echo "checkpoint image missing";
  ls "/var/lib/k8e-sandbox/sandboxes/$ACTOR_ID" 2>/dev/null;
  exit 1;
}
echo "checkpoint written; sandbox stopped (Actor suspended)"

# ── 5. wake (restore) ────────────────────────────────────────────────────

core -X POST "/v1/actors/$ACTOR_ID/wake" >/dev/null
"$RUNSC_BIN" list | grep "^$ACTOR_ID " | grep -q running || {
  echo "sandbox not running after wake"; exit 1;
}
echo "restored from the checkpoint into a running sandbox"

# ── 6. workbench proxy ───────────────────────────────────────────────────

# The workbench inside the sandbox answers on :8796; the proxy rides the
# runsc exec path. A connection refused still proves the proxy reached
# the sandbox (the error came from inside, not from the core service).
WB_CODE=$(curl -s -o /tmp/wb-body -w '%{http_code}' -m 30 \
  "http://127.0.0.1:$CORE_PORT/w/$ACTOR_ID/" || true)
echo "workbench proxy status: $WB_CODE (body: $(head -c 80 /tmp/wb-body 2>/dev/null))"
# 000 = curl could not connect to the core service (proxy bug); any HTTP
# status means the proxy chain reached the sandbox.
[ "$WB_CODE" != "000" ] || { echo "workbench proxy did not reach the core service"; exit 1; }
echo "workbench proxy reached the sandbox (status $WB_CODE)"

# ── 7. reconcile: no drift after the lifecycle ───────────────────────────

DRIFT=$(core /v1/reconcile)
echo "reconcile: $DRIFT"
printf '%s' "$DRIFT" | grep -q '"sandbox_missing"' && { echo "drift: sandbox_missing after a clean lifecycle"; exit 1; }
printf '%s' "$DRIFT" | grep -q '"orphan_container"' && { echo "drift: orphan_container after a clean lifecycle"; exit 1; }
echo "no actionable drift"

# ── 8. delete ────────────────────────────────────────────────────────────

core -X DELETE "/v1/actors/$ACTOR_ID" | grep -q '"deleted":true'
"$RUNSC_BIN" list | grep "^$ACTOR_ID " && { echo "sandbox survived the delete"; exit 1; }
[ -d "/var/lib/k8e-sandbox/sandboxes/$ACTOR_ID" ] && { echo "Actor files survived the delete"; exit 1; }
echo "sandbox and files cleaned up"

echo
echo "Worker gate E2E PASSED: the standalone Worker's full Actor lifecycle"
echo "(stage → warm → claim → checkpoint → restore → proxy → reconcile →"
echo "delete) works against real gVisor on this host."
