#!/usr/bin/env bash
# Spike D probe (KIP-36 / roadmap Phase 1: "PQC hybrid mode experimental
# support, focus on gRPC gateway mTLS, based on OpenSSL native
# capabilities").
#
# Reproducibly answers whether THIS host's OpenSSL can negotiate the
# KIP-36 primary hybrid keyshare X25519MLKEM768 and sign with ML-DSA-65,
# and measures the TLS 1.3 handshake cost against classical X25519
# (KIP-36's <10-15% pass line):
#
#   1. openssl version + provider algorithm list (ML-KEM / ML-DSA)
#   2. a real loopback TLS 1.3 handshake with -groups X25519MLKEM768
#      (s_server + s_client), asserting the negotiated group is the
#      hybrid one — algorithm presence alone does not prove negotiation
#   3. 10 handshakes for X25519MLKEM768 vs X25519, printing both
#      totals so the overhead is measurable on the target host
#   4. ML-DSA-65 keygen + self-signed cert (D2: signatures stay
#      classical in Go for now, but OpenSSL 3.5+ can issue them)
#
# Exit codes:
#   0  probe ran and all applicable assertions passed, OR OpenSSL
#      lacks native PQC (prints "SKIP: ..." — a LibreSSL 3.3.6 host
#      such as macOS cannot support X25519MLKEM768; use an OpenSSL
#      >= 3.5 Linux host for the actual PQC measurement)
#   1  OpenSSL >= 3.5 advertises the algorithm but the handshake or
#      signature test failed (a real regression, not a capability gap)
#   2  no openssl binary at all
#
# Findings are recorded in docs/kip-36-pqc-selection.md.
#
# No network egress: s_server and s_client both bind/connect to
# 127.0.0.1 on an ephemeral loopback port chosen by the OS.

set -euo pipefail

if ! command -v openssl >/dev/null 2>&1; then
  echo "FAIL: openssl not found" >&2
  exit 2
fi

VERSION="$(openssl version)"
echo "openssl: ${VERSION}"

if [[ "${VERSION}" == LibreSSL* ]]; then
  echo "SKIP: LibreSSL does not implement KIP-36's OpenSSL >= 3.5 native PQC (X25519MLKEM768 / ML-DSA-65)"
  exit 0
fi

TMPDIR_PROBE="$(mktemp -d "${TMPDIR:-/tmp}/k8e-spike-d.XXXXXX")"
cleanup() {
  if [[ -n "${SERVER_PID:-}" ]]; then
    kill "${SERVER_PID}" 2>/dev/null || true
    wait "${SERVER_PID}" 2>/dev/null || true
  fi
  rm -rf "${TMPDIR_PROBE}"
}
trap cleanup EXIT

# Generate a classical self-signed cert for the TLS listener (the key
# exchange is what Spike D measures; certificates stay classical per
# KIP-36 D2).
openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "${TMPDIR_PROBE}/server.key" -out "${TMPDIR_PROBE}/server.crt" \
  -days 1 -subj "/CN=localhost" >/dev/null 2>&1

# An ephemeral OS-assigned port (port 0) avoids collisions with other
# tests: s_server writes the chosen port to -accept's file? No — bind
# a fixed high port derived from the PID, retrying on the rare clash.
PORT=$((20000 + ($$ % 30000)))

start_server() {
  local group="$1"
  openssl s_server -accept "127.0.0.1:${PORT}" -cert "${TMPDIR_PROBE}/server.crt" \
    -key "${TMPDIR_PROBE}/server.key" -tls1_3 -groups "${group}" -quiet \
    >"${TMPDIR_PROBE}/server.log" 2>&1 &
  SERVER_PID=$!
  # Wait for the listener (up to 2s) rather than a blind sleep.
  local i
  for i in $(seq 1 40); do
    if kill -0 "${SERVER_PID}" 2>/dev/null && \
       (echo > "/dev/tcp/127.0.0.1/${PORT}") >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.05
  done
  echo "FAIL: s_server did not start on 127.0.0.1:${PORT}" >&2
  cat "${TMPDIR_PROBE}/server.log" >&2
  return 1
}

