#!/usr/bin/env bash
# Cluster-mode Worker gate (KIP-35 Phase 1): the ClusterRuntime's Pod
# lifecycle against a fake Kubernetes API server — the cluster twin of
# sandbox/worker-gate-e2e.sh (which needs a real Linux host for runsc;
# this one needs only the core binary and Python 3).
#
# The fake API (sandbox/fake-kube-api.py) implements the Pod surface
# ClusterRuntime drives: create → Pending → (running-after) → Running
# with a podIP; delete; list. The gate runs the core service in cluster
# configuration (K8E_SANDBOX_KUBE_API set) and asserts:
#
#   1. the service starts (the ClusterModeNotWired refusal is gone)
#   2. warm-pool reconcile creates a Pod (create + Running poll)
#   3. warm-pool/claim binds the Actor, the Pod stays Running
#   4. the workbench proxy resolves the Pod IP (a 502 from the proxy is
#      the expected outcome — the fake Pod IP is not a real workbench —
#      but the getPod call proves the chain reached the API)
#   5. reconcile reports no actionable drift
#   6. DELETE removes the Actor and deletes the Pod
#
# Usage: sandbox/cluster-gate-e2e.sh [CORE_BIN]
# Env: FAKE_PORT, WORKDIR (CORE_PORT is fixed at 7024).

set -euo pipefail

FAKE_PORT="${FAKE_PORT:-7643}"
WORKDIR_WAS_SET=0
[[ -n "${WORKDIR:-}" ]] && WORKDIR_WAS_SET=1
WORKDIR="${WORKDIR:-/tmp/k8e-cluster-gate}"
CORE_PORT="${CORE_PORT:-7024}"

if [[ "$CORE_PORT" != "7024" ]]; then
  echo "CORE_PORT is fixed at 7024 (compile-time constant in sandboxcore/src/config.zig);" >&2
  echo "refusing CORE_PORT=$CORE_PORT rather than silently testing the wrong port" >&2
  exit 1
fi

# Default: the native build (cd sandboxcore && zig build sandboxcore-native) —
# the fake API needs no Linux; only the standalone driver (runsc) does. An
# explicit musl path works for a Linux host.
CORE_BIN="${1:-$(pwd)/bin/k8e-sandbox-native}"

