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
#      bundle; poll until the heartbeat produces a POST-restore tick
#      (pre-restore ticks can exist in the saved image — the measured
#      delta is from the first running baseline to the next observed tick)
#
# Findings recorded in docs/kip-35-sandbox-core-service-workbench.md.
# The timing below excludes restore startup. Measuring the P95 restore
# target requires the benchmark suite on a real Linux host.

set -euo pipefail

GV_VERSION="${GV_VERSION:-release-20261214.0}"
PROBE="${PROBE:-spikec}"
IMG="${IMG:-alpine:latest}"

command -v docker >/dev/null || { echo "docker not available" >&2; exit 1; }

container_names=$(docker container ls -a --format '{{.Names}}')
if grep -Fxq -- "$PROBE" <<< "$container_names"; then
  echo "container $PROBE already exists; choose a different PROBE name" >&2
  exit 1
fi

probe_id=""
rootfs_id=""
scratch_dir=$(mktemp -d "${TMPDIR:-/tmp}/spikec-rootfs.XXXXXXXX")
cleanup() {
  if [ -n "$rootfs_id" ]; then docker rm -f "$rootfs_id" > /dev/null 2>&1 || true; fi
  if [ -n "$probe_id" ]; then docker rm -f "$probe_id" > /dev/null 2>&1 || true; fi
  rm -rf -- "$scratch_dir"
}
trap cleanup EXIT

probe_id=$(docker create --name "$PROBE" --privileged --network host \
  -v spikec-containerd:/var/lib/containerd \
  "$IMG" sleep 3600)
docker start "$probe_id" > /dev/null

probe() { docker exec "$probe_id" sh -ec "$1"; }

echo "== installing containerd + gVisor (arch detected inside the VM)"
probe '
  case "$(uname -m)" in
    x86_64) GV_ARCH=x86_64 ;;
    aarch64) GV_ARCH=aarch64 ;;
    *) echo "unsupported arch: $(uname -m)" >&2; exit 1 ;;
  esac
  apk add --no-cache containerd containerd-ctr curl zstd iproute2 iptables coreutils > /dev/null
  # coreutils GNU date is required for %N (nanoseconds): busybox date
  # lacks it, which would make the restore-latency measurement bogus.
  date +%s%N | grep -qE '^[0-9]{19}$' || { echo "date lacks nanosecond precision" >&2; exit 1; }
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
rootfs_id=$(docker create --name "${scratch_dir##*/}" busybox:latest)
docker export "$rootfs_id" -o "$scratch_dir/rootfs.tar"
docker cp "$scratch_dir/rootfs.tar" "$probe_id":/tmp/rootfs.tar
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
  echo "heartbeat ticks before checkpoint: $ticks"
'

echo "== checkpoint (Actor suspend: state to disk, container stops)"
probe '
  echo $$ > /sys/fs/cgroup/init/cgroup.procs
  cd /bundle
  # Checkpointing a sandbox that is still settling reports "state stopped"
  # even though list flips to running early (start is backgrounded). Wait
  # for a stable running state, then retry checkpoint a few times.
  st=""
  for i in $(seq 1 40); do
    st=$(runsc list 2>/dev/null | grep "^hb-1 " | awk "{print \$3}")
    [ "$st" = "running" ] && break
    sleep 0.5
  done
  [ "$st" = "running" ] || { runsc list; exit 1; }
  sleep 2
  ok=0
  for attempt in 1 2 3; do
    if runsc checkpoint -image-path /tmp/ckpt hb-1; then ok=1; break; fi
    echo "checkpoint attempt $attempt failed; state now:"
    runsc list | head -3
    sleep 2
    st=$(runsc list 2>/dev/null | grep "^hb-1 " | awk "{print \$3}")
    [ "$st" = "running" ] || { echo "hb-1 not running; aborting" >&2; exit 1; }
  done
  [ "$ok" = "1" ] || { echo "checkpoint failed after retries" >&2; exit 1; }
  ls -la /tmp/ckpt/ | head -5
  runsc list | grep "^hb-1 " || true
'

echo "== restore (Actor resume on a fresh container) + latency"
probe '
  echo $$ > /sys/fs/cgroup/init/cgroup.procs
  cd /bundle
  # Sample the count while hb-2 is running, then require it to grow.
  # The initial count may already include ticks saved in the checkpoint.
  runsc restore -detach -image-path /tmp/ckpt -bundle /bundle hb-2 > /tmp/restore.log 2>&1 &
  for i in $(seq 1 200); do
    now=$(runsc exec hb-2 /bin/sh -c "wc -l < /tmp/heartbeat" 2>/dev/null || echo 0)
    st=$(runsc list 2>/dev/null | awk "\$1 == \"hb-2\" {print \$3}")
    if [ "$st" = "running" ] && [ "$now" -gt 0 ] 2>/dev/null; then break; fi
    sleep 0.05
  done
  if [ "$st" != "running" ] || ! [ "$now" -gt 0 ] 2>/dev/null; then
    echo "restore did not get hb-2 running with a positive heartbeat count" >&2
    cat /tmp/restore.log >&2
    exit 1
  fi
  start=$(date +%s%N)
  saved=$now
  for i in $(seq 1 200); do
    now=$(runsc exec hb-2 /bin/sh -c "wc -l < /tmp/heartbeat" 2>/dev/null || echo "$saved")
    if [ "$now" -gt "$saved" ] 2>/dev/null; then break; fi
    sleep 0.05
  done
  end=$(date +%s%N)
  # Only report milliseconds from genuinely nanosecond-precision
  # timestamps (19 digits); a truncated date would print a fake 0 ms.
  if ! echo "$start$end" | grep -qE '^[0-9]{38}$'; then
    echo "RESULT: timestamp precision insufficient (start=[$start] end=[$end]); latency not measured" >&2
    exit 1
  fi
  # A wall-clock step backwards would make the latency negative; fail
  # loudly instead of printing a bogus number.
  if [ "$end" -lt "$start" ]; then
    echo "RESULT: end timestamp precedes start (start=$start end=$end); latency not measured" >&2
    exit 1
  fi
  echo "RESULT: running baseline -> next observed heartbeat = $(( (end - start) / 1000000 )) ms (ticks $saved -> $now)"
  [ "$now" -gt "$saved" ] || { echo "heartbeat FAILED: no post-restore tick" >&2; exit 1; }
'

echo
echo "Spike C probe PASSED: the heartbeat file grew after restore."
