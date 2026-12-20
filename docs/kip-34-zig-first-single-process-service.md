# KIP-34: Zig-first single-process service, k3s decoupling, and generic Kubernetes support

| Author | Updated | Status |
|--------|---------|--------|
| @xiaods | 2026-12-18 | Draft — direction set by the project owner; coupling inventory complete; migration plan below. |

## Summary

Three decisions that reshape how k8e is built and what it depends on:

1. **Zig is the primary language for the k8e single-process service.** New
   services are written in Zig; existing Go services are frozen and migrated
   progressively. The single-binary, <100MB, 60-second-startup promise stays.
2. **Remove the k3s dependency.** k8e today is a k3s fork: the entire
   `k8s.io/*` staging stack, etcd, containerd, and cri-dockerd are replaced
   with k3s-io forks via `go.mod`, and helm-controller is imported directly.
   2.0 tracks upstream: `k8s.io/kubernetes` v1.37.x and upstream staging libs,
   upstream etcd/containerd, no helm-controller.
3. **Generic Kubernetes support.** The sandbox layer (matrix controller, gRPC
   gateway, CLI, MCP, skills) deploys on any conformant Kubernetes cluster —
   not only k8e/k3s — using plain client-go, CRDs, and standard extension
   points.

This KIP operationalizes the platform half of the
[Sandbox 2.0 roadmap](roadmap-sandbox-2.0.md); the Actor/runtime half
(Actor-Worker, suspend/resume, PQC) stays there.

## Background: where k3s is coupled today

Two distinct coupling layers, audited 2026-12-18:

**Layer 1 — direct imports (small, 3 files).**

| File | Import | Purpose |
|------|--------|---------|
| `pkg/server/server.go` | `k3s-io/helm-controller` (chart controller) | HelmChart CRD reconciliation |
| `pkg/server/context.go` | `k3s-io/helm-controller` (crds, generated controllers) | HelmChart CRD registration |
| `pkg/rootless/rootless.go` | none (comment reference only) | — |

**Layer 2 — `go.mod` replace directives (deep).** The whole Kubernetes
control plane is built from the k3s fork:

- `k8s.io/kubernetes => github.com/k3s-io/kubernetes v1.37.1-k3s1`
- every `k8s.io/*` staging library => `github.com/k3s-io/kubernetes/staging/src/... v1.37.1-k3s1`
- `go.etcd.io/etcd/* => github.com/k3s-io/etcd/... v3.7.1-k3s1`
- `github.com/containerd/containerd/v2 => github.com/k3s-io/containerd/v2 v2.3.4-k3s1`
- `github.com/Mirantis/cri-dockerd => github.com/k3s-io/cri-dockerd v0.3.19-k3s5`

Layer 2 is the real fork point: k3s carries patches (snapshotter config,
embedded etcd tuning, disabled controllers, registry mirrors) that k8e
inherits invisibly. Removing it means re-implementing the needed patches on
top of upstream, or dropping the behaviors.

## Decision

### D1 — Zig-first for the single-process service

The "single-process service" is the k8e server process: control plane
embedding, the sandbox matrix controller, the gRPC gateway, and the in-pod
`sandboxd` (already Zig). Policy:

- **New components are Zig.** The dedicated Actor control plane (roadmap 2.0
  pillar 3) and the PQC-terminating gateway path are built in Zig from day
  one — they are net-new, so no migration cost.
- **Go components are frozen, then ported by seam.** `pkg/sandboxmatrix` and
  `pkg/sandbox/e2b`-replacements are ported after the k3s decoupling, along
  the client-go boundary (see D3).
- **The k8s control plane itself is not rewritten.** k8e keeps embedding the
  upstream Kubernetes control plane (apiserver, etcd) as a library/subprocess.
  "Zig-first" applies to k8e's own services, not to a reimplementation of
  Kubernetes.

### D2 — k3s decoupling

1. Replace `k8s.io/kubernetes` and all staging replaces with upstream
   `v1.37.x`; carry k3s patches as a thin, reviewed overlay (or drop them).
2. Replace etcd/containerd/cri-dockerd replaces with upstream releases.
3. Drop helm-controller: k8e does not ship HelmChart as a cluster primitive;
   manifests are staged as raw YAML (already the case for the sandbox layer).
   Any remaining Helm-based installs move to `k8e-sandbox-cli`/manifest staging.

