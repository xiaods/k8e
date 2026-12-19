#!/usr/bin/env bash
# Spike A probe (KIP-35 Phase 0): standalone gVisor sandbox — no Kubernetes.
#
# Proves on a Linux host (or a Linux VM such as OrbStack) that runsc
# launches gVisor sandboxes with no Kubernetes involved, and records the
# host prerequisites the standalone Worker must ship against:
#
#   1. privileged probe container + dedicated containerd state volume
#      (nested overlayfs-on-overlayfs is refused by the kernel)
#   2. gVisor from the GitHub release tarball (runsc +
#      containerd-shim-runsc-v1 + gvisor-bin). ARCH MUST MATCH the host:
#      x86_64 binaries on an ARM host under Rosetta die with
#      "cannot open pidfd: function not implemented" (Rosetta does not
#      translate pidfd_open).
#   3. cgroup v2 "no internal processes" constraint: runsc enables
#      subtree controllers in the current cgroup, which fails while any
#      process sits in it. Every shell in this script moves itself into a
#      child cgroup first. On a systemd host this is automatic; nested
#      containers need the dance.
#   4. runsc's networking shells out to iproute2 + iptables on the host.
#   5. `runsc do /bin/echo` — the end-to-end proof (sandbox + veth +
#      MASQUERADE + exec + output).
#
# Findings are recorded in docs/kip-35-sandbox-core-service-workbench.md.
# The containerd-shim path (ctr run --runtime io.containerd.runsc.v1) is
# flaky inside this NESTED probe (docker-in-docker cgroup/stdio quirks);
# validate it on a real Linux host with hack/e2e before wiring the Worker.

set -euo pipefail

GV_VERSION="${GV_VERSION:-release-20261214.0}"
PROBE="${PROBE:-spikea}"
IMG="${IMG:-alpine:latest}"

command -v docker >/dev/null || { echo "docker not available" >&2; exit 1; }

# Refuse to touch a container this probe did not create.
if docker container inspect "$PROBE" > /dev/null 2>&1; then
  echo "container '$PROBE' already exists; choose another PROBE name" >&2
  exit 1
fi

# Dedicated volume (derived from PROBE) and a dedicated bridge network:
# two overlapping runs get separate containerd stores (bbolt takes an
# exclusive lock on meta.db), and runsc's host-side networking changes
# (ip_forward etc.) stay inside the probe's own namespace instead of the
# Docker host's.
VOL="$PROBE-containerd"
NET="$PROBE-net"
docker volume create "$VOL" > /dev/null
docker network create "$NET" > /dev/null 2>&1 || true

docker run -d --name "$PROBE" --privileged --network "$NET" \
  -v "$VOL":/var/lib/containerd \
  "$IMG" sleep 3600 > /dev/null
trap 'docker rm -f "$PROBE" > /dev/null 2>&1 || true; docker network rm "$NET" > /dev/null 2>&1 || true' EXIT

# probe() runs its argument with errexit so a failed pull/ctr does not
# let the following commands report a false PASSED.
probe() { docker exec "$PROBE" sh -ec "$1"; }

echo "== installing containerd + gVisor (arch detected inside the VM)"
probe '
  case "$(uname -m)" in
    x86_64) GV_ARCH=x86_64 ;;
    aarch64) GV_ARCH=aarch64 ;;
    *) echo "unsupported arch: $(uname -m)" >&2; exit 1 ;;
  esac
  echo "VM arch: $(uname -m) -> gVisor $GV_ARCH ('"$GV_VERSION"')"
  apk add --no-cache containerd containerd-ctr curl zstd iproute2 iptables > /dev/null
  curl -fsSL "https://github.com/gvisor/gvisor/releases/download/'"$GV_VERSION"'/gvisor-$GV_ARCH.tar.zstd" -o /tmp/gvisor.tar.zstd
  cd /tmp && zstd -d -f gvisor.tar.zstd && tar -xf gvisor.tar
  mv runsc containerd-shim-runsc-v1 /usr/local/bin/
  mv gvisor-bin /usr/local/bin/
  runsc --version
'

echo "== cgroup v2: park every process in a child cgroup"
probe '
  mkdir -p /sys/fs/cgroup/init
  for pid in $(ls /proc | grep -E "^[0-9]+$"); do
    echo "$pid" > /sys/fs/cgroup/init/cgroup.procs 2>/dev/null || true
  done
  echo "root cgroup processes: $(wc -l < /sys/fs/cgroup/cgroup.procs)"
'

echo "== starting containerd (from the child cgroup)"
probe '
  echo $$ > /sys/fs/cgroup/init/cgroup.procs
  (containerd > /tmp/containerd.log 2>&1 &)
  sleep 3
  ctr version | grep -q Server || { cat /tmp/containerd.log; exit 1; }
  ctr image pull docker.io/library/busybox:latest > /dev/null
  echo "busybox image pulled"
'

echo "== PROOF: gVisor sandbox, no Kubernetes — runsc do /bin/echo"
probe '
  echo $$ > /sys/fs/cgroup/init/cgroup.procs
  cd /bundle 2>/dev/null || mkdir -p /bundle && cd /bundle
  runsc do /bin/echo hello-from-gvisor-standalone
'

echo
echo "Spike A probe PASSED: gVisor sandbox runs standalone (no Kubernetes)."
echo "Host prerequisites recorded: arch-matched gVisor build, cgroup v2"
echo "delegation (no internal processes), iproute2 + iptables on the host."
