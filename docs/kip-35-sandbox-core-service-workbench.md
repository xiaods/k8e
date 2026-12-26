# KIP-35: k8e-sandbox core service — web workbench, embedded pi+loopx agent, standalone-first with optional Kubernetes scale-out

| Author | Updated | Status |
|--------|---------|--------|
| @xiaods | 2026-12-18 | Draft — product direction set by the project owner; asset reuse inventory complete; phased plan below. |

## Summary

k8e-sandbox 2.0 is a **sandbox runtime product**, not a Kubernetes
distribution. Four decisions define the product form factor:

1. **A core service owns the sandbox lifecycle** — create, manage, converse,
   assign tasks. It replaces the "Kubernetes dashboard" role: users never
   need to see or operate Kubernetes.
2. **A web workbench is the primary frontend** — create/manage sandboxes,
   talk to them, and arrange tasks from one screen.
3. **Every sandbox ships with an embedded agent**: the **pi agent**
   auto-starts on sandbox boot with **loopx** skills baked in. Anything said
   to a sandbox is routed into its pi session; loopx governs goal → todo →
   verify execution inside the sandbox.
4. **Two deployment modes**:
   - **Standalone (default, local-first)**: *no Kubernetes at all*. The core
     service drives sandboxes directly on the host through containerd +
     gVisor (`runsc`), with local state. One binary, one command.
   - **Cluster (optional, for horizontal scale)**: connect to and manage an
     existing Kubernetes cluster, install the k8e-sandbox control plane on
     it, take over nodes, and launch gVisor sandboxes there.

This KIP operationalizes the product half of the
[Sandbox 2.0 roadmap](roadmap-sandbox-2.0.md); it builds on the language and
dependency decisions in [KIP-34](kip-34-zig-first-single-process-service.md)
(Zig-first, k3s decoupled) and absorbs the roadmap's Actor-Worker model as
the core service's internal architecture.

## Background

Today k8e-sandbox is a feature of the k8e Kubernetes distribution: the
sandbox matrix embeds in the k8e server, sessions are Pods, state lives in
CRDs, and the only frontends are a CLI (`k8e-sandbox-cli`, 30 commands) and
MCP. An operator must run and understand a Kubernetes cluster to use a
sandbox — that is the adoption ceiling this KIP removes.

The owner's direction (2026-12-18): a core service replaces the Kubernetes
panel; a web workbench fronts it; sandboxes carry pi + loopx internally;
standalone machines need no Kubernetes; clusters are an opt-in scale-out
backend.

**loopx** (github.com/loopx-project/loopx) is the control plane for 24/7
always-on agents: long-horizon goals become todos with replanning, human
sign-off, and verifiable results, with local-first (SQLite) state and a
Workbench web UI of its own. It is harness-neutral (Codex, Claude Code,
custom runtimes) and installs skills into the agent
(`loopx workflow-skills --install`).

## Decision

### D1 — the core service

One process, `k8e-sandbox` (Zig-first per KIP-34), that owns:

- **Sandbox lifecycle**: create/start/stop/destroy, warm pooling, snapshot
  and restore (the Actor-Worker model: the core service holds Actor state;
  Workers are sandbox runtimes).
- **Workbench fronting**: the fleet-level index page (sandbox list + links)
  and the authenticated proxy into each sandbox's embedded LoopX Workbench
  (D2) — the workbench, not the core service, is the conversation and
  agent-management surface.
- **Task assignment**: goals handed to a sandbox are delivered into its
  loopx instance (via sandboxd); status (todos, approvals, evidence) is
  read back from loopx for the fleet view.
- **Identity and egress**: API keys, per-sandbox egress allowlists (carry
  over the CNP semantics as host-level rules in standalone mode).
- **Model-traffic proxy**: all model-provider traffic from sandboxes goes
  through the core service (owner decision 2026-12-18, open question 5).
  pi is configured with the proxy URL + a sandbox-scoped token instead of
  raw provider keys, so provider credentials never land inside a sandbox.
  The proxy enforces per-tenant provider auth, rate limits, and an audit
  trail at one point; per-sandbox egress allowlists no longer need model
  provider FQDNs (package mirrors like pypi/npm stay direct).