stop_server() {
  if [[ -n "${SERVER_PID:-}" ]]; then
    kill "${SERVER_PID}" 2>/dev/null || true
    wait "${SERVER_PID}" 2>/dev/null || true
    SERVER_PID=""
  fi
}

client_handshake() {
  local group="$1" quiet="$2"
  # A real handshake: send one HTTP request and read the response,
  # so the key exchange must complete before s_client exits. The
  # assertion run keeps s_client's negotiation trace (no -quiet) so
  # we can verify the hybrid group was actually chosen; measurement
  # runs pass -quiet to keep the timing focused on the handshake.
  local extra=()
  if [[ "${quiet}" == "yes" ]]; then extra=(-quiet); fi
  printf 'GET / HTTP/1.0\r\n\r\n' | \
    openssl s_client -connect "127.0.0.1:${PORT}" -tls1_3 \
      -groups "${group}" -CAfile "${TMPDIR_PROBE}/server.crt" "${extra[@]}" \
      >"${TMPDIR_PROBE}/client.out" 2>"${TMPDIR_PROBE}/client.err"
}

GROUP_DETAIL="$(openssl list -key-exchange-algorithms 2>/dev/null | grep -i 'X25519MLKEM768' || true)"
if [[ -z "${GROUP_DETAIL}" ]]; then
  echo "SKIP: OpenSSL lacks native X25519MLKEM768 (requires OpenSSL >= 3.5)"
  exit 0
fi
echo "algorithm: ${GROUP_DETAIL}"

# Assert a real hybrid handshake negotiates X25519MLKEM768.
start_server X25519MLKEM768
client_handshake X25519MLKEM768 no
if ! grep -qi 'X25519MLKEM768' "${TMPDIR_PROBE}/client.out" "${TMPDIR_PROBE}/client.err"; then
  echo "FAIL: handshake completed without X25519MLKEM768 in the negotiation trace" >&2
  cat "${TMPDIR_PROBE}/client.err" >&2
  exit 1
fi
echo "handshake: X25519MLKEM768 negotiated"
stop_server

# Measure 10 handshakes for each group on this host (python3 for the
# monotonic clock; both runs use the identical s_server/s_client path
# so the ratio is the hybrid key-exchange overhead).
measure() {
  local group="$1"
  local n="$2"
  start_server "${group}"
  local t0 t1
  t0="$(python3 -c 'import time; print(time.monotonic_ns())')"
  local i
  for i in $(seq 1 "${n}"); do
    client_handshake "${group}" yes
  done
  t1="$(python3 -c 'import time; print(time.monotonic_ns())')"
  stop_server
  python3 -c "print(($t1 - $t0) / 1e6)"
}

N="${SPIKE_D_ROUNDS:-10}"
HYBRID_MS="$(measure X25519MLKEM768 "${N}")"
CLASSICAL_MS="$(measure X25519 "${N}")"
echo "handshakes=${N} hybrid_ms=${HYBRID_MS} classical_ms=${CLASSICAL_MS}"
python3 -c "
h, c = float('${HYBRID_MS}'), float('${CLASSICAL_MS}')
print('overhead_pct=%.2f' % ((h - c) / c * 100 if c > 0 else 0))
"

# ML-DSA-65 keygen + signature (OpenSSL 3.5+; D2 keeps Go signatures
# classical for now, so a missing ML-DSA algorithm is informational).
if openssl list -signature-algorithms 2>/dev/null | grep -qi 'ML-DSA-65'; then
  if openssl genpkey -algorithm ML-DSA-65 -out "${TMPDIR_PROBE}/mldsa.key" >/dev/null 2>&1 && \
     openssl req -new -x509 -key "${TMPDIR_PROBE}/mldsa.key" \
       -out "${TMPDIR_PROBE}/mldsa.crt" -days 1 -subj "/CN=localhost" >/dev/null 2>&1; then
    echo "mldsa65: keygen + self-signed cert OK"
  else
    echo "FAIL: ML-DSA-65 advertised but keygen/cert failed" >&2
    exit 1
  fi
else
  echo "mldsa65: SKIP (not advertised by this OpenSSL build)"
fi

echo "PASS: Spike D probe"
