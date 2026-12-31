# k8e Sandbox 2.0 Roadmap

| | |
|---|---|
| Author | xiaods |
| Updated | 2026-12-28 |
| Status | Draft |
| Scope | k8e Sandbox 2.0 (RISC-V and E2B are no longer supported) |

This document defines the official feature plan for k8e Sandbox 2.0. Version
2.0 builds on the latest architecture and performance targets of Google Agent
Substrate (CNCF Sandbox project), redesigned together with k8e's own
strengths.

## Vision

Upgrade k8e Sandbox from the current warm-pool sandbox matrix into a
production-grade high-density Actor runtime that supports sleep/wake of
large-scale stateful Agent sessions, while keeping the single-binary minimal
deployment, multi-isolation runtimes, and full ecosystem compatibility.

2.0 is positioned around **Self-hosted local-first deployment**, and
additionally introduces **Post-Quantum Cryptography (PQC)** as an optional
security enhancement for long-term safety.

## Platform support

| Architecture | Status |
|--------------|--------|
| x86_64 | Supported |
| ARM64 | Supported |
| RISC-V | No longer supported (removed starting 2.0) |

## Platform and language direction

2.0 adopts **Zig as the language for every 2.0 component — no Go (2026-12-20
alignment)** and **removes the k3s dependency and the embedded Kubernetes
control plane** (2026-12-20 decision): standalone `sandboxcore` (Zig, local
SQLite) is the default binary, driving gVisor sandboxes directly through
runsc (the standalone Worker); cluster mode is an optional install of the
sandbox controller onto an existing conformant cluster, itself served by
the Zig core service rather than a Go binary (no embedded
apiserver/etcd/kubelet). The coupling inventory, decisions, and
migration plan live in [KIP-34](kip-34-zig-first-single-process-service.md);
this roadmap's phases absorb them (removing the embedded control plane
is the Phase 0 critical path — the former upstream-k8s build switch is
retired; the Actor control plane is Zig-first from day one).

## Product form factor: the k8e-sandbox core service

k8e-sandbox 2.0 is a **sandbox runtime product**. A single **core service**
owns the sandbox lifecycle (create, manage, converse, assign tasks) and
replaces the Kubernetes-panel role — users never need to operate Kubernetes
to use a sandbox. Decisions and the asset-reuse inventory live in
[KIP-35](kip-35-sandbox-core-service-workbench.md); the shape:

- **Web workbench** — the **LoopX Workbench, embedded per sandbox**: each
  sandbox starts its own workbench that manages the agent processes inside
  it (the pi session, goals, todos, approvals, verification evidence). The
  core service fronts the fleet: sandbox list/create/manage plus an
  authenticated proxy into each workbench.
- **Embedded agent in every sandbox** — the pi agent auto-starts on boot
  with **loopx** skills baked into the image; anything said to a sandbox
  is routed into its pi session, and loopx governs goal → todo → verify
  execution.
- **Standalone mode (default, local-first)** — *no Kubernetes*: the core
  service drives gVisor sandboxes directly via containerd, state in local
  SQLite, one binary.
- **Cluster mode (optional)** — connect to and manage a Kubernetes cluster,
  install the k8e-sandbox control plane on it, take over nodes, and launch
  gVisor sandboxes there for horizontal scale.

The roadmap pillars below describe the runtime internals (Actor-Worker,
suspend/resume, density, PQC) that the core service wraps; the phased plan
in [KIP-35](kip-35-sandbox-core-service-workbench.md) carries the mode
delivery (standalone MVP → cluster GA).

## Core design principles

- Self-hosted local-first deployment (see the dedicated section below)
- Keep the single binary (<100MB) and the 60-second cluster startup experience
- Keep the gVisor / Kata / Firecracker multi-runtime choice
- Keep full MCP, CLI, and Skill compatibility
- Absorb the Agent Substrate Actor-Worker decoupling model
- Introduce PQC as an optional security enhancement (explicitly covering mTLS)
- Do not depend on a specific cloud vendor or external control plane
- **Zig-only**: 2.0 components are written in Zig (no Go; the 1.x Go tree is
  the removal inventory per KIP-34)
- No longer support the E2B protocol and SDK (no compatibility considered)

