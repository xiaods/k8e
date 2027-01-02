#!/usr/bin/env bash
# Spike D probe (KIP-36 / roadmap Phase 1: "PQC hybrid mode experimental
# support, focus on gRPC gateway mTLS, based on OpenSSL native
# capabilities").
#
# Reproducibly answers whether THIS host's OpenSSL can negotiate the
# KIP-36 primary hybrid keyshare (X25519MLKEM768) and sign with
# ML-DSA-65, and measures the TLS 1.3 handshake cost against classical
# X25519 (KIP-36's <10-15% pass line):
#
#   1. openssl version + whether the native ML-KEM/ML-DSA provider is
#      advertised
#   2. a real loopback TLS 1.3 handshake with -groups X25519MLKEM768
#      (s_server + s_client), asserting the negotiated group is the
#      hybrid one — algorithm presence alone does not prove negotiation
#   3. N handshakes (default 10) for the hybrid group vs X25519,
#      printing both totals and the overhead percentage against the
#      pass line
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
# 127.0.0.1 on a loopback port derived from the PID (retried on a
# clash).

set -euo pipefail

HYBRID_GROUP="X25519MLKEM768"
CLASSICAL_GROUP="X25519"

if ! command -v openssl >/dev/null 2>&1; then
  echo "FAIL: openssl not found" >&2
  exit 2
fi

VERSION="$(openssl version)"
echo "openssl: ${VERSION}"

if [[ "${VERSION}" == LibreSSL* ]]; then
  echo "SKIP: LibreSSL does not implement KIP-36's OpenSSL >= 3.5 native PQC (${HYBRID_GROUP} / ML-DSA-65)"
  exit 0
fi

# Capability check BEFORE any temp file or cert work: a host whose
# OpenSSL predates 3.5 has nothing to measure.
GROUP_DETAIL="$(openssl list -key-exchange-algorithms 2>/dev/null | grep -i "${HYBRID_GROUP}" || true)"
if [[ -z "${GROUP_DETAIL}" ]]; then
  echo "SKIP: OpenSSL lacks native ${HYBRID_GROUP} (requires OpenSSL >= 3.5)"
  exit 0
fi
echo "algorithm: ${GROUP_DETAIL}"

# Nanosecond clock via date (the spike-c convention — no python3
# dependency). Linux GNU date prints 19 digits; a date without %N
# (macOS) yields a literal N and is rejected.
NOW_NS() { date +%s%N; }
if ! NOW_NS | grep -qE '^[0-9]{19}$'; then
  echo "FAIL: date lacks nanosecond precision (need GNU date; run on Linux)" >&2
  exit 1
fi

TMPDIR_PROBE="$(mktemp -d "${TMPDIR:-/tmp}/k8e-spike-d.XXXXXX")"
SERVER_PID=""
cleanup() {
  if [[ -n "${SERVER_PID}" ]]; then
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

# A PID-derived loopback port, retried on a clash (up to 8 attempts).
find_port() {
  local attempt base
  for attempt in 0 1 2 3 4 5 6 7; do
    base=$(( 20000 + ( ($$ + attempt * 997) % 30000 ) ))
    if ! (exec 3<>"/dev/tcp/127.0.0.1/${base}") 2>/dev/null; then
      PORT="${base}"
      return 0
    fi
  done
  echo "FAIL: no free loopback port" >&2
  return 1
}

start_server() {
  local group="$1"
  find_port
  openssl s_server -accept "127.0.0.1:${PORT}" -cert "${TMPDIR_PROBE}/server.crt" \
    -key "${TMPDIR_PROBE}/server.key" -tls1_3 -groups "${group}" -quiet \
    >"${TMPDIR_PROBE}/server.log" 2>&1 &
  SERVER_PID=$!
  # Wait for the listener (up to 2s) rather than a blind sleep.
  local i
  for i in $(seq 1 40); do
    if ! kill -0 "${SERVER_PID}" 2>/dev/null; then
      echo "FAIL: s_server exited before listening" >&2
      cat "${TMPDIR_PROBE}/server.log" >&2
      return 1
    fi
    if (exec 3<>"/dev/tcp/127.0.0.1/${PORT}") 2>/dev/null; then
      return 0
    fi
    sleep 0.05
  done
  echo "FAIL: s_server did not start on 127.0.0.1:${PORT}" >&2
  cat "${TMPDIR_PROBE}/server.log" >&2
  return 1
}

stop_server() {
  if [[ -n "${SERVER_PID}" ]]; then
    kill "${SERVER_PID}" 2>/dev/null || true
    wait "${SERVER_PID}" 2>/dev/null || true
    SERVER_PID=""
  fi
}

client_handshake() {
  local group="$1" quiet="$2"
  # -no_ign_eof is REQUIRED: without it, -quiet implies -ign_eof, the
  # piped request hits EOF without closing, and s_client waits for the
  # server forever (s_server never closes the socket). The assertion
  # run keeps the negotiation trace (no -quiet) so the hybrid group
  # can be verified; measurement runs pass -quiet.
  local args=(-connect "127.0.0.1:${PORT}" -tls1_3 -groups "${group}"
              -CAfile "${TMPDIR_PROBE}/server.crt" -no_ign_eof)
  if [[ "${quiet}" == "yes" ]]; then
    args+=(-quiet)
  fi
  printf 'GET / HTTP/1.0\r\n\r\n' | \
    timeout 10 openssl s_client "${args[@]}" \
      >"${TMPDIR_PROBE}/client.out" 2>"${TMPDIR_PROBE}/client.err"
}

# Assert a real hybrid handshake negotiates the hybrid group.
start_server "${HYBRID_GROUP}"
if ! client_handshake "${HYBRID_GROUP}" no; then
  echo "FAIL: hybrid handshake failed" >&2
  cat "${TMPDIR_PROBE}/client.err" >&2
  exit 1
fi
if ! grep -qi "${HYBRID_GROUP}" "${TMPDIR_PROBE}/client.out" "${TMPDIR_PROBE}/client.err"; then
  echo "FAIL: handshake completed without ${HYBRID_GROUP} in the negotiation trace" >&2
  cat "${TMPDIR_PROBE}/client.err" >&2
  exit 1
fi
echo "handshake: ${HYBRID_GROUP} negotiated"
stop_server

# Measure N handshakes for each group on this host (identical
# s_server/s_client path, so the ratio is the key-exchange overhead).
measure_ms() {
  local group="$1"
  local n="$2"
  start_server "${group}"
  local t0 t1
  t0="$(NOW_NS)"
  local i
  for i in $(seq 1 "${n}"); do
    client_handshake "${group}" yes
  done
  t1="$(NOW_NS)"
  stop_server
  # Integer ms (no awk rounding surprises).
  echo $(( (t1 - t0) / 1000000 ))
}

N="${SPIKE_D_ROUNDS:-10}"
HYBRID_MS="$(measure_ms "${HYBRID_GROUP}" "${N}")"
CLASSICAL_MS="$(measure_ms "${CLASSICAL_GROUP}" "${N}")"
echo "handshakes=${N} hybrid_ms=${HYBRID_MS} classical_ms=${CLASSICAL_MS}"
if [[ "${CLASSICAL_MS}" -gt 0 ]]; then
  OVERHEAD_PCT=$(( (HYBRID_MS - CLASSICAL_MS) * 100 / CLASSICAL_MS ))
  echo "overhead_pct=${OVERHEAD_PCT} (KIP-36 pass line: <10-15%)"
  if [[ "${OVERHEAD_PCT}" -ge 15 ]]; then
    echo "NOTE: measured overhead >= 15% on this host — over the KIP-36 pass line"
  fi
fi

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
