# KIP-36: PQC algorithm selection and crypto agility

| | |
|---|---|
| Status | Draft |
| Created | 2026-12-19 |
| Roadmap | [roadmap-sandbox-2.0.md](roadmap-sandbox-2.0.md) §PQC — pillar 7 Phase 0 item |
| Requires | — |

## Summary

Selects the post-quantum cryptography (PQC) algorithms and adoption order
for k8e Sandbox 2.0, per the roadmap's explicit constraints:

- NIST-standardized algorithms, hybrid mode first (classical + PQC)
- PQC must work for mTLS (mutual TLS)
- Merkle Tree certificates must be supported
- The OQS provider is forbidden (test-only use)
- Must be based on OpenSSL native PQC capabilities

The selection, verified against the shipped state of each runtime (see
[Implementation status matrix](#implementation-status-matrix-verified-2026-12-19)):

| Cryptographic role | Selection | Status |
|---|---|---|
| Key exchange (all mTLS) | **X25519MLKEM768** (primary), SecP256r1MLKEM768 (NIST-curve variant), SecP384r1MLKEM1024 (high-value links) | Available now: Go 1.24+ and OpenSSL 3.5+ default-on; Zig std.crypto primitives |
| Signatures (cert chains) | **ECDSA P-256 now → ML-DSA-65 when the stack supports it** (hybrid-first: quantum-safe key exchange today, PQC signatures later) | Go crypto/tls has **no ML-DSA certificates** through Go 1.26; OpenSSL 3.5+ does |
| Root/offline CA (optional) | SLH-DSA-SHA2-128f (stateless, conservative) | OpenSSL 3.5+ only |
| Symmetric / at rest | AES-256-GCM, SHA-384 (TLS 1.3 defaults) — already quantum-resistant | No change needed |
| Merkle Tree certificates | **Seam now, adopt when RFC** — IETF draft-ietf-plants-merkle-tree-certs (WG adopted, rev 09) | Draft, not standardized |

Ordering rationale: the harvest-now-decrypt-later threat targets
*confidentiality* (key exchange) — recorded traffic can be decrypted once a
quantum computer exists. *Authenticity* (signatures) can be rotated later
without retroactive compromise. So hybrid key exchange ships first
(Phase 1), PQC certificate chains second (Phase 2), Merkle Tree certs last
(Phase 3, post-RFC).

## Implementation status matrix (verified 2026-12-19)

Facts this selection stands on, each checked against primary sources.

### OpenSSL ≥ 3.5 (April 2025) — native PQC, no OQS

- Default provider ships **ML-KEM, ML-DSA, SLH-DSA** (NEWS.md: "Support for
  PQC algorithms (ML-KEM, ML-DSA and SLH-DSA)").
- Default TLS keyshares offer **X25519MLKEM768 and X25519** — hybrid is the
  out-of-the-box behavior.
- OpenSSL 3.6 adds ECH (RFC 9849), `curveSM2MLKEM768`, ML-DSA-MU digest;
  OpenSSL 4.0 (April 2026) continues the line.
- Composite signature algorithms fetchable directly (3.6).
- **No OQS provider involved anywhere.** This satisfies the roadmap's
  "OpenSSL native PQC" and "OQS forbidden" constraints with zero extra
  dependencies.

### Go (the gRPC gateway, MCP adapter, CLI)

| Go version | PQC capability |
|---|---|
| 1.24 | `crypto/mlkem` (ML-KEM-768/1024, FIPS 203); `crypto/tls` **X25519MLKEM768 enabled by default** when `CurvePreferences` is nil (`GODEBUG=tlsmlkem=0` reverts) |
| 1.25 | FIPS 140-3 mode allows Ed25519 + X25519MLKEM768 |
| 1.26 | `crypto/hpke` (RFC 9180) with PQ hybrid KEMs; SecP256r1MLKEM768 + SecP384r1MLKEM1024 default-on; ML-KEM ~18% faster; `crypto/mlkem/mlkemtest` for KATs |

**Gap: Go `crypto/tls` has no ML-DSA/SLH-DSA certificate support through
Go 1.26** (not in any release notes 1.24–1.26). Go surfaces can do
quantum-safe key exchange today but must keep classical certificate
signatures until Go lands PQC certs.

### Zig (sandboxcore, sandboxd)

- `std.crypto.ml_kem.nist.MLKem512/768/1024` (FIPS 203) and the legacy
  `d00` Kyber variants.
- `std.crypto.ml_dsa.MLDSA44/65/87` (FIPS 204).
- `std.crypto.hybrid_kem` (CFRG draft concrete hybrid KEMs).
- **No TLS stack in Zig std** — TLS termination for the core service (if
  ever needed) must link OpenSSL or sit behind the gateway. The primitives
  are ready the day a need exists.

### Merkle Tree Certificates

- IETF **draft-ietf-plants-merkle-tree-certs**, revision 09, updated
  2026-12-11 — WG-adopted, **not yet an RFC**. The roadmap requires
  "support", which at draft stage means: design the seam, don't hard-depend.

## Algorithm selections

### Key exchange — hybrid, immediate

| Group | Use |
|---|---|
| `X25519MLKEM768` | Default hybrid group (general deployment class; gateway mTLS, client↔gateway, control-plane internal) |
| `SecP256r1MLKEM768` | Where NIST-curve compliance is demanded (FIPS-mode environments) |
| `SecP384r1MLKEM1024` | High-value long-lived links (CA-issuance channel, snapshot sync) |

Current behavior (verified 2026-12-19): no Go code in k8e sets
`CurvePreferences`, and `--sandbox-pqc` is not implemented — so the
gateway and Go clients inherit Go 1.26's default group selection,
which **already offers X25519MLKEM768** alongside classical groups.
The roadmap's off-by-default posture is therefore not today's
behavior; D1 below asks approvers to decide whether to introduce an
explicit classical-only pin. Pure classical `X25519` remains in the
offered set for rollback compatibility with classical-only peers
(and TLS 1.2, which cannot negotiate the TLS-1.3-only hybrid group);
it is dropped from the *preferred* position once PQC mode is stable,
not from the list.

### Signatures — hybrid-first sequencing

1. **Phase 1 (now): ECDSA P-256** certificates + hybrid key exchange.
   This is the roadmap's "hybrid mode first, preserving compatibility":
   the session keys are already quantum-safe; certificate forgery is not a
   retroactive threat.
2. **Phase 2: ML-DSA-65** for certificate chains on OpenSSL-terminated
   surfaces (CLI cert tooling `pkg/cert`, any OpenSSL-linked TLS endpoint).
   Go surfaces migrate when `crypto/tls` ships ML-DSA certificates.
   That switch is **code, not configuration**: k8e's certificate code
   is typed to ECDSA throughout — `ensureCA` returns
   `*ecdsa.PrivateKey` and `generateCA`/`ensureServerCert` call
   `ecdsa.GenerateKey` (`pkg/sandboxmatrix/grpc/cert.go`),
   `signClientCert` takes `caKey *ecdsa.PrivateKey`,
   `pemEncodeECPrivateKey` marshals only EC keys, and the client
   mirrors the types (`createCSR` takes `*ecdsa.PrivateKey`,
   `loadClientKey` parses EC keys in `pkg/sandbox/client/client.go`).
   Migration therefore replaces key generation and key types, PEM
   encoding, CSR creation, and CA loading, and adds the TLS
   signature-algorithm configuration (no such option is set today).
3. **Root/offline CA option: SLH-DSA-SHA2-128f** for the long-lived root
   where stateful-key-opsec (XMSS) is unwanted. Off by default.

### Symmetric — no change, stated explicitly

TLS 1.3's AES-256-GCM + SHA-384 and the 64-hex API keys (hashed/verified
with SHA-256, stored in the `sandbox-apikeys` Secret) are already
quantum-resistant: Grover's algorithm halves effective key length, and
256-bit symmetric keys remain safe. **No PQC algorithm is inserted into
symmetric paths** — doing so would add size and risk for zero security.
"Quantum-resistant protection for API keys and session credentials" is
**planned, conditional on implementation and enablement** — the two
halves differ in today's state. (a) Transport: hybrid key exchange
**can already negotiate today** — no Go config sets
`CurvePreferences`, so Go 1.26's defaults offer X25519MLKEM768 to
peers that support it (possible today, but not guaranteed for every
connection: it depends on the peer, and nothing in k8e pins or
requires it). The proposed `--sandbox-pqc` flag adds explicit control
over that existing capability; it does not create it. (b) At rest:
AES-256-GCM encryption for snapshots and persistent state does not
exist today; it is a roadmap coverage item behind the proposed
`--sandbox-encrypt-state` flag (off by default when it lands; see
D4). Whether the `sandbox-apikeys` Secret itself is covered by that
at-rest encryption is an open decision — snapshot encryption alone
does not establish it.

### Merkle Tree certificates — seam now, adoption post-RFC

The identity plane (per-Actor SPIFFE identities, roadmap pillar 7) defines
a certificate *issuance/verification* boundary:

```zig
// identity: verify(leaf, chain, now) -> identity claims
// Classic X.509 path now; Merkle Tree path when RFC ships.
```

The seam is the SPIFFE trust-domain verifier, not the TLS stack: Merkle
Tree certs replace the *transparency-log-backed issuance* model, and the
gateway's mTLS continues terminating X.509 regardless. Revocation (the
Merkle Tree model's signed validity windows) lands with the same seam.
Hard dependency deferred until draft-ietf-plants-merkle-tree-certs is an
RFC and OpenSSL/Go ship implementations.

## Crypto agility rules

1. **Negotiate, never pin at compile time**: TLS 1.3 groups and signature
   algorithms are config (`--sandbox-pqc-groups`, `--sandbox-pqc-sigalgs`),
   mirroring Go's `CurvePreferences` / `Config` fields and OpenSSL's group
   config. Flipping PQC on/off is a restart, not a rebuild.
2. **Off by default, enabled on demand** (roadmap principle). Note the
   tension: Go ≥1.24 and OpenSSL ≥3.5 enable X25519MLKEM768 **by
   default**, and k8e sets no `CurvePreferences` today, so the gateway
   already offers hybrid key exchange — the roadmap's off-by-default
   posture is aspirational, not current. D1 asks whether to introduce
   an explicit pin (`CurvePreferences: []tls.CurveID{tls.X25519, tls.CurveP256, tls.CurveP384}`,
   classical-only — P-256/P-384 retained for TLS 1.2 peers) for `--sandbox-pqc=off`, accepting that this is new
   behavior, not a description of the status quo. When enabled, the
   hybrid groups are offered with classical fallbacks retained; Go
   selects by its internal preference order (list order is ignored),
   so the rollout restricts the allowed set per deployment class
   (see the rollout table).
3. **One flag, whole stack**: `--sandbox-pqc=off|hybrid|pq` — off (today's
   classical), hybrid (PQ KEM + classical signatures), pq (PQ signatures
   where supported). Per-surface overrides stay internal.
4. **KAT and interop tests in CI**: Go's `crypto/mlkem/mlkemtest`
   known-answer tests for the Go side; OpenSSL `openssl list
   -signature-algorithms` / `-kem-algorithms` smoke in the e2e image build
   to assert the OpenSSL version actually ships the native PQC set.

## Per-surface rollout

| Surface | Stack | Phase 1 (hybrid KEM) | Phase 2 (PQC sigs) |
|---|---|---|---|
| gRPC gateway :50051 | Go crypto/tls | `CurvePreferences` under `--sandbox-pqc=hybrid`, specified as an **allowed set per deployment class** — Go 1.26 ignores list order and selects by its internal preference order (X25519MLKEM768 first), so preference is expressed by restricting the set, never by ordering it: general {`tls.X25519MLKEM768`, `tls.X25519`, `tls.CurveP256`, `tls.CurveP384`}; NIST-curve {`tls.SecP256r1MLKEM768`, `tls.CurveP256`, `tls.CurveP384`} (X25519-only peers are **intentionally excluded** in this class — curve-restricted deployments only negotiate NIST curves); high-value {`tls.SecP384r1MLKEM1024`, `tls.X25519`, `tls.CurveP384`, `tls.CurveP256`}. Every class retains classical fallbacks (including P-384) so classical-only peers and TLS 1.2 still negotiate — the hybrid groups are TLS-1.3-only; a strict PQC-only mode, if ever wanted, is a separate flag with its own migration path | Blocked on Go ML-DSA certs; stays ECDSA |
| CLI ↔ gateway client | Go crypto/tls | Same, via shared client config | Same |
| Control-plane internal mTLS | Go | Same | Same |
| MCP adapter :8443 | Go (TLS mirror) | Mirrors gateway config automatically | Mirrors gateway |
| Cert tooling (`pkg/cert`, CA bootstrap) | Go x509 | No change (ECDSA) | ML-DSA-65 CA + leaf issuance (Go x509 gains ML-DSA; or OpenSSL CLI for PKI issuance) |
| sandboxcore (Zig) | none today | — (TLS termination deferred; std.crypto primitives ready) | — |
| Snapshot / state at rest | AES-256-GCM | `--sandbox-encrypt-state` (off by default) | Key envelope: hybrid KEM-wrap of the data key |

## Performance budget

Roadmap target: **<10–15% overhead when enabled**.

- Hybrid KEM handshake: ML-KEM-768 encapsulation/decapsulation is
  microseconds on modern CPUs; ClientHello grows ~1 KB. Go measured the
  X25519MLKEM768 default as negligible on the TLS path; expected handshake
  CPU delta is low single-digit percent.
- ML-DSA-65 signatures: ~3.3 KB per signature (vs ~70 B ECDSA). An mTLS
  handshake carrying CA + server + client chains adds roughly 10–15 KB —
  a one-time cost per connection, amortized over the session. This is the
  main budget item; Phase 2 must measure gateway handshake p99 before/after.
- At-rest AES-256-GCM on snapshots: <1% (the stress benchmark's snapshot
  render dominates persist cost by ~100×, per PR #698's baseline).

Measurement gates: Phase 1 ships with a handshake-latency comparison
(`go test -bench` on the gateway TLS config + an e2e wall-clock check);
Phase 2's gate is the same benchmark with ML-DSA chains, and the roadmap's
<10–15% is the pass line.

## Spike D: OpenSSL native capability probe

`sandbox/spike-d-pqc-probe.sh` reproduces the KIP-36 primary-source
measurement on the target host: `openssl version`, whether the native
provider advertises the hybrid group, a real loopback TLS 1.3 handshake
asserting the hybrid group is actually negotiated (algorithm presence
alone is not proof), N handshakes for hybrid vs classical `X25519`
printing the overhead percentage against the <10–15% pass line, and
ML-DSA-65 keygen + self-signed cert (issuance only — D2 keeps Go
signatures classical). Requires GNU `date` (%N) for timing; run on
Linux with OpenSSL ≥ 3.5.

Result on the authoring host (macOS, `/usr/bin/openssl` = LibreSSL
3.3.6): **SKIP** — LibreSSL does not implement OpenSSL 3.5's native
ML-KEM / ML-DSA algorithms, which is exactly why the KIP requires
OpenSSL ≥ 3.5 rather than assuming any `openssl` binary will do.
Run the probe on an OpenSSL ≥ 3.5 Linux host to record actual
negotiation and handshake overhead before enabling hybrid mode.

## Decisions requested

- **D1 — default posture.** Today the gateway sets no
  `CurvePreferences`, so Go 1.26's defaults already offer
  X25519MLKEM768 — hybrid key exchange is effectively on, flag or no
  flag. Decide explicitly: (a) introduce the roadmap's off-by-default
  classical pin (`--sandbox-pqc=off` →
  `[]tls.CurveID{tls.X25519, tls.CurveP256, tls.CurveP384}` — P-256/P-384
  retained so P-256/P-384-only TLS 1.2 peers served by today's defaults
  still negotiate), a behavior change to approve on purpose, or (b) accept
  the inherited Go default and drop the off-by-default claim for key
  exchange.
  Recommend: (a) pin explicitly, so the posture is a decision rather
  than a library default nobody chose.
- **D2 — Go ML-DSA gap.** Do not proxy Go surfaces through OpenSSL to get
  PQC signatures early; keep classical signatures until Go lands ML-DSA
  certs (hybrid KEM already removes the retroactive-decryption risk).
  Recommend: wait.
- **D3 — Merkle Tree certs.** Seam in the SPIFFE identity verifier now;
  adopt when RFC + implementations exist. Recommend: defer.
- **D4 — at-rest snapshot encryption.** Ship with the core service's
  persistence hardening (KIP-35 Phase 1), not before. Recommend: defer.

## References

- OpenSSL NEWS.md — 3.5 (native ML-KEM/ML-DSA/SLH-DSA, X25519MLKEM768
  default keyshare), 3.6 (ECH, composite sigs), 4.0 (2026-04)
- Go 1.24 release notes (crypto/mlkem, X25519MLKEM768 default), Go 1.25
  (FIPS 140-3), Go 1.26 (SecP256r1MLKEM768/SecP384r1MLKEM1024 default,
  crypto/hpke)
- Zig 0.16 `std/crypto/{ml_kem,ml_dsa,hybrid_kem}.zig`
- IETF draft-ietf-plants-merkle-tree-certs rev 09 (2026-12-11)
- NIST FIPS 203 (ML-KEM), 204 (ML-DSA), 205 (SLH-DSA)
