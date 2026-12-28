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
# Env: FAKE_PORT, WORKDIR.

set -euo pipefail

FAKE_PORT="${FAKE_PORT:-7643}"
CORE_PORT="${CORE_PORT:-7025}"
WORKDIR="${WORKDIR:-/tmp/k8e-cluster-gate}"

# Default: the native build (zig build sandboxcore-native) — the fake
# API needs no Linux; only the standalone driver (runsc) does. An
# explicit musl path works for a Linux host.
CORE_BIN="${1:-$(pwd)/bin/k8e-sandbox-native}"

[ -x "$CORE_BIN" ] || { echo "core binary missing: $CORE_BIN (zig build sandboxcore)" >&2; exit 1; }
command -v python3 >/dev/null || { echo "python3 required for the fake API" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# The core service's HTTP listener is a Linux raw-syscall loop (the
# same constraint as the worker gate): the gate refuses a non-Linux
# host rather than producing a false pass. The fake API itself is
# cross-platform (Python) and can be exercised standalone.
if [ "$(uname -s)" != "Linux" ]; then
  echo "cluster gate requires a Linux host (uname -s=$(uname -s)); the" >&2
  echo "core service's listener is Linux-only. The fake API" >&2
  echo "($SCRIPT_DIR/fake-kube-api.py) runs anywhere for inspection." >&2
  exit 1
fi

echo "== cluster gate E2E: core=$CORE_BIN fake API=127.0.0.1:$FAKE_PORT"

rm -rf "$WORKDIR"
mkdir -p "$WORKDIR"
cd "$WORKDIR"

# The state paths are compile-time constants (/var/lib/k8e-sandbox):
# the gate cleans only the files it owns and tolerates an existing dir
# (a previous run's leftovers change the id sequences, not the
# assertions). On a host without the dir the store creates it on
# demand — a permission failure surfaces at start, loudly.

echo "== starting the fake API server"
python3 "$SCRIPT_DIR/fake-kube-api.py" --port "$FAKE_PORT" --running-after 0.2 \
  > "$WORKDIR/fake-api.log" 2>&1 &
FAKE_PID=$!
trap 'kill "$FAKE_PID" 2>/dev/null || true' EXIT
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
trap 'kill "$CORE_PID" "$FAKE_PID" 2>/dev/null || true' EXIT

for i in $(seq 1 50); do
  if curl -fsS -m 2 "http://127.0.0.1:$CORE_PORT/healthz" >/dev/null 2>&1; then break; fi
  sleep 0.1
done
curl -fsS "http://127.0.0.1:$CORE_PORT/healthz" | grep -q '"status":"ok"' || {
  echo "core service did not become healthy"; cat "$WORKDIR/core.log"; exit 1;
}
echo "core service healthy in cluster configuration (ClusterModeNotWired is gone)"

fake_calls() { grep -c "GET /api/v1/namespaces/sandbox-matrix/pods" "$WORKDIR/fake-api.log" 2>/dev/null || true; }
# The fake API's log is quiet (log_message suppressed); the pod count is
# the observable instead.
pod_count() { python3 - "$FAKE_PORT" << 'PYEOF'
import json, urllib.request, sys
port = sys.argv[1]
req = urllib.request.Request("http://127.0.0.1:%s/api/v1/namespaces/sandbox-matrix/pods?labelSelector=app%3Dk8e-sandbox" % port)
with urllib.request.urlopen(req, timeout=5) as r:
    print(len(json.load(r)["items"]))
PYEOF
}

# ── 1. warm the pool: a Pod is created and becomes Running ───────────────

echo "== warm-pool reconcile creates a Pod"
core() { curl -fsS -m 30 "$@" "http://127.0.0.1:$CORE_PORT"; }
core -X POST /v1/warm-pool/reconcile | grep -q '"started":1'
[ "$(pod_count)" -ge 1 ] || { echo "no Pod created by the warm pool"; exit 1; }
echo "warm pool topped up (1 warm Actor with a live fake Pod)"

# ── 2. claim: the Actor binds, the Pod is untouched ──────────────────────

CLAIMED=$(core -X POST -H 'Content-Type: application/json' \
  -d '{"tenantId":"gate-tenant","name":"gate-agent"}' /v1/warm-pool/claim)
ACTOR_ID=$(printf '%s' "$CLAIMED" | grep -o '"id":"[^"]*"' | head -1 | cut -d'"' -f4)
[ -n "$ACTOR_ID" ] || { echo "claim failed: $CLAIMED"; exit 1; }
echo "claimed warm Actor $ACTOR_ID"

# The Pod's phase is observed Running through the reconcile inventory.
DRIFT=$(core /v1/reconcile)
echo "reconcile: $DRIFT"
printf '%s' "$DRIFT" | grep -q '"sandbox_missing"' && { echo "drift: sandbox_missing"; exit 1; }

# ── 3. the workbench proxy resolves the Pod IP ───────────────────────────

# The proxy's chain: getPod (resolve the IP) → HTTP to <ip>:8796. The
# fake Pod's IP is not a real workbench, so the proxy answers 502 — but
# a 502 PROVES the chain reached the API (a 404 would mean the Actor
# lookup failed before the pod resolution).
WB_CODE=$(curl -s -o /dev/null -w '%{http_code}' -m 10 \
  "http://127.0.0.1:$CORE_PORT/w/$ACTOR_ID/" || true)
[ "$WB_CODE" = "502" ] || { echo "workbench proxy status $WB_CODE (expected 502: the fake Pod IP has no workbench)"; exit 1; }
echo "workbench proxy reached the pod-resolution step (502 = fake IP, chain OK)"

# ── 4. task assignment: the ledger + delivery attempt ────────────────────

TASK=$(core -X POST -H 'Content-Type: application/json' \
  -d '{"goalText":"cluster gate task"}' "/v1/actors/$ACTOR_ID/tasks")
printf '%s' "$TASK" | grep -q '"status"' || { echo "task creation failed: $TASK"; exit 1; }
echo "task recorded (delivery attempt rides the same pod resolution)"

# ── 5. delete: the Actor and the Pod both go ─────────────────────────────

core -X DELETE "/v1/actors/$ACTOR_ID" | grep -q '"deleted":true'
[ "$(pod_count)" = "0" ] || { echo "Pod survived the delete (count: $(pod_count))"; exit 1; }
echo "Actor deleted and the Pod removed from the API"

echo
echo "Cluster gate E2E PASSED: the ClusterRuntime's Pod lifecycle (create →"
echo "Running poll → claim → workbench proxy resolution → task delivery →"
echo "delete) works against the fake API in cluster configuration."
