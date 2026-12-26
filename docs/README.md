# K8E docs

Architectural decisions live as **KIPs** (K8E Improvement Proposals); KIP
files are named `kip-N-*.md`. Roadmaps (long-range plans, e.g.
`roadmap-*.md`) are the exception — they live outside the KIP numbering and
are indexed under [Roadmaps](#roadmaps). This index is the source of truth
for document status; the status line inside each KIP should match the table
below.

Status values:

| Status | Meaning |
|--------|---------|
| **Implemented** | Landed in tree. Later KIPs may have evolved the design; those notes are in the KIP. |
| **Partially implemented** | Core shipped; remainder is named in the KIP. |
| **Proposed** | Decision recorded, not yet landed — tracking status for in-flight work. |
| **Draft** | Direction set, content still being written; not yet a commitment. |
| **Outdated** | Historical. Superseded or abandoned — keep for the decision trail, do not implement. |

Last audited: **2026-12-18**, against the in-tree sandbox matrix, gRPC proto,
`sandboxd`, CLI, E2B compat layer, and dsh plugin family.

## Roadmaps

| Doc | Scope | Status |
|-----|-------|--------|
| [Sandbox 2.0 roadmap](roadmap-sandbox-2.0.md) | Actor-Worker runtime, sub-second suspend/resume, high-density control plane, PQC, local-first single binary | Draft — Phase 0 baseline in progress |

## Index

### Platform / datastore

| KIP | Title | Status |
|-----|-------|--------|
| [KIP-1](kip-1-native-etcd-storage-client.md) | Native etcd storage client (replace kine) | Implemented |
| [KIP-2](kip-2-upgrade-dependencies-to-kubernetes-1.35.md) | Kubernetes 1.35 dependency upgrade | Implemented — baseline superseded by [KIP-26](kip-26-upgrade-dependencies-to-kubernetes-1.37.md) |
| [KIP-26](kip-26-upgrade-dependencies-to-kubernetes-1.37.md) | Kubernetes 1.37 dependency upgrade | Implemented (tree now tracks **v1.37.1-k3s1**) |
| [KIP-6](kip-6-embedded-etcd-design.md) | Embedded etcd as sole datastore | Implemented — [KIP-29](kip-29-rqlite-etcd-compat-backend.md) proposes replacing the embedded etcd datastore with rqlite + an etcd v3 compatibility layer |
| [KIP-7](kip-7-embedded-etcd-fuse.md) | Fuse official `embed.StartEtcd` (`pkg/embedw`) | Implemented |
| [KIP-27](kip-27-bundled-cert-manager.md) | Default cert-manager v1.21.2 bundle and airgap images | Implemented |
| [KIP-29](kip-29-rqlite-etcd-compat-backend.md) | rqlite + etcd v3 compatibility backend (epic #592) | Proposed — M0 (design + rqlite capability evidence) and M1 (etcd v3 compatibility layer, `pkg/rqlitecompat`) complete; Zig port and K8E integration open |
| [KIP-34](kip-34-zig-first-single-process-service.md) | Zig-first single-process service; remove the embedded control plane (standalone default + optional cluster-on-k8s); generic Kubernetes support | Draft — coupling inventory + [patch audit](kip-34-patch-audit.md) complete (audit retained as evidence; 14-patch overlay NOT carried under the 2026-12-20 removal decision); control-plane removal is the Phase 0 critical path |
| [KIP-35](kip-35-sandbox-core-service-workbench.md) | k8e-sandbox core service: web workbench, embedded pi+loopx agent, standalone (no k8s) + optional cluster scale-out | Draft — Spike B delivered (sandbox image + pi/loopx supervision); Spike A delivered at probe level (standalone runsc, host prerequisites recorded); Spike C delivered at probe level (checkpoint/restore); core-service skeleton delivered (PR #691); standalone Worker delivered (runsc driver in sandboxcore — unit-tested command surface via fake runsc only); Worker reconciliation delivered (`GET and POST /v1/reconcile`: store-vs-runsc-list drift report + safe healings); sandbox image staging delivered (`POST /v1/images`: atomic OCI rootfs unpack); warm pool delivered (`POST /v1/warm-pool/claim\|reconcile`: pre-started Actors, atomic claim, idle-TTL reclaim); workbench proxy delivered (`/w/{id}/...`: exec-path proxy into each sandbox's LoopX Workbench) with its bearer token runtime-injected through the OCI process env (never baked into the image); stress benchmark extended (suspend/resume latency histograms + 50k-Actor ramp: sleep P95 1.5 ms store-side, 7.2 ms snapshot at 50k); cluster mode alpha install surface delivered (kube client + ClusterRuntime + install manifests + controller image); service-side runtime switch pending (the controller refuses cluster config with `ClusterModeNotWired` until the Worker seam is wired); remaining: real-host gVisor lifecycle validation; cluster Worker wiring open |
| [KIP-36](kip-36-pqc-selection.md) | PQC algorithm selection and crypto agility — hybrid-first (X25519MLKEM768 KEM now, ML-DSA-65 signatures when stacks support), OpenSSL-native (no OQS), Merkle Tree cert seam now; adoption post-RFC | Draft — Phase 0 selection complete; Phase 1 hybrid-KEM flag open |

### Sandbox matrix (core)

| KIP | Title | Status |
|-----|-------|--------|
| [KIP-3](kip-3-agentic-ai-sandbox-matrix.md) | Agentic AI Sandbox Matrix (sessions, warm pool, gRPC, Cilium) | Implemented |
| [KIP-25](kip-25-sandbox-warm-pool.md) | `SandboxWarmPool` CRD: fields, adaptive sizing, idle TTL | Implemented — default install stages a `size: 1` pool |
| [KIP-8](kip-8-skill-cli-replace-mcp.md) | CLI + Skill and API Key MCP entry | MCP restart/client interop complete; Gateway API HTTPS exposure in validation |
| [KIP-9](kip-9-sandbox-workspace-manifest.md) | Workspace manifest (`--manifest` / `--git-repo`) | Implemented |
| [KIP-10](kip-10-sandbox-snapshot.md) | Workspace snapshot | Implemented — original client `tar.gz` evolved into KIP-16 M2 CAS layerstore |
| [KIP-11](kip-11-background-sandbox-execution.md) | Background exec + poll | Implemented — runs in the **same** session pod, capped (`maxBackgroundRuns`, default 5); dedicated background pool was not shipped |
| [KIP-12](kip-12-sandbox-ports-env-secrets.md) | Compute-layer positioning: env/secrets + ports | Implemented — env/secret_refs in-tree; ports delivered as [KIP-24](kip-24-sandbox-service-exposure.md) gateway reverse proxy (not the original Service+Ingress design) |
| [KIP-13](kip-13-immutable-root-package-isolation.md) | Immutable root: pip/npm isolation into `/workspace` | Partially implemented — Python lazy venv shipped; `npm_config_*` redirect **not** shipped |
| [KIP-14](kip-14-mtls-dynamic-cert-issuance.md) | mTLS dynamic client certs (Login RPC) | Implemented |
| [KIP-17](kip-17-sandbox-cli-profiles-and-apikey-ttl.md) | CLI multi-profile + API key TTL | Implemented |
| [KIP-28](kip-28-sandbox-gateway-trust-bootstrap.md) | Trust anchor bootstrap for the remote gRPC gateway | Proposed — M1 client trust chain + `--reset-trust`; M2 `/.well-known` CA distribution; M3 publicly-trusted gateway cert |
| [KIP-30](kip-30-sandbox-mcp-productionization.md) | Sandbox MCP productionization — healthy default install, multi-node readiness, IP-only TLS | Implemented — M0–M3.4 (default-skip, published image + HTTP fallback + tolerations, self-bootstrap + tenant sessions, leader-gated EndpointSlice, TLS mirror, warm-pool node/runtime awareness, CLI config block + tls export-ca) |

### Completeness / architecture reviews

| KIP | Title | Status |
|-----|-------|--------|
| [KIP-15](kip-15-sandbox-api-perplexity-alignment.md) | Perplexity-aligned API completeness review | Partially implemented — compute surface mostly closed; remaining: ShareFile/artifacts, generic InstallPackages, egress-proxy credential injection |
| [KIP-16](kip-16-sandbox-architecture-lessons-ephemeral.md) | Lessons from ephemeral-sandbox (CAS, transcripts, obs, limits) | Implemented — P0/P1 matrix shipped; P2 leftovers named in the KIP |

### Terminals / dsh / ingress

| KIP | Title | Status |
|-----|-------|--------|
| [KIP-18](kip-18-sandbox-e2b-compat.md) | E2B-compatible HTTP/Connect API | **Outdated** — removed in Sandbox 2.0 ([roadmap](roadmap-sandbox-2.0.md): no E2B protocol/SDK support). The native gRPC surface and the KIP-24 expose proxy remain. |
| [KIP-19](kip-19-sandbox-pty-terminal-primitive.md) | PTY terminal primitive (7 RPCs) | Implemented (M1–M4) |
| [KIP-20](kip-20-dsh-k8e-sandbox-plugin.md) | dsh-k8e-sandbox plugin family | Implemented (`@k8e-sandbox/*`) |
| [KIP-21](kip-21-host-advertise-ip-resolution.md) | Loopback-proof advertise-IP for ingress | Implemented |
| [KIP-22](kip-22-sandbox-advertise-hostname.md) | `--sandbox-advertise-hostname` SAN + cert regen | Implemented |
| [KIP-23](kip-23-endpointslice-migration.md) | Ingress bridge: Endpoints → EndpointSlice | Implemented (was “KIP-21 follow-up”; numbered KIP-23 to close the gap before KIP-24) |
| [KIP-24](kip-24-sandbox-service-exposure.md) | Service exposure via k8e API Gateway reverse proxy | Implemented (M1–M3); live-cluster e2e (M4) still pending |
| [KIP-31](kip-31-sandbox-e2b-template-semantics.md) | E2B template semantics for K8E sandboxes (registry, build API, golden workspace, start command) | **Outdated** — the E2B build API was removed with the E2B surface in 2.0; the native half (SandboxTemplate CRD + server-side resolution for `--template`, e2b-alias backward compat) remains in tree. |
| [KIP-32](kip-32-sandbox-e2b-wildcard-domain.md) | E2B access modes — Mode A wildcard-domain zero-config onboarding (`E2B_DOMAIN` + `E2B_API_KEY`; `api.<domain>` control plane, `<envd-port>-<sandboxID>.<domain>` envd via Host parsing) + Mode B1 explicit URLs (`E2B_API_URL`/`E2B_SANDBOX_URL=/e2b/envd`) | **Outdated** — removed with the E2B surface in 2.0 (no E2B protocol/SDK support). |
| [KIP-33](kip-33-agent-language-hook.md) | Python/TypeScript E2B scope + the agent language hook — `pkg/sandbox/langrun` as the shared language layer (command→language routing, KIP-13's Node npm redirect, argv→sandbox-exec planner) and `k8e-sandbox-cli hook install` intercepting python3/pip/node/npm/npx/tsx on the agent's own machine | Implemented |

### Outdated (do not implement)

| KIP | Title | Status |
|-----|-------|--------|
| [KIP-4](kip-4-sandbox-mcp-skill.md) | Sandbox MCP skill (`k8e sandbox-mcp`) | **Outdated** — superseded by [KIP-8](kip-8-skill-cli-replace-mcp.md). The rebuilt `pkg/sandboxmcp/` uses the new HTTP protocol and API Key authentication. |
| [KIP-5](kip-5-openclaw-sandbox-management.md) | OpenClaw via MCP | **Outdated** — depended on KIP-4 MCP. Agents consume the CLI + skill (KIP-8) or the dsh plugin (KIP-20). |

Agent-facing repo conventions live under [`docs/agents/`](agents/). Those files (`domain.md`, `issue-tracker.md`, `triage-labels.md`) are skill conventions, not KIPs.

## Numbering notes

- **KIP-23** was originally titled “KIP-21 follow-up”. It is a separate decision
  (Endpoints → EndpointSlice) that shipped with KIP-21 in PR #550/#551, and is
  numbered here so the sequence is unique.
- **KIP-24** was drafted as `sandbox-expose-tunnel.md`. Code, proto, CLI, and
  SKILL.md already called it KIP-24; the filename now matches.
- **KIP-25** was the unnumbered `sandbox-warm-pool.md` operator how-to. Default install now stages `manifests/sandbox-matrix/default-warm-pool.yaml` (`size: 1`).
- **KIP-26** advances the dependency baseline set by KIP-2 from Kubernetes `v1.35.5-k3s1`
  to `v1.37.1-k3s1`.
- **KIP-28** closes the remote-trust gap left by KIP-22 (correct SAN, untrusted issuer) and
  by KIP-27 (cert-manager present, but only wired to the `:443` listener). The next free
  integer is **KIP-29**.
- **KIP-30** was drafted while KIP-29 was still open; both numbers are now used and the
  next free integer is **KIP-31**. It is a follow-up to KIP-8 (making the MCP Deployment
  runnable) rather than a revision of it — KIP-8's protocol and API-key design is
  unchanged.
- **KIP-31** was drafted after KIP-30 landed; the next free integer is now **KIP-32**.
  It revises KIP-18's template handling (the `templateID` → runtime-class alias becomes a
  real template reference) — KIP-18's protocol layer, auth model and error dialect are
  unchanged.
- **KIP-32** was revised on 2026-12-12 after the E2B design review. The earlier
  bare-origin/root-mounted envd (B2) and random persisted-token design are closed; the
  accepted scope is Host-routed envd + legacy explicit-URL mode. The next free integer
  remains **KIP-33**.

## How to add a KIP

1. Copy the header table from a recent KIP (`Author | Updated | Status`).
2. Start Status as `Proposed` or `Accepted`.
3. Link it from this index in the same turn as the file is added.
4. When it lands, set Status to `Implemented` (or `Partially implemented` with
   the remainder named). Do not leave “Accepted — implemented” as a third dialect.
5. When a later KIP supersedes the design, keep the original file, mark it
   **Outdated** or add an implementation-errata note — do not delete it.
