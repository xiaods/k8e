# KIP-34: Zig-first single-process service, k3s decoupling, and generic Kubernetes support

| Author | Updated | Status |
|--------|---------|--------|
| @xiaods | 2026-12-20 | Draft — direction set by the project owner; 2026-12-20 decision removes the embedded control plane (standalone default + optional cluster-on-k8s); coupling inventory + patch audit complete. |

## Summary

Three decisions that reshape how k8e is built and what it depends on:

1. **Zig is the primary language for the k8e single-process service.** New
   services are written in Zig; existing Go services are frozen and migrated
   progressively. The single-binary, <100MB, 60-second-startup promise stays.
2. **Remove the k3s dependency — and the embedded Kubernetes control
   plane with it.** k8e today is a k3s fork: the entire `k8s.io/*`
   staging stack, etcd, containerd, and cri-dockerd are replaced with
   k3s-io forks via `go.mod`, and helm-controller is imported directly.
   The 2026-12-20 decision (revised D2) is **remove, don't replace**:
   k8e 2.0 ships no embedded apiserver/etcd/kubelet. Standalone is the
   default (sandboxcore drives gVisor via containerd, local SQLite);
   cluster mode installs `pkg/sandboxmatrix` onto an existing conformant
   cluster via its API. Both modes use upstream client-go/apimachinery
   only — no `k8s.io/kubernetes` control-plane code, no helm-controller.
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
- **No Go in 2.0** (aligned 2026-12-20): every 2.0 component is Zig —
  the core service, the Worker, the gateway, the CLI, sandboxd. The Go
  tree under `pkg/` is the 1.x compatibility surface and the removal
  inventory below; nothing in it is ported forward, and the cluster-mode
  controller is rebuilt in Zig on the core service's HTTP/JSON plane
  (client-go's role is a thin API client a Zig process owns) rather
  than carried as Go.
- **The embedded Kubernetes control plane is removed (2026-12-20
  decision).** k8e 2.0 keeps no apiserver/etcd/kubelet in-process. The
  "single-process service" is `sandboxcore` (Zig) plus the standalone
  Worker; cluster mode is an optional install of `pkg/sandboxmatrix`
  onto an existing conformant cluster, not an embedded control plane.
  "Zig-first" applies to k8e's own services, which now own the whole
  lifecycle without carrying Kubernetes' process-embedding code.

### D2 — remove the embedded control plane (revised 2026-12-20)

The original plan replaced k3s forks with upstream and carried a thin
patch overlay. That path was fully evaluated first (the patch audit,
merged as #700, classified all 60 k3s-fork commits), and the owner then
decided **remove, don't replace**: the patches are dominated by k3s
process embedding (kubelet/apiserver as goroutines in one binary) and
release tooling — exactly the weight 2.0 drops.

1. **Standalone (default, local-first).** `sandboxcore` (Zig) drives
   gVisor sandboxes directly via containerd (Spike A's standalone Worker
   seam), state in local SQLite, one binary. No Kubernetes at all.
2. **Cluster (optional).** The sandbox controller (`pkg/sandboxmatrix`:
   CRDs + reconciler + gRPC gateway) installs onto an existing
   conformant Kubernetes cluster through its API; sandboxes run on that
   cluster's nodes. No embedded apiserver, no embedded etcd, no kubelet.
   Cluster-mode k8s libraries are client-go/apimachinery/api only —
   `pkg/sandboxmatrix` imports none of `k8s.io/kubernetes`, so this is a
   `go.mod` line change, not a code change.
3. **Drop helm-controller** (no HelmChart as a cluster primitive;
   manifests staged as raw YAML) and the entire k3s replace block.

Removal inventory (kept surface is the sandbox layer + standalone core):

**Remove:** `pkg/daemons/{control,executor,agent,config}`, `pkg/server`
control-plane wiring, `pkg/cli/server`, `pkg/etcd` + `pkg/etcdstorage`,
`pkg/agent`, cert-monitor/k3s-cert paths, k3s multicall aliases.

**Keep:** `pkg/sandboxmatrix` (cluster controller), `sandboxcore` +
standalone Worker, `sandboxd`, `pkg/sandbox`/`sandboxcli`/`sandboxmcp`/
`sandboxlayer`, `pkg/cert`/`generated`/`deploy`.

Before deleting the Remove set, Phase 0 must first extract or replace
the shared dependencies the kept surface still imports (direct and
transitive). **Done in the shared-dependency extraction PR (#702)**:

- `pkg/daemons/config.SandboxConfig` is the type of
  `pkg/sandboxmatrix.Register`'s `cfg` argument
  (`pkg/sandboxmatrix/controller.go`) — move the type into a kept
  package (e.g. `pkg/sandboxmatrix/config`) and update the signature.
  → moved to `pkg/sandboxmatrix/config` (old package aliases it for
  the remaining control-plane consumers).
- `config.DefaultSandboxNamespace` is used by the CLI
  (`pkg/cli/cmds/server.go`) and the controller — preserve the shared
  namespace default in a kept package. → `pkg/sandboxmatrix/config`.
- `config.ValidateAdvertiseHostname` is used by the gateway
  (`pkg/sandboxmatrix/grpc/cert.go`) — preserve hostname validation
  in a kept package. → `pkg/sandboxmatrix/config`.
- Transitive: `pkg/sandboxmatrix/controller.go` imports `pkg/metrics`,
  which imports both removed packages `pkg/daemons/config` **and**
  `pkg/agent/https` (`pkg/metrics/metrics.go:10`); `pkg/util` also
  imports the config package — break all these edges (move the shared
  constants/validation, or the importing helpers, into kept packages)
  before deleting `pkg/daemons/config` or `pkg/agent`. → the agent
  metrics router moved to `pkg/agent/https` (pkg/metrics keeps the
  shared registry); `util.GetTokenHash` now takes the token fields
  plainly instead of `*config.Control`.
- `pkg/deploy` imports `pkg/agent/util` (`pkg/deploy/controller.go`) —
  move that helper into a kept package before removing `pkg/agent`.
  → `HasSuffixI` moved to `pkg/util` (also unblocks
  `pkg/configfilearg`, the other kept importer).

After #702, `go list -deps` on `pkg/sandboxmatrix`, `cmd/sandboxcli`,
`pkg/deploy`, `pkg/configfilearg` and `pkg/metrics` contains none of
`pkg/daemons/*`, `pkg/agent/*`, `pkg/server` or `pkg/etcd` — the
deletion PR can remove the Remove set without touching the kept
surface.

Ordering: add a Phase 0 step that **names the replacement entrypoint
for `sandboxmatrix.Register`** before deleting `pkg/server` wiring —
today `pkg/server/server.go:263` is its only caller. The cluster-mode
install path (manifests + CRDs + gateway Service) does not start the Go
reconciler, so the new entrypoint must be explicit (e.g. a cluster-mode
subcommand of the standalone binary or a dedicated controller binary)
before the wiring is removed.

The execution PRs (go.mod split, shared-dependency extraction,
reconciler entrypoint, control-plane deletion, server-command reshape)
follow as separate changes.

### D3 — generic Kubernetes support

The sandbox layer already speaks client-go + CRDs + Lease + EndpointSlice.
Work required to call it generic:

- No k3s-specific assumptions in `pkg/sandboxmatrix` (node labels, data dir
  layout, service CIDR discovery) — resolve from standard APIs.
- Publish the sandbox layer's install path (manifests + CRDs + gateway
  Service) as a supported mode on upstream k8s conformance-tested clusters.
- Cluster mode is an optional install onto a conformant cluster — the
  k8e binary no longer embeds one. The sandbox layer treats any target
  cluster (including a k8e-installed one) as a conformant target.

## Open questions (owner confirmation on the Goal page)

1. **Scope of "单进程服务"** — this KIP reads it as *k8e's own server process
   (control-plane embedding + sandbox services)*, not a Zig rewrite of the
   Kubernetes control plane. If the owner means the latter, the plan below
   needs a full re-scope.
2. **helm-controller** — drop entirely, or keep behind a flag for the
   transition releases?
3. ~~**k3s patch overlay**~~ — **resolved 2026-12-19, then superseded by
   the 2026-12-20 removal decision**: the patch-by-patch audit
   ([kip-34-patch-audit.md](kip-34-patch-audit.md)) classified all 60
   commits across the seven k3s forks. The 14-patch overlay it proposed
   was the *replace* path; D2 now removes the embedded control plane
   instead, so that overlay is **not carried**. Audit findings that
   remain relevant to the kept surface: the cri-tools "Make embeddable"
   patch (the embedded `crictl` command survives) and the klog/v2
   embedding semantics (if the standalone binary keeps the defer-recover
   logger pattern). The apiserver/etcd/registry-mirror patches are moot
   — their consumers are deleted.

## Phased plan (aligned with roadmap 2.0)

### Phase 0 (2026 Q4 – 2027 Q1) — remove the control plane, baseline the kept surface

- Extract the shared dependencies of the kept surface **first**
  (see D2 dependency list: `SandboxConfig`, `DefaultSandboxNamespace`,
  `ValidateAdvertiseHostname`, `pkg/agent/util`, `pkg/metrics`/
  `pkg/util` config edges) and name the replacement entrypoint for
  `sandboxmatrix.Register` (currently only called from
  `pkg/server/server.go:263`).
- Delete the embedded control plane per the D2 removal inventory
  (daemons/control, executor, agent, server wiring, etcd, k3s aliases);
  standalone `sandboxcore` becomes the default binary. *(this is the
  critical-path item — it replaces the former "build with upstream
  k8s.io/kubernetes" item, which the 2026-12-20 decision retired)*
- Switch cluster-mode k8s libraries (client-go/apimachinery/api) to
  upstream tags; `pkg/sandboxmatrix` imports no `k8s.io/kubernetes`
  control-plane code, so no overlay is carried.
- Drop helm-controller; replace HelmChart staging with raw manifests.
- Zig service skeleton for the Actor control plane (net-new code, no Go port
  yet): process supervision, config, mTLS listener seam for PQC (roadmap).
- Patch audit retained as evidence for the removal decision (merged as
  #700); the overlay it proposed is not carried.

### Phase 1 (2027 Q1–Q2) — Zig beachhead

- Actor control plane MVP in Zig (registered-session store, Actor lifecycle
  RPCs), talking to the same CRDs.
- gRPC gateway gains a Zig front door (mTLS termination seam, PQC-ready).
- Sandbox layer validated on at least one non-k8e conformant cluster.

### Phase 2 (2027 Q2–Q3) — port by seam

- Port `pkg/sandboxmatrix` controller + orchestrator hot paths to Zig,
  keeping CRDs and the gRPC contract stable.
- Actor state backed by the standalone core's store (SQLite / KIP-1 /
  KIP-29 backends) — no embedded etcd remains.

### Phase 3 (2027 Q4+) — consolidation

- The last Go surfaces are retired; the cluster controller is the Zig
  core service installed as a controller Pod, not a Go binary.
- Standalone + cluster-on-k8s deployment documented and benchmarked.

## Consequences

- **Compat:** CLI / Skill / MCP contracts are unchanged (roadmap 2.0
  zero-breakage pillar). The k8e server's k3s-derived flags that make no sense
  upstream (e.g. k3s-specific experimental flags) are deprecated in 2.0.
- **Risk:** upstream staging libs build differently than the k3s fork (k3s
  trims vendoring); expect build-graph churn in Phase 0 — contained by the
  Zig build graph, which already drives Go compilation.
- **Performance:** no regression target change; the <100MB single binary and
  60s startup are preserved by construction (fewer forks, one Zig runtime).
