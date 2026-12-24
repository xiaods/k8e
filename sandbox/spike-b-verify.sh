#!/usr/bin/env bash
# Spike B verification (KIP-35 Phase 0): sandbox image with baked pi + loopx.
#
# Builds the sandbox image, runs it, and asserts the embedded-agent stack:
#   - Node >= 24.21.0 (loopx floor)
#   - pi + loopx installed, workflow skills baked
#   - sandboxd :2024 /ready
#   - pi rpc session supervised by sandboxd (process alive)
#   - a scripted pi rpc round-trip inside the image
#
# The workbench is NOT asserted here: the LoopX Workbench installs
# separately from the PyPI package (git clone + npm build, see
# apps/workbench/docs/install-agent.md in the loopx repo) and its in-image
# bake is deferred with the conversation-transport decision (KIP-35 open
# question 4). sandboxd's workbench supervision stays best-effort.
#
# Requires: docker (or a compatible builder), the sandboxd musl binaries in
# bin/ (zig build sandboxd). Run from the repo root:
#   sandbox/spike-b-verify.sh [image-tag]

set -euo pipefail

TAG="${1:-k8e-sandbox:spike-b}"
# Per-run container name: overlapping invocations must not share a container.
CONTAINER="spike-b-verify-$$"

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "ok: $*"; }

command -v docker >/dev/null || fail "docker not available"

echo "== building $TAG (context: repo root)"
# The image requires the workbench token at build time (sandbox/Dockerfile
# ARG LOOPX_WORKBENCH_TOKEN, no default): generate one per run. The
# workbench itself is not asserted here (see header), so the value only
# has to satisfy the build guard.
if command -v openssl >/dev/null 2>&1; then
  WB_TOKEN="$(openssl rand -hex 24)"
else
  WB_TOKEN="$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')"
fi
# -q prints the built image's ID; run that exact image so a concurrent
# build reassigning the tag between build and run cannot swap images.
IMG_ID=$(docker build -q --build-arg LOOPX_WORKBENCH_TOKEN="$WB_TOKEN" -f sandbox/Dockerfile -t "$TAG" .) || fail "image build failed"

echo "== image size budget"
docker image inspect "$IMG_ID" --format "{{.RepoTags}} {{.Size}} bytes"

docker rm -f "$CONTAINER" > /dev/null 2>&1 || true
# No --network host: sandboxd's :2024 API has no auth, keep it container-local.
# All checks run inside the container via docker exec.
docker run -d --name "$CONTAINER" "$IMG_ID" > /dev/null
trap 'docker rm -f "$CONTAINER" > /dev/null 2>&1 || true' EXIT
sleep 8

echo "== sandboxd :2024"
ready=$(docker exec "$CONTAINER" curl -sf -X POST http://127.0.0.1:2024/ready) || fail "sandboxd /ready unreachable"
echo "$ready" | grep -q '"status":"ready"' || fail "sandboxd not ready: $ready"
pass "sandboxd ready"

echo "== embedded agent stack"
node_v=$(docker exec "$CONTAINER" node --version) || fail "node missing"
node_v="${node_v#v}"
node_ok=$(docker exec "$CONTAINER" node -e "const [maj,min]=process.argv[1].split('.').map(Number); process.stdout.write(maj>24||(maj===24&&min>=21)?'yes':'no')" "$node_v")
[[ "$node_ok" == "yes" ]] || fail "node $node_v < loopx floor 24.21.0"
pass "node $node_v >= 24.21.0"

docker exec "$CONTAINER" pi --version > /dev/null || fail "pi missing"
pass "pi installed: $(docker exec "$CONTAINER" pi --version 2>/dev/null | head -1)"

docker exec "$CONTAINER" loopx --version > /dev/null || fail "loopx missing"
pass "loopx installed: $(docker exec "$CONTAINER" loopx --version 2>/dev/null | head -1)"

docker exec "$CONTAINER" test -d /home/node/.pi/agent/skills/loopx || fail "loopx workflow skills not baked"
pass "loopx workflow skills baked (/home/node/.pi/agent/skills)"

echo "== pi rpc session supervision"
procs=$(docker exec "$CONTAINER" sh -c 'for p in /proc/[0-9]*/cmdline; do tr "\0" " " < "$p"; echo; done') || fail "cannot list container processes"
echo "$procs" | grep "^pi " > /dev/null || fail "pi rpc session not supervised by sandboxd"
pass "pi rpc session alive (sandboxd-supervised)"

echo "== scripted pi rpc round-trip"
reply=$(docker exec "$CONTAINER" sh -c '(printf "{\"jsonrpc\":\"2.0\",\"id\":\"verify\",\"type\":\"get_state\"}\n"; sleep 3) | pi --mode rpc 2>/dev/null | head -1')
echo "$reply" | grep -q '"id":"verify"' || fail "pi rpc round-trip failed: $reply"
pass "pi rpc responded: $reply"

echo
echo "Spike B verification passed for $TAG"