[[ -x "$CORE_BIN" ]] || { echo "core binary missing: $CORE_BIN (cd sandboxcore && zig build sandboxcore-native)" >&2; exit 1; }
command -v python3 >/dev/null || { echo "python3 required for the fake API" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# The core service's HTTP listener is a Linux raw-syscall loop (the
# same constraint as the worker gate): the gate refuses a non-Linux
# host rather than producing a false pass. The fake API itself is
# cross-platform (Python) and can be exercised standalone.
if [[ "$(uname -s)" != "Linux" ]]; then
  echo "cluster gate requires a Linux host (uname -s=$(uname -s)); the" >&2
  echo "core service's listener is Linux-only. The fake API" >&2
  echo "($SCRIPT_DIR/fake-kube-api.py) runs anywhere for inspection." >&2
  exit 1
fi

# Absolute before cd: the core binary and all log paths must keep
# resolving from the caller's directory (the Linux check is above).
CORE_BIN="$(readlink -f "$CORE_BIN")"

echo "== cluster gate E2E: core=$CORE_BIN fake API=127.0.0.1:$FAKE_PORT"

# The core's state path is a compile-time constant (/var/lib/k8e-sandbox):
# state.json holds a real Worker's registry. The cluster gate cannot
# isolate it, so a lock serializes runs, an existing registry is refused,
# and only state created by an owned, healthy run is removed.
STATE_DIR="/var/lib/k8e-sandbox"
STATE_FILE="$STATE_DIR/state.json"
LOCK_DIR="$STATE_DIR/.cluster-gate.lock"
mkdir -p "$STATE_DIR" || { echo "cannot create $STATE_DIR" >&2; exit 1; }
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  echo "another cluster gate is running (lock: $LOCK_DIR); refusing concurrent access" >&2
  exit 1
fi

FAKE_PID=""
CORE_PID=""
CORE_UP=""
GATE_OWNS_STATE=""
WORKDIR_CREATED=""
LOCK_HELD=1
cleanup() {
  # Delete this run's Actors while the core and fake API are still up:
  # a failed check must not leave a stale registry for the next run.
  if [[ -n "$CORE_UP" && -n "$CORE_PID" ]] && kill -0 "$CORE_PID" 2>/dev/null; then
    local ids id
    ids="$(curl -fsS -m 5 "http://127.0.0.1:${CORE_PORT}/v1/actors" 2>/dev/null \
      | grep -o '"id":"[^"]*"' | cut -d'"' -f4 || true)"
    for id in $ids; do
      curl -fsS -m 5 -X DELETE "http://127.0.0.1:${CORE_PORT}/v1/actors/$id" >/dev/null 2>&1 || true
    done
  fi
  [[ -n "$CORE_PID" ]] && kill "$CORE_PID" 2>/dev/null || true
  [[ -n "$FAKE_PID" ]] && kill "$FAKE_PID" 2>/dev/null || true
  # Only an established run owns the state file; preserve it on startup failure.
  [[ -n "$GATE_OWNS_STATE" ]] && rm -f "$STATE_FILE" "$STATE_FILE.tmp" 2>/dev/null || true
  [[ -n "$WORKDIR_CREATED" ]] && rm -rf "$WORKDIR" 2>/dev/null || true
  [[ -n "$LOCK_HELD" ]] && rmdir "$LOCK_DIR" 2>/dev/null || true
}
trap cleanup EXIT

[[ ! -f "$STATE_FILE" ]] || {
  echo "refusing to start: $STATE_FILE already exists (a Worker's state —" >&2
  echo "the cluster gate must not load or overwrite an existing registry)" >&2
  exit 1
}

# The core binds a fixed port: a stranger already listening on it would
# satisfy healthz even after this run's core fails to bind.
if (exec 3<>/dev/tcp/127.0.0.1/"$CORE_PORT") 2>/dev/null; then
  echo "CORE_PORT $CORE_PORT is already occupied; refusing to start so this run" >&2
  echo "cannot mistake another service's readiness for its own core" >&2
  exit 1
fi