### D3 — generic Kubernetes support

The sandbox layer already speaks client-go + CRDs + Lease + EndpointSlice.
Work required to call it generic:

- No k3s-specific assumptions in `pkg/sandboxmatrix` (node labels, data dir
  layout, service CIDR discovery) — resolve from standard APIs.
- Publish the sandbox layer's install path (manifests + CRDs + gateway
  Service) as a supported mode on upstream k8s conformance-tested clusters.
- The k8e single binary remains a conformant cluster; the sandbox layer treats
  its own host cluster as just another conformant target.

## Open questions (owner confirmation on the Goal page)

1. **Scope of "单进程服务"** — this KIP reads it as *k8e's own server process
   (control-plane embedding + sandbox services)*, not a Zig rewrite of the
   Kubernetes control plane. If the owner means the latter, the plan below
   needs a full re-scope.
2. **helm-controller** — drop entirely, or keep behind a flag for the
   transition releases?
3. ~~**k3s patch overlay**~~ — **resolved 2026-12-19: the patch-by-patch
   audit is complete** — [kip-34-patch-audit.md](kip-34-patch-audit.md).
   60 commits across the seven k3s forks go.mod replaces; the
   load-bearing overlay to carry is 15 patches (6 kubernetes — 4
   admission/CSI/capabilities behaviors + 2 apiserver embedding hooks
   the executor already calls; 3 containerd registry-mirror; 3 etcd —
   crash fix + ErrNotify/ErrMemberRemoved exports both embedded-etcd
   paths require + callOpts default the AddressKey write path relies
   on; 1 cri-tools embeddable for the crictl command; 2
   klog/v2 — panic-on-fatal + logger-once, load-bearing for the
   executor's defer-recover embedding pattern); the rest is k3s process
   embedding, release tooling, and dependency alignment that the
   upstream switch drops — all pending evaluations resolved (klog/v2
   and etcd callOpts carried; klog v1, containerd snapshotter dropped
   with in-tree evidence).

## Phased plan (aligned with roadmap 2.0)

### Phase 0 (2026 Q4 – 2027 Q1) — decouple and baseline

- Build with upstream `k8s.io/kubernetes` v1.37.x + upstream staging; run the
  full test suite; diff behaviors. *(this is the critical-path item)*
- Drop helm-controller; replace HelmChart staging with raw manifests.
- etcd/containerd/cri-dockerd replaces → upstream.
- Zig service skeleton for the Actor control plane (net-new code, no Go port
  yet): process supervision, config, mTLS listener seam for PQC (roadmap).
- k3s-patch audit: list every k3s-io fork patch k8e relies on; classify
  keep/drop/reimplement.

### Phase 1 (2027 Q1–Q2) — Zig beachhead

- Actor control plane MVP in Zig (registered-session store, Actor lifecycle
  RPCs), talking to the same CRDs.
- gRPC gateway gains a Zig front door (mTLS termination seam, PQC-ready).
- Sandbox layer validated on at least one non-k8e conformant cluster.

### Phase 2 (2027 Q2–Q3) — port by seam

- Port `pkg/sandboxmatrix` controller + orchestrator hot paths to Zig,
  keeping CRDs and the gRPC contract stable.
- etcd access via a Zig client path (KIP-1/KIP-29 backends) for the Actor
  store.

### Phase 3 (2027 Q4+) — consolidation

- Go components left only where upstream k8s requires Go embedding.
- Generic-k8s deployment documented and benchmarked.

## Consequences

- **Compat:** CLI / Skill / MCP contracts are unchanged (roadmap 2.0
  zero-breakage pillar). The k8e server's k3s-derived flags that make no sense
  upstream (e.g. k3s-specific experimental flags) are deprecated in 2.0.
- **Risk:** upstream staging libs build differently than the k3s fork (k3s
  trims vendoring); expect build-graph churn in Phase 0 — contained by the
  Zig build graph, which already drives Go compilation.
- **Performance:** no regression target change; the <100MB single binary and
  60s startup are preserved by construction (fewer forks, one Zig runtime).