The existing gRPC `SandboxService` contract stays as the programmatic
surface — CLI, MCP, and the workbench are all clients of the same core
service.

### D2 — the web workbench: LoopX Workbench, embedded per sandbox

**Decision (owner, 2026-12-18): embed the LoopX Workbench — do not build a
bespoke frontend.** Every sandbox starts its own LoopX Workbench on boot,
and that workbench manages the agent processes inside that sandbox (the pi
session, its goals, todos, approvals and verification evidence).

The split of responsibilities:

- **Per sandbox — LoopX Workbench (embedded)**: agent-process management.
  Conversation with the sandbox happens through its workbench; goals
  assigned to the sandbox become loopx-managed work visible there.
- **Fleet level — the core service**: create/manage/destroy sandboxes,
  runtime class / resources / snapshot / env, and the entry page that lists
  sandboxes and routes into each one's workbench. The core service proxies
  and authenticates workbench traffic (same trust path as the KIP-24
  expose proxy: Gateway → sandbox HTTP surface → in-sandbox port), so each
  workbench is reachable at a stable URL without exposing raw sandbox
  ports.

This keeps the frontend surface zero-cost (loopx maintains the workbench)
and puts agent-process management exactly where the agent state already
lives — inside the sandbox, local-first.

### D3 — embedded pi + loopx in every sandbox

The sandbox image ships (or bootstraps) the pi agent; on first boot the
sandbox auto-starts pi with loopx skills baked in, and starts the **LoopX
Workbench** (D2) that manages the agent processes inside the sandbox.
sandboxd (Zig, PID 1, :2024) remains the in-sandbox supervisor: it starts
pi and the workbench, and exposes the local exec/files/pty surface the
core service already uses. (Skills are baked into the image — see below —
so sandboxd carries no skills mount/update duty.)

Provisioning facts (audited against the local installs, 2026-12-18; Spike B
verified the image-level claims 2026-12-18):

- **pi** — npm package `@earendil-works/pi-coding-agent` (launcher `pi`,
  config dir `.pi`); ships as a Node module, and the sandbox image already
  carries Node. pi's `--mode rpc` (newline JSON-RPC on stdin/stdout) is the
  long-lived session shape sandboxd supervises.
- **loopx** — PyPI package `loopx` (v2.4.x), requires Node.js 24.21.0+;
  skills install with `loopx workflow-skills --install`. The sandbox image
  already carries Python 3.11. **Skills are baked into the image** (owner
  decision 2026-12-18): the image build runs the skills install, so every
  sandbox boots with the loopx skills present — no runtime mount, no
  sandboxd update path. Skills update with the image (rebuild/pull), which
  keeps first-boot offline-friendly.
- **loopx workbench — NOT in the PyPI package** (discovered in Spike B):
  the workbench installs separately — git clone + npm build per the loopx
  repo's `apps/workbench/docs/install-agent.md` (default layout
  `~/.local/share/loopx-workbench`), and the LoopX Core it proxies is
  another separate process (`loopx.entrypoint chat`). Plain agent sessions
  don't need Core; goal listing does. Baking the workbench into the image
  is deferred with the conversation-transport decision (open question 4);
  sandboxd's workbench supervision stays best-effort until then.

So the image gain is the pi + loopx package installs plus an entrypoint
contract: `npm install -g @earendil-works/pi-coding-agent` + `pip install
loopx` + `loopx workflow-skills --install` (at build time), then sandboxd
starts a pi rpc session on boot (stdin pipe held open; the transport that
drives it is open question 4). pi reaches model providers through the core
service's model-traffic proxy (D1) — the session gets a proxy URL +
sandbox-scoped token, never a raw provider key. Verified structurally in
Spike B: the supervised session logs "No models available" on boot, i.e.
provider credentials are absent inside the sandbox by construction.

Conversation flow: workbench/CLI/MCP → core service → sandboxd → pi session
→ loopx skills govern execution. Task results and verification evidence flow
back the same path.

### D4 — standalone and cluster modes

**Standalone (default).** No Kubernetes anywhere:

- containerd (already built by the Zig build graph) + gVisor `runsc`
  (shim: `containerd-shim-runsc-v1`) launch sandboxes as local containers.
  Unlike containerd, runsc is **not** in the build today — Spike A must
  settle its delivery (bundle vs first-run download) and the host
  prerequisites (root or user namespaces, kernel support).
