#!/usr/bin/env bash
# Spike C probe (KIP-35 Phase 0): gVisor checkpoint/restore — the
# suspend/resume path behind the roadmap's Actor-Worker pillar (pillar 2:
# "sub-second suspend/resume", same-node resume target P95 < 500-800ms).
#
# Flow (all inside a privileged probe container, no Kubernetes):
#   1. install containerd + gVisor (arch-matched release tarball)
#   2. cgroup v2 dance (see spike-a-standalone-probe.sh)
#   3. run a heartbeat sandbox: /bin/sh appends tick-N to /tmp/heartbeat
#      every second (tmpfs inside the sandbox)
#   4. `runsc checkpoint -image-path ...` — saves memory + state, then
#      stops the container (the Actor-suspend model: state on disk, no
#      compute held)
#   5. `runsc restore -detach ...` into a NEW container from the same
#      bundle; poll until the heartbeat advances past the checkpoint point
#      — that delta is the measured checkpoint->app-resumed latency
#
# Findings recorded in docs/kip-35-sandbox-core-service-workbench.md.
# NOTE: the latency number from this probe is for a minimal sandbox
# (~300KB memory image). Real Agent sandboxes carry GBs; the P95 target
# needs the benchmark suite on a real Linux host.

set -euo pipefail

GV_VERSION="${GV_VERSION:-release-20261214.0}"
PROBE="${PROBE:-spikec}"
IMG="${IMG:-alpine:latest}"

command -v docker >/dev/null || { echo "docker not available" >&2; exit 1; }

docker rm -f "$PROBE" > /dev/null 2>&1 || true
docker run -d --name "$PROBE" --privileged --network host \
  -v spikec-containerd:/var/lib/containerd \
  "$IMG" sleep 3600 > /dev/null
trap 'docker rm -f "$PROBE" > /dev/null 2>&1 || true' EXIT

probe() { docker exec "$PROBE" sh -c "$1"; }

echo "== installing containerd + gVisor (arch detected inside the VM)"
probe '
  case "$(uname -m)" in
    x86_64) GV_ARCH=x86_64 ;;
    aarch64) GV_ARCH=aarch64 ;;
    *) echo "unsupported arch: $(uname -m)" >&2; exit 1 ;;
  esac
  apk add --no-cache containerd containerd-ctr curl zstd iproute2 iptables > /dev/null
  curl -fsSL "https://github.com/gvisor/gvisor/releases/download/'"$GV_VERSION"'/gvisor-$GV_ARCH.tar.zstd" -o /tmp/gvisor.tar.zstd
  cd /tmp && zstd -d -f gvisor.tar.zstd && tar -xf gvisor.tar
  mv runsc containerd-shim-runsc-v1 /usr/local/bin/
  mv gvisor-bin /usr/local/bin/
  runsc --version | head -1
'

echo "== cgroup v2: park every process in a child cgroup"
probe '
  mkdir -p /sys/fs/cgroup/init
  for pid in $(ls /proc | grep -E "^[0-9]+$"); do
    echo "$pid" > /sys/fs/cgroup/init/cgroup.procs 2>/dev/null || true
  done
'

echo "== heartbeat sandbox bundle"
docker create --name spikec-rootfs busybox:latest > /dev/null 2>&1 || true
docker export spikec-rootfs -o /tmp/spikec-rootfs.tar
docker rm spikec-rootfs > /dev/null 2>&1 || true
docker cp /tmp/spikec-rootfs.tar "$PROBE":/tmp/rootfs.tar
probe '
  mkdir -p /bundle/rootfs && tar -xf /tmp/rootfs.tar -C /bundle/rootfs
  cat > /bundle/config.json << EOF
{
  "ociVersion": "1.0.1",
  "process": {
    "terminal": false,
    "user": {"uid": 0, "gid": 0},
    "args": ["/bin/sh", "-c", "i=0; while true; do echo tick-\$i >> /tmp/heartbeat; i=\$((i+1)); sleep 1; done"],
    "env": ["PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin", "TERM=xterm"],
    "cwd": "/"
  },
  "root": {"path": "rootfs", "readonly": false},
  "hostname": "spike-c",
  "linux": {}
}
EOF
  echo "bundle ready"
'

echo "== starting the heartbeat sandbox"
probe '
  echo $$ > /sys/fs/cgroup/init/cgroup.procs
  cd /bundle
  # the containerd state volume persists across probe runs — clear stale
  # containers with the fixed names first
  runsc delete hb-1 2>/dev/null || true
  runsc delete hb-2 2>/dev/null || true
  runsc create hb-1
  runsc start hb-1 > /dev/null 2>&1 &
  for i in $(seq 1 30); do
    st=$(runsc list 2>/dev/null | grep "^hb-1 " | awk "{print \$3}")
    echo "poll $i: st=[$st]"
    if [ "$st" = "running" ]; then break; fi
    sleep 0.5
  done
  [ "$st" = "running" ] || { runsc list; exit 1; }
  sleep 3
  ticks=0
  for i in $(seq 1 20); do
    ticks=$(timeout 5 runsc exec hb-1 /bin/sh -c "wc -l < /tmp/heartbeat" 2>/dev/null || true)
    if [ -n "$ticks" ] && [ "$ticks" -gt 0 ] 2>/dev/null; then break; fi
    sleep 0.5
  done
  echo "$ticks" > /tmp/ticks-before
  echo "heartbeat ticks before checkpoint: $ticks"
'

echo "== checkpoint (Actor suspend: state to disk, container stops)"
probe '
  echo $$ > /sys/fs/cgroup/init/cgroup.procs
  cd /bundle
  time runsc checkpoint -image-path /tmp/ckpt hb-1
  ls -la /tmp/ckpt/
  runsc list | grep "^hb-1 " || true
'

echo "== restore (Actor resume on a fresh container) + latency"
probe '
  echo $$ > /sys/fs/cgroup/init/cgroup.procs
  cd /bundle
  before=$(cat /tmp/ticks-before)
  start=$(date +%s%N)
  runsc restore -detach -image-path /tmp/ckpt -bundle /bundle hb-2 > /tmp/restore.log 2>&1 &
  for i in $(seq 1 200); do
    now=$(runsc exec hb-2 /bin/sh -c "wc -l < /tmp/heartbeat" 2>/dev/null || echo 0)
    if [ "$now" -gt "$before" ] 2>/dev/null; then break; fi
    sleep 0.05
  done
  end=$(date +%s%N)
  echo "RESULT: checkpoint -> app resumed = $(( (end - start) / 1000000 )) ms (ticks $before -> $now)"
  [ "$now" -gt "$before" ] || { echo "state continuity FAILED" >&2; exit 1; }
'

echo
echo "Spike C probe PASSED: checkpoint/restore is state-continuous and fast"
echo "for a minimal sandbox. Real-sandbox P95 numbers: benchmark on a real"
echo "Linux host (roadmap pillar 2)."