# Absolute before cd; a private unpredictable directory avoids the
# recreate race on a fixed /tmp path (see worker-gate-e2e.sh). An
# explicitly supplied WORKDIR must not already exist: never delete it.
case "$WORKDIR" in /*) ;; *) WORKDIR="$PWD/$WORKDIR" ;; esac
if [[ "$WORKDIR_WAS_SET" != "1" ]]; then
  WORKDIR="$(mktemp -d "$WORKDIR.XXXXXX")"
else
  [[ ! -e "$WORKDIR" && ! -L "$WORKDIR" ]] || {
    echo "WORKDIR already exists: $WORKDIR (unset WORKDIR or choose a new path)" >&2
    exit 1
  }
  mkdir -p "$WORKDIR"
fi
WORKDIR_CREATED=1
cd "$WORKDIR"

echo "== starting the fake API server"
touch "$WORKDIR/fake-api-calls.log"
python3 "$SCRIPT_DIR/fake-kube-api.py" --port "$FAKE_PORT" --running-after 0.2 \
  --call-log "$WORKDIR/fake-api-calls.log" \
  > "$WORKDIR/fake-api.log" 2>&1 &
FAKE_PID=$!
for i in $(seq 1 50); do
  if grep -q "fake kube API" "$WORKDIR/fake-api.log" 2>/dev/null; then break; fi
  sleep 0.1
done
grep -q "fake kube API" "$WORKDIR/fake-api.log" || { echo "fake API did not start"; cat "$WORKDIR/fake-api.log"; exit 1; }
echo "fake API ready"

echo "== starting the core service in cluster configuration"
K8E_SANDBOX_KUBE_API="http://127.0.0.1:$FAKE_PORT" \
K8E_SANDBOX_KUBE_NAMESPACE="sandbox-matrix" \
K8E_SANDBOX_IMAGE="ghcr.io/xiaods/k8e-sandbox:gate" \
K8E_SANDBOX_WORKBENCH_TOKEN="{{SECRET_qtsppejo}}" \
  "$CORE_BIN" > "$WORKDIR/core.log" 2>&1 &
CORE_PID=$!

for i in $(seq 1 50); do
  kill -0 "$CORE_PID" 2>/dev/null || { echo "core exited during startup:"; cat "$WORKDIR/core.log"; exit 1; }
  if curl -fsS -m 2 "http://127.0.0.1:$CORE_PORT/healthz" >/dev/null 2>&1; then break; fi
  sleep 0.1
done
kill -0 "$CORE_PID" 2>/dev/null || { echo "core exited before becoming healthy"; cat "$WORKDIR/core.log"; exit 1; }
curl -fsS "http://127.0.0.1:$CORE_PORT/healthz" | grep -q '"status":"ok"' || {
  echo "core service did not become healthy"; cat "$WORKDIR/core.log"; exit 1;
}
CORE_UP=1
GATE_OWNS_STATE=1
echo "core service healthy in cluster configuration (ClusterModeNotWired is gone)"

fake_calls() { grep -c "GET /api/v1/namespaces/sandbox-matrix/pods" "$WORKDIR/fake-api.log" 2>/dev/null || true; }
# The fake API's log is quiet (log_message suppressed); the pod count is
# the observable instead.
pod_count() { python3 - "$FAKE_PORT" << 'PYEOF'
import json, urllib.request, sys
port = sys.argv[1]
req = urllib.request.Request(f"http://127.0.0.1:{port}/api/v1/namespaces/sandbox-matrix/pods?labelSelector=app%3Dk8e-sandbox")
with urllib.request.urlopen(req, timeout=5) as r:
    print(len(json.load(r)["items"]))
PYEOF
}

# ── 1. warm the pool: a Pod is created and becomes Running ───────────────

echo "== warm-pool reconcile creates a Pod"
core() {
  local path="$1"; shift
  curl -fsS -m 30 "$@" "http://127.0.0.1:${CORE_PORT}${path}"
}
# A Worker with capacity for the warm pool + the claimed Actor (same
# setup as worker-gate-e2e.sh): without it no Pod can be scheduled.
core /v1/workers -X POST -H 'Content-Type: application/json' -d '{"capacity":8}' >/dev/null
echo "worker registered (capacity 8)"
core /v1/warm-pool/reconcile -X POST | grep -q '"started":1'
[[ "$(pod_count)" -ge 1 ]] || { echo "no Pod created by the warm pool"; exit 1; }
echo "warm pool topped up (1 warm Actor with a live fake Pod)"

# The per-node placement: the Worker pins the Pod to the least-loaded
# node under its budget (pillar 2's density target).
PINNED=$(python3 - "$FAKE_PORT" << 'PYEOF'
import json, urllib.request, sys
port = sys.argv[1]
with urllib.request.urlopen("http://127.0.0.1:%s/api/v1/namespaces/sandbox-matrix/pods?labelSelector={SECRET_8cyqkdsr}" % port, timeout=5) as r:
    items = json.load(r)["items"]
nodes = [i.get("spec", {}).get("nodeName", "") for i in items]
print(",".join(n for n in nodes if n) or "(none)")
PYEOF
)
echo "pod node placement: $PINNED"
# The placement is asserted, not just printed: the Pod must be pinned to
# the least-loaded node (node-a — the fake's inventory has no Pods on it
# yet), which is what the budget decision promises.
[ "$PINNED" = "node-a" ] || { echo "placement assertion failed: expected node-a, got $PINNED"; exit 1; }
echo "placement asserted (node-a)"

# ── 2. claim: the Actor binds, the Pod is untouched ──────────────────────

CLAIMED=$(core /v1/warm-pool/claim -X POST -H 'Content-Type: application/json' \
  -d '{"tenantId":"gate-tenant","name":"gate-agent"}')
ACTOR_ID=$(printf '%s' "$CLAIMED" | grep -o '"id":"[^"]*"' | head -1 | cut -d'"' -f4)
[[ -n "$ACTOR_ID" ]] || { echo "claim failed: $CLAIMED"; exit 1; }
echo "claimed warm Actor $ACTOR_ID"

# The Pod's phase is observed Running through the reconcile inventory:
# every drift kind is a failure after a clean lifecycle.
DRIFT=$(core /v1/reconcile)
echo "reconcile: $DRIFT"
printf '%s' "$DRIFT" | grep -q '"items":\[\]' || { echo "drift after a clean lifecycle: $DRIFT"; exit 1; }

# ── 3. the workbench proxy resolves the Pod IP ───────────────────────────

# The proxy's chain: getPod (resolve the IP) → HTTP to <ip>:8796. The
# fake Pod's IP is not a real workbench, so the proxy answers 502 — but
# a 502 alone cannot prove the IP was resolved (a getPod failure also
# yields 502). The fake API's call log records the Running Pod + podIP
# that the proxy's getPod call observed independently.
POD_GETS_BEFORE=$(wc -l < "$WORKDIR/fake-api-calls.log")
WB_CODE=$(curl -s -o /dev/null -w '%{http_code}' -m 10 \
  "http://127.0.0.1:$CORE_PORT/w/$ACTOR_ID/" || true)
[[ "$WB_CODE" = "502" ]] || { echo "workbench proxy status $WB_CODE (expected 502: the fake Pod IP has no workbench)"; exit 1; }
tail -n +"$((POD_GETS_BEFORE + 1))" "$WORKDIR/fake-api-calls.log" \
  | grep -q "GET sandbox-matrix/$ACTOR_ID Running 10.42.0." || {
    echo "workbench proxy did not resolve the Pod IP:"; cat "$WORKDIR/fake-api-calls.log"; exit 1;
  }
echo "workbench proxy resolved the Running Pod IP (502 = fake IP, chain OK)"

# ── 4. task assignment: the ledger + delivery attempt ────────────────────

# The fake Pod IP has no workbench on :8796, so delivery returns 502;
# capture the status without letting set -e abort, then verify the ledger.
TASK_CODE=$(curl -sS -o "$WORKDIR/task-body" -w '%{http_code}' -m 30 -X POST \
  -H 'Content-Type: application/json' -d '{"goalText":"cluster gate task"}' \
  "http://127.0.0.1:$CORE_PORT/v1/actors/$ACTOR_ID/tasks" || true)
[[ "$TASK_CODE" = "502" ]] || { echo "task delivery status $TASK_CODE (expected 502)"; cat "$WORKDIR/task-body"; exit 1; }
TASKS=$(core "/v1/actors/$ACTOR_ID/tasks")
printf '%s' "$TASKS" | grep -q '"goalText":"cluster gate task"' &&
  printf '%s' "$TASKS" | grep -q '"status":"failed"' || {
    echo "task not recorded as failed: $TASKS"; exit 1;
  }
echo "task recorded as failed (delivery attempt rides the same pod resolution)"

# ── 5. delete: the Actor and the Pod both go ─────────────────────────────

core "/v1/actors/$ACTOR_ID" -X DELETE | grep -q '"deleted":true'
[[ "$(pod_count)" = "0" ]] || { echo "Pod survived the delete (count: $(pod_count))"; exit 1; }
echo "Actor deleted and the Pod removed from the API"

echo
echo "Cluster gate E2E PASSED: the ClusterRuntime's Pod lifecycle (create →"
echo "Running poll → claim → workbench proxy resolution → task delivery →"
echo "delete) works against the fake API in cluster configuration."