- state (sessions, snapshots index, API keys) in local SQLite — local-first
- egress control via host-level rules (the CNP semantics re-expressed)
- warm pool + suspend/resume run in-process

**Cluster (optional).** For horizontal scale:

- the operator points the core service at a Kubernetes cluster (any
  conformant one — KIP-34 D3)
- the control plane installs onto the cluster (the existing
  sandboxmatrix/orchestrator path, CRDs, RuntimeClass gvisor)
- the core service takes over labeled nodes and schedules sandboxes there
- the same core-service API serves both modes; the mode difference is
  entirely behind the Worker seam

### D5 — what happens to the k8e distribution

k8e (the Kubernetes distribution) remains a separate product. k8e-sandbox
2.0 ships as its own single binary that *can* use a Kubernetes cluster as a
backend but does not require one. The 2026-12-20 removal decision (KIP-34
D2) makes standalone `sandboxcore` the default binary and deletes the
k3s-derived embedded control plane; cluster mode installs
`pkg/sandboxmatrix` onto an existing conformant cluster with no embedded
apiserver/etcd/kubelet.

## Asset reuse inventory (audited 2026-12-18)

| Asset | Disposition |
|-------|-------------|
| `sandboxd` (Zig PID 1, exec/files/pty/background/transcript/events) | **Keep** — becomes the in-sandbox supervisor for pi + loopx |
| `pkg/sandboxmatrix/grpc` (SandboxService, orchestrator, expose, tls) | **Keep** — cluster-mode Worker backend; the API contract carries into standalone |
| `pkg/sandboxlayer` (CAS layerstore) | **Keep** — snapshot/restore for both modes |
| Warm pool / idle reaper / GC loops | **Keep** — re-homed into the core service (standalone: in-process; cluster: leader-elected as today) |
| `pkg/sandboxcli` (30 commands) | **Keep** — CLI client of the core service |
| `pkg/sandboxmcp` | **Keep** — MCP entry, same backend |
| `pkg/sandbox/e2b` | Removed in 2.0 Phase 0 (roadmap; PR #690, merged 2026-12-18) — n/a |
| k8e k3s-derived server/agent/bootstrap | **Remove** per KIP-34 D2 (2026-12-20) — the embedded control plane is deleted; standalone `sandboxcore` is the default binary |
| Web frontend | **New** — the workbench (D2) |
| Standalone containerd/gVisor backend | **New** — the local Worker implementation |
| pi/loopx sandbox integration | **New** — image + sandboxd supervision (D3) |

## Open questions (owner confirmation on the Goal page)

1. ~~**Workbench build vs embed**~~ — **resolved 2026-12-18: embed the
   LoopX Workbench, one per sandbox** (see D2). Remaining derivative: the
   core service's fleet-level page is a thin index (sandbox list + links)
   until review says otherwise.
2. ~~**pi provisioning**~~ — **resolved 2026-12-18 (Spike B): baked into
   the sandbox image** — `npm install -g @earendil-works/pi-coding-agent`
   at build time; image carries pi 1.10.0, Node pinned to the 24.x line
   with a build-time ≥ 24.21.0 floor check. Update path = image
   rebuild/pull.
3. ~~**loopx skills mount**~~ — **resolved 2026-12-18: baked into the
   sandbox image** (build-time `loopx workflow-skills --install`); skills
   update with the image, no runtime mount.
4. **Conversation transport**: the workbench proxies conversation into pi
   (workbench → pi in-sandbox); the core service only fronts workbench
   HTTP. Confirmed lean: no separate core-service chat transport — the
   workbench is the conversation surface. Spike B note: sandboxd supervises
   the pi rpc session (stdin pipe held open, no writer yet); the workbench
   → pi wiring lands here, together with the workbench's in-image bake
   (the workbench installs separately from the PyPI package — see the
   provisioning facts in D3).
5. ~~**Model API egress**~~ — **resolved 2026-12-18: core-service proxy for
   model traffic** (see D1). Provider keys stay in the core service;
   sandboxes get a scoped proxy token. Remaining derivative: proxy
   protocol (OpenAI-compatible pass-through vs provider-aware routing) —
   decide at Spike B.

## Phased plan (aligned with roadmap 2.0)

### Phase 0 (2026 Q4 – 2027 Q1) — decision + spikes

- This KIP + roadmap refresh (this change)
- Spike A — **delivered 2026-12-18** (probe level,
  `sandbox/spike-a-standalone-probe.sh`): gVisor sandboxes run standalone
  (no Kubernetes) via containerd + runsc. Findings:
  - **runsc delivery = download, not bundle**: the GitHub release tarball
    (`gvisor-<arch>.tar.zstd`, ~180MB per arch) carries runsc +
    `containerd-shim-runsc-v1` + `gvisor-bin/`; install = extract to
    /usr/local/bin. Airgap = download once, stage locally.
  - **host prerequisites**: arch-matched build (x86_64 binaries on ARM
    hosts under Rosetta die on `pidfd_open` — ENOSYS); cgroup v2
    delegation with no internal processes in the sandbox host cgroup
    (automatic on systemd hosts; nested containers need the
    park-processes dance the probe encodes); iproute2 + iptables on the
    host for runsc networking; containerd state on a non-overlay backing
    (nested-container quirk only).
  - **seam correction**: this KIP previously said "drive it through the
    existing SessionExecutor seam" — no such type exists in the tree; the
    cluster seam is the sandboxmatrix orchestrator (client-go → Pods).
    The standalone Worker seam (what the core service calls instead of
    the orchestrator) is defined with the Worker implementation, not
    discovered.
  - the containerd-shim path (`ctr run --runtime io.containerd.runsc.v1`)
    is flaky inside the nested probe environment (docker-in-docker
    cgroup/stdio quirks); validate it on a real Linux host before wiring
    the Worker. `runsc do` is reliable and was the end-to-end proof.
    Note: the existing `hack/e2e` L2 suite exercises kubelet → containerd
    → runc, NOT `io.containerd.runsc.v1` — a passing L2 run does not
    validate the host shim path. A dedicated host-side shim check (or a
    runsc-runtime E2E suite) is prerequisite work for the Worker gate.
- Spike B — **delivered 2026-12-18** (image + supervision): sandbox image
  with pi + loopx baked (Node pinned to 24.x with a ≥ 24.21.0 floor check,
  build-time `loopx workflow-skills --install` into pi's skill dir),
  sandboxd supervising the pi rpc session, verified end-to-end by
  `sandbox/spike-b-verify.sh` (readiness, versions, skills, session
  liveness, scripted rpc round-trip). Deferred: the workbench's in-image
  bake (installs separately from the PyPI package — D3 provisioning facts)
  and the conversation round-trip through it (open question 4). Image
  size: ~1.4GB — see Consequences. Runs as the non-root `node` user
  (uid 1000; the `sandbox` user was replaced by the base image's built-in
  one). Transition note: workspace PVCs written by the root-era image
  keep root ownership; until the warm-pool resume path migrates or
  re-provisions such claims (Phase 1), a resumed root-era workspace may
  hold files the non-root daemon cannot overwrite or delete.
- Core service skeleton — **delivered 2026-12-18** (PR #691): HTTP fleet
  API + JSON-persisted store + workbench proxy seam; SQLite and the gRPC
  front door land with the standalone MVP.
- Spike C — **delivered 2026-12-18** (probe level,
  `sandbox/spike-c-checkpoint-probe.sh`): `runsc checkpoint -image-path`
  wrote a checkpoint image and stopped the original container. After
  `runsc restore -detach` into a fresh container, the probe checked that
  the heartbeat file grew from its first positive line count while the
  restored container was running. Verification of restored file contents
  and shell counter state remains open. The benchmark suite on a real
  Linux host still needs to measure restore latency for the 500–800ms
  same-node P95 target.
- Actor/WorkerPool minimal prototype — **delivered 2026-12-19** (in the
  core service): the pillar 1 state machine behind `/v1/workers` +
  `/v1/actors` — Actors are the stateful scheduling unit (running ↔
  sleeping with a checkpoint ref, Spike C's primitive), scheduled onto
  logical Workers with finite capacity (most-free-slot policy, not
  sticky across sleep/wake). Producing checkpoints and driving real
  containerd/runsc Workers is the Worker implementation's job
  (Spike-A-follow-up); the prototype proves scheduling, capacity
  accounting, persistence, and the API surface.
- Workbench proxy — **delivered 2026-12-21** (`/w/{id}/...` in the core
  service; `runtime.workbenchRequest`): the fleet-level HTTP proxy
  into the sandbox's embedded LoopX Workbench (:8796, supervised by
  sandboxd's agent.zig) through the Worker runtime's exec path (runsc
  exec + an in-sandbox curl to localhost:8796, transparent
  status/body/content-type passthrough). A missing Actor 404s before
  runsc is invoked; transport failures answer 502. Caller
  authentication and per-Actor authorization remain open work — the
  listener's loopback binding does not authenticate callers. The
  conversation transport itself (browser WebSocket → workbench) remains
  open question 4 — this proxy is the HTTP plane the workbench UI and
  its API ride on.
- Stress benchmark extended — **delivered 2026-12-26** (pillar 2/3
  data): the control-plane stress run now reports the suspend/resume
  latency DISTRIBUTION (P50/P95/P99 histograms, not just the average)
  and the growth ramp reaches 50k Actors. Numbers (macOS arm64,
  ReleaseFast, 4 threads, 10s): Phase A 1039 lifecycles/s (4155
  mutations/s), sleep P50/P95/P99 = 0.5/1.5/2.0 ms, wake identical —
  the store-side suspend/resume cost is ~three orders of magnitude
  below pillar 2's sub-second target (that target is runsc
  checkpoint/restore itself, measured in Spike C; this proves the
  control plane does not add a visible tax). Phase B: the snapshot
  render scales linearly — 1.5 ms @ 10k Actors, 7.2 ms @ 50k (7.7 MB),
  ~8.4k creates/s including snapshots at 50k. The O(store-size)
  snapshot remains the pillar-3 motivator: at 50k Actors every mutation
  pays a 7 ms render, which is exactly the dedicated-plane case.

- Workbench token — **delivered 2026-12-23, runtime-injected** (the
  `/w/{id}/` proxy's authentication, #712): the embedded workbench
  requires a bearer token (LOOPX_WORKBENCH_TOKEN, >= 16 chars). The
  token is injected at RUNTIME, never baked into the image: the
  launcher writes it into the OCI process env (`config.json`'s `env` —
  standalone `createBundle` from K8E_SANDBOX_WORKBENCH_TOKEN; cluster:
  the k8e-sandbox-workbench Secret through the Pod env), sandboxd reads
  its own environ (a /proc/self/environ scan — sandboxd links no libc)
  and forwards it to the supervised workbench. The image config
  carries no credential at all; inside a sandbox the value sits in
  PID 1's environ (and the children PID 1 supervises).
  Alpha model: ONE shared token — known limitations recorded: the
  value reaches Actor-controlled code through the in-sandbox curl argv
  (a curl-config-file follow-up only hides it from ps); the Worker API
  boots Actors from caller-staged rootfs, and any launch-env delivery
  reaches a caller-chosen PID 1, so a staged image's init receives the
  shared token (only per-sandbox tokens close this); and rotating the
  Worker's bearer does not propagate to running, warm or restored
  Actors (no revocation — a partial rollout can serve new Actors while
  receivers still enforce the prior value). The /w/{id}/ proxy also
  does not yet authorize callers per Actor (needs an auth frame).
  Per-sandbox tokens, Worker API authorization and a rotation story
  are the cluster-GA hardening items.

- Warm pool — **delivered 2026-12-21** (`sandboxcore/src/warm_pool.zig`,
  `POST /v1/warm-pool/claim|reconcile`): KIP-25's warm-pool semantics on
  the Actor store — pre-started running Actors (tenant-less, warm-marked)
  that a create request adopts atomically instead of paying the
  cold-start bundle+create+start path. ensure() tops the pool up to its
  target through the Worker runtime; claim() binds the oldest warm Actor
  to a tenant (FIFO, under the Actor's lifecycle gate — a racing
  delete/reconcile cannot interleave); reclaim() drops warm Actors idle
  past the TTL (stop + file removal + delete, fail-closed on unverified
  stops). The pool pass is a store mutation and is intended for the
  daemon's periodic tick. 6 unit tests on the shared fake-runsc fixture
  (105/105 sandboxcore tests pass on both Zig versions).
- Worker reconciliation — **delivered 2026-12-21**
  (`sandboxcore/src/reconcile.zig`, `GET|POST /v1/reconcile`): converges
  the Actor state machine with `runsc list`'s ground truth. collect()
  builds the drift — a running Actor whose sandbox is gone (crash/lost
  host), a container that is not running, a container past a sleeping
  Actor (post-checkpoint stale), and orphan containers nothing owns.
  heal() applies only the safe healings: stopping containers no live
  Actor owns and removing their files once runsc confirms they are
  gone (.present keeps them unhealed, never counted as cleaned up).
  The policy-needing kinds (restart vs mark-lost) are reported, never
  auto-applied. Healing changes no Actor record, so the POST is not a
  store mutation. 11 unit tests on the shared fake-runsc fixture
  (77/77 sandboxcore tests pass on both Zig versions).
- Standalone Worker (runsc driver) — **delivered 2026-12-21**
  (`sandboxcore/src/runtime.zig`, wired into the Actor routes): the
  Worker seam Spike A/C defined, as a pure-Zig subprocess supervisor
  over the `runsc` binary — no containerd, no Kubernetes. The Actor
  lifecycle now performs the real operations: schedule creates the OCI
  bundle + `runsc create/start` (a failed `start` deletes the created
  container); sleep runs `runsc checkpoint -image-path=<ckpt>` (Spike
  C's suspend); wake runs `runsc restore -detach` from that image into
  the Actor's own id; delete kills and deletes the container, then
  `runsc list` must confirm it is gone before the record may be
  removed (a still-present container keeps the Actor tracked) and the
  Actor-owned bundle/checkpoint files are dropped. `exec` (`runsc exec
  <id> <argv...>`) is a driver helper, not a delivered Actor route:
  Actor `/exec` requests return 404 — it is the primitive the
  reconciliation/heartbeat work builds on. Host prerequisites stay
  Spike A's (downloaded, arch-matched runsc; cgroup v2 without
  internal processes; iproute2/iptables). Every invocation is recorded
  for diagnostics, with its actual outcome (exit code, timeout, or
  spawn failure); failures map to 502 with the store left un-modified,
  and a failed start rolls the scheduling back. Each Actor lifecycle
  route (create/sleep/wake/delete) holds a per-Actor lock across
  validation, the runsc effect, and the store commit, so concurrent
  requests for one actor cannot interleave; sleep/wake pre-reserve
  Worker capacity and prepare the store transition before invoking
  runsc, then commit allocation-free once the sandbox obeyed. 12 unit
  tests drive a fake `runsc` shell script, so they run anywhere
  (66/66 sandboxcore tests pass on Zig 0.17.1, the version CI pins).
  The containerd-shim path Spike A found flaky is not used: the Worker
  talks runsc directly. What remains: real-host validation of the
  whole lifecycle (the unit tests prove the command surface, not
  gVisor itself — OrbStack is unavailable in this environment), the
  sandbox image staging the bundle rootfs consumes, and Worker
  capacity reconciliation against `runsc list`.
- Control-plane stress framework — **delivered 2026-12-19**
  (`zig build stress`, `sandboxcore/src/stress.zig`): concurrent mixed
  lifecycle + growth-ramp harness with per-op latency and snapshot-cost
  reporting. Baseline (aarch64 Linux, per-mutation snapshot workload
  matching main.zig's persist path; ranges across five runs on a shared
  VM): ~1.1-1.5k lifecycles/s (4.3-5.9k mutations/s) at ~1k actors;
  mutation 0.38-0.52 ms + snapshot 0.29-0.42 ms per mutation; snapshot
  render grows linearly (0.19 ms @ 1.5k → 1.35 ms @
  11k actors, ~150 KB/1k) — at the roadmap's 100k-1M sessions the
  per-mutation snapshot would cost 12-120 ms, confirming the need for
  pillar 3's dedicated incremental control plane. These numbers are
  its baseline.

### Phase 1 (2027 Q1–Q2) — standalone MVP + workbench integration

- Standalone mode: create/manage/destroy, snapshot/restore, warm pool
- Fleet index (sandbox list/create/manage) + authenticated per-sandbox
  workbench proxy
- pi + loopx + workbench auto-start in every sandbox; task assignment
  end-to-end (goal in → loopx todos → verified result out)
- Cluster mode alpha — **install surface delivered 2026-12-23** (kube
  client + ClusterRuntime + install manifests + controller image): the
  k8s API seam the standalone Worker's runsc driver occupies on a single
  host. `kube.zig`: Config
  from env (K8E_SANDBOX_KUBE_API unset = standalone; the mode switch is
  one variable) or a kubeconfig state-machine parser, a Transport seam
  (std.http.Client + custom CA + bearer token in production, a
  call-recording fake in tests; client-cert auth is a documented
  std-TLS limitation — alpha uses RBAC-bound tokens, including the
  in-cluster SA token file), and Pod lifecycle (create with
  runtimeClassName gvisor + sandboxd :2024, get with phase/podIP
  parsing, delete, list by managed label). `cluster_runtime.zig`:
  schedule = createPod + poll to Running (409 = reclaim; Failed/Succeeded
  fast-fail), exec = sandboxd HTTP on the Pod IP — NOT the k8s exec
  subresource (the sandboxd surface already exists; std's HTTP client
  keeps us off SPDY), delete with 200/404 tolerated; sleep/wake are
  gVisor host features the cluster path does not expose in alpha
  (delete + recreate instead). `sandbox/cluster/manifests.yaml`:
  Namespace + SA + Role/RoleBinding (Pod CRUD only — no CRDs, the
  Actor state lives in the controller's own state file) + one-replica
  Deployment + Service; README records the gvisor RuntimeClass
  prerequisite and the standalone/cluster difference table. The
  service-side switch — main selecting `ClusterRuntime` from
  `K8E_SANDBOX_KUBE_API` — is the next step: until it lands, a
  cluster-configured controller exits with `ClusterModeNotWired`
  instead of silently running standalone, and the install manifests
  carry a NetworkPolicy because the fleet API has no auth in alpha.

### Phase 2 (2027 Q2–Q3) — density + cluster GA

- Actor-Worker suspend/resume under the core service (roadmap pillar 1–2)
- High-churn control plane (pillar 3) — the core service IS that plane
- Cluster mode GA: node takeover, per-node capacity, gVisor scheduling
- PQC on the core service's mTLS (roadmap pillar 7)

### Phase 3 (2027 Q4+) — GA

- Production hardening, migration tooling (cluster mode inherits the
  sandbox matrix upgrade path), public benchmarks

## Consequences

- **Compat**: CLI/Skill/MCP contracts unchanged — all three become clients
  of the core service; the gRPC SandboxService wire contract stays.
- **Adoption**: no Kubernetes required to run a sandbox — the k8s cluster
  becomes a scale-out choice, not an entry fee.
<!-- coderabbit-ai-generated:v1 -->

<!-- coderabbit-ai-generated-section:v1:0763fdbe6f6fe46a1ef01b1b9cf0ba196082fe48ef68d111f3510561df66f8ed -->

- **Risk**: the standalone Worker is a new execution path (containerd +
  runsc directly); mitigated by keeping the seam identical to the cluster
  path and validating both against the same test suite. Spike A recorded
  the host prerequisites (see the phased plan) and confirmed gVisor runs
  standalone on a Linux VM; the shim-path validation on a real Linux host
  is the first Worker-implementation task. Spike C observed the heartbeat
  file grow after restore in a minimal sandbox. Restored state and
  GB-scale restore latency still need validation.

<!-- /coderabbit-ai-generated:v1 -->
- **Identity**: k8e-sandbox is now a product; the k8e distribution is a
  backend option. Docs, landing surface, and naming follow.
- **Image size**: the sandbox image with the baked agent stack is ~1.4GB
  (node:24-bookworm-slim base, python3.11 from Debian sources, node_modules
  for pi/tsx/typescript + loopx + skills). Warm-pool cold-start and the
  roadmap's TTFI/density targets must budget for this; trimming (pruning
  pi's npm dependency tree, sharing layers with the image streaming pillar)
  is Phase 1 work.