> **Supersedes Implemented KIPs (flagged per the domain convention):** the
> E2B removal contradicts [KIP-18](kip-18-sandbox-e2b-compat.md)
> (E2B-compatible HTTP/Connect API),
> [KIP-31](kip-31-sandbox-e2b-template-semantics.md) (E2B template
> semantics) and [KIP-32](kip-32-sandbox-e2b-wildcard-domain.md)
> (E2B access modes) — currently Implemented / Accepted. 2.0 drops the
> E2B protocol/SDK by owner decision (issue #687); those KIPs flip to
> **Outdated** in the index when the E2B removal lands. The native gRPC
> surface, the gateway mTLS auth, and the KIP-24 expose proxy are
> unaffected.

## Self-hosted local-first deployment features

2.0 promotes Self-hosted / Local-first to a first-class feature:

- **Single-binary delivery**: all components packaged in one <100MB binary,
  no external dependencies or control plane required
- **One-command startup**: `curl | sh` or direct execution brings up a full
  cluster on any Linux host within 60 seconds
- **Fully offline capable**: air-gap support; images, snapshots, and the
  control plane can all be localized
- **Local-first data and state**: Actor state, snapshots, and workspaces are
  stored locally or in user-designated storage by default; no mandatory
  external service dependencies
- **No licensing and no metering**: no license server, no per-session
  billing, no data call-home
- **Local observability and operations**: logs, metrics, and events are all
  available through the local CLI and standard tools
- **Progressive scaling**: start on a single machine, scale smoothly to
  multiple nodes while keeping the local-first control and data path

## Core feature pillars

1. **Actor-Worker model** — introduce the decoupling of Actors (holding
   session state) from the WorkerPool (warm compute resources). Idle Actors
   can sleep to release compute resources and quickly resume on any available
   Worker when needed. State storage supports local-first.
2. **Sub-second Suspend / Resume** — full memory + filesystem snapshot and
   restore based on gVisor. Progressively optimize same-node resume latency
   toward P95 < 500–800ms. Snapshots are stored locally by default.
3. **Dedicated high-throughput control plane** — a lightweight, high-throughput
   control plane for the Actor lifecycle, reducing pressure on etcd and
   supporting high-churn scenarios. The control plane runs fully locally.
4. **Image streaming and state management** — integrate image streaming
   (Nydus or equivalent), strengthen the existing content-addressed snapshot
   (CAS), and support large environment catalogs and incremental restoration.
   Fully local image registries are supported.
5. **High density and high churn** — target 100k–1M+ registered sessions on a
   reasonably sized cluster while sustaining high starts/resumes throughput.
6. **RL / Evaluation primitives** — provide trajectory branch, session clone,
   bulk reset, durable state, and other primitives to support large-scale
   Agent RL and evaluation workloads.
7. **Security and identity (incl. PQC)** — per-Actor SPIFFE identity,
   enhanced egress control, keyless credential injection, PQC support
   (including mTLS and Merkle Tree certificates; see the dedicated section).
8. **Compatibility and experience** — ensure a zero-breaking upgrade path for
   existing users (non-E2B, non-RISC-V).

## PQC (Post-Quantum Cryptography) features

2.0 officially introduces post-quantum cryptography support, using
NIST-standardized algorithms and prioritizing hybrid mode (classical +
PQC).

Explicit requirements:

- PQC must support mTLS (mutual TLS)
- Support Merkle Tree certificates
- The OQS provider is forbidden (test-only use)
- Must be based on OpenSSL native PQC capabilities

Coverage:

- **gRPC gateway mTLS**: mutual authentication between clients and the
  gateway supports PQC hybrid key exchange and signatures
- **Internal control-plane communication mTLS**
- **SPIFFE identity issuance and verification** (with Merkle Tree
  certificates)
- **Optional encryption protection for snapshots and persistent state**
- **Quantum-resistant protection for API keys and session credentials**

Implementation principles:

- Off by default, enabled on demand
- Hybrid mode first, preserving compatibility
- Control the performance overhead (target <10–15% impact when enabled)
- Based on OpenSSL native PQC (no OQS provider dependency)
- Full PQC algorithm support in the mTLS handshake and certificate chains
- Support issuance, verification, and revocation of Merkle Tree certificates
- All key and certificate material can be generated and managed locally

## Phased plan

### Phase 0: Baseline and prototype (2026 Q4 – 2027 Q1)

- Actor / WorkerPool abstraction design and minimal prototype
- gVisor memory snapshot path validation
- Control-plane stress test framework
- RISC-V build and documentation cleanup
- Remove E2B-related code, docs, and compatibility layers
- Strengthen the local-first storage and offline capability baseline
- PQC technology selection and performance baseline evaluation (based on
  OpenSSL native capabilities, covering mTLS and Merkle Tree certificate
  scenarios)

### Phase 1: 2.0 Alpha (2027 Q1–Q2) — **core delivery complete (2026-12-28)**

Status against this phase's items, as delivered across PRs #691–#718:

- **Actor-Worker decoupling lands officially (local state first)** —
  delivered: the standalone Worker (runsc driver, #703), reconciliation
  (#704), warm pool (#706), workbench proxy + token (#707/#712), task
  assignment ledger (#715), fleet task index (#717/#718) — all in pure
  Zig (sandboxcore).
- **gVisor full memory checkpoint/restore** — delivered at the Worker
  seam: sleep = `runsc checkpoint`, wake = `runsc restore -detach`
  (#703), reconciled against `runsc list` (#704); Spike C measured the
  runsc-level timings. Real-host lifecycle validation remains (the
  gate script is in place: sandbox/worker-gate-e2e.sh).
- **First version of the dedicated Actor control plane** — delivered:
  sandboxcore IS that plane (control-plane stress baseline: 4.2k
  mutations/s, sleep/wake P95 1.5 ms store-side; #714).
- **Image streaming MVP (local registry support)** — partially
  delivered: local image staging with atomic unpack (#705); streaming
  from a remote registry is open.
- **Basic RL primitives (clone, branch, bulk reset)** — open.
- **PQC hybrid mode experimental support** — selection delivered
  (KIP-36: X25519MLKEM768 hybrid KEM first; the wiring lands with the
  mTLS termination).
- **Cluster mode alpha** — delivered beyond this phase's scope: kube
  client (#709), ClusterRuntime (#710), install manifests (#711), the
  Backend seam wiring the service to either runtime (#713), the
  cluster-mode Worker gate against a fake API (#716), per-node capacity
  scheduling (#719).

Measured against the phase target (thousands to tens of thousands of
registered sessions, 100–500 starts/resumes per second): the
control-plane stress run sustains 1039 full lifecycles/s (schedule +
sleep + wake + delete) at a 1000-Actor background population — the
store-side budget for the target is met with an order of magnitude of
headroom; the runsc checkpoint/restore itself is the next
measurement gate.

### Phase 2: 2.0 Beta (2027 Q2–Q3)

- High-density scheduling and resource oversubscription control
- Kata / Firecracker state management optimization
- Full SPIFFE identity integration (local CA, with Merkle Tree certificates)
- Persistent state commit and replay
- PQC production path (full mTLS, Merkle Tree certificates, SPIFFE
  certificates, snapshot encryption)
- Large-scale benchmark suite
- Target: 100k+ registered sessions, P95 < 1s, sustained 1k+ starts/resumes
  per second

### Phase 3: 2.0 GA (2027 Q4 and beyond)

- Production-grade stability and complete documentation
- Migration tooling and compatibility verification (only for retained
  features)
- GPU / accelerator path exploration
- Reference architecture with self-hosted inference stacks
- PQC officially recommended (mTLS and Merkle Tree certificates as
  must-support) with complete documentation
- Public benchmarks and performance whitepaper
- Target: self-hosted scenarios approach Substrate-level density and latency;
  PQC (including mTLS and Merkle Tree certificates) is optional with
  controllable overhead

## Key success metrics

| Metric | Target |
|--------|--------|
| Resume latency | Same-node resume P99 < 500–800ms |
| Cold start latency | TTFI P95 < 1s |
| Registered session scale | 100k–1M+ per cluster |
| Throughput | Sustained 1k–5k+ starts/resumes per second |
| Reliability | Zero failures in large-scale RL/Eval scenarios (durable state) | 
| Compatibility | Zero breakage for CLI / Skill / MCP |
| Platform | x86_64 + ARM64 only |
| Local-first | Single-binary startup, fully offline capable, no external dependencies |
| PQC | Hybrid mode available; full mTLS and Merkle Tree certificate support; based on OpenSSL native capabilities; controllable performance overhead |

## Differentiators

- Self-hosted local-first deployment (single binary, offline capable, local
  data)
- Flexible multi-isolation runtime choice (gVisor / Kata / Firecracker)
- Fully self-hosted, no cloud vendor lock-in
- Forward-looking PQC support (explicitly covering mTLS and Merkle Tree
  certificates, based on OpenSSL native capabilities)

## Risks and mitigations

| Risk | Mitigation |
|------|------------|
| Memory snapshot performance and stability | Perfect the gVisor path first |
| Control-plane implementation complexity | Reuse the existing gateway, strip it out gradually |
| PQC performance overhead | Hybrid mode + optional switch + early benchmarks (focus on validating mTLS handshakes and Merkle Tree certificates) |
