# KIP-34 Phase 0: k3s fork patch audit

| Author | Updated | Status |
|--------|---------|--------|
| @xiaods | 2026-12-20 | Audit complete (2026-12-19); 2026-12-20 removal decision supersedes the overlay proposal — retained as evidence, not carried. See the revised Recommendation below. |

This audit answers KIP-34 open question 3: *which k3s behaviors are
load-bearing for k8e?* It enumerates every patch the k3s-io forks carry
on top of the upstream releases k8e's `go.mod` replaces, and classifies
each as **keep** (carry in the thin overlay), **drop** (k3s-specific, not
needed), or **reimplement/track** (version alignment that upstream
tracking handles differently).

**Navigation:** the 2026-12-20 owner decision removes the embedded
control plane rather than carrying the overlay this audit proposed. The
classification below is preserved as the evidence for that decision;
see [Recommendation — revised for the removal decision](#recommendation--revised-for-the-2026-12-20-removal-decision-kip-34-d2)
for what still applies to the kept surface.

Method: GitHub compare API between the upstream tag and the k3s tag for
each fork (2026-12-19). Commit subjects are the patch units; file lists
are summarized by area. The compare API caps `files` at 300 per response
— containerd and cri-dockerd touch more files than shown; the commit
classification is the primary material.

## Summary

| Fork | k8e replace | Upstream tag | k3s tag | Patches | Files |
|------|-------------|--------------|---------|---------|-------|
| k3s-io/kubernetes | `k8s.io/kubernetes` + all staging | v1.37.1 | v1.37.1-k3s1 | 25 | 35 |
| k3s-io/containerd/v2 | `github.com/containerd/containerd/v2` | v2.3.4 | v2.3.4-k3s1 | 8 | 300+ (API cap) |
| k3s-io/etcd | `go.etcd.io/etcd/*` (7 modules) | v3.7.1 | v3.7.1-k3s1 | 4 | 9 |
| k3s-io/cri-dockerd | `github.com/Mirantis/cri-dockerd` | v0.3.19 | v0.3.19-k3s5 | 16 | 300+ (API cap) |
| k3s-io/klog | `k8s.io/klog` | v1.0.0 | v1.0.0-k3s2 | 4 | — |
| k3s-io/klog/v2 | `k8s.io/klog/v2` | v2.140.0 | v2.140.0-k3s1 | 2 | — |
| k3s-io/cri-tools | `sigs.k8s.io/cri-tools` | v1.37.0 | v1.37.0-k3s1 | 1 | — |

**Total: 60 commits.** The load-bearing subset — patches whose behavior
k8e actually exercises — is a fraction of that. The majority is k3s
process-embedding (node+agent in one binary), k3s release tooling, and
dependency-version alignment k3s maintains against its own k8s pin.
(Three of the embedding patches are the exception: k8e's executor
consumes the apiserver startup hooks directly, so those two carry — see
the kubernetes section.)

## k3s-io/kubernetes (25 patches, 35 files)

### Drop — k3s process embedding (k8e has its own server/agent shape)

These exist because k3s runs apiserver/kubelet/controller-manager as
goroutines inside one binary with a custom startup sequence. Two of
them ARE consumed by k8e and moved to Keep below: its executor reads
`apiapp.StartupConfig` and calls `NewAPIServerCommand(ctx.Done())`
(`pkg/daemons/executor/embed.go`), and the control plane blocks in
`waitForAPIServerHandlers` until the startup handler/authenticator are
published (`pkg/daemons/control/server.go`, via
`executor.APIServerHandlers`). Dropping those two without replacements
breaks the upstream-switch build.

| Patch | Area |
|-------|------|
| Set all sources so node+agent in the same process doesn't get restricted | process embedding (`pkg/capabilities`) |
| Wait for kube-apiserver for 2 minutes for slow (ARM) systems | k3s startup |
| Cache loopback cert in the certs dir if set | k3s cert management |
| Make kubelet.sock path changable | k3s paths |
| Update kubernetes service on start for port changes | k3s service rebinding |
| Allow override of "kubernetes" endpoint port | k3s port override |
| Don't check for cpuset cgroup, not always required? | k3s agent robustness |
| Don't ever select the flannel bridge or cni bridge | k3s networking |
| If you can't set hashsize on nf_conntrack don't fail | embedded kube-proxy robustness |
| Ignore nfacct init error in kube-proxy | embedded kube-proxy robustness |
| only use the resolved name if port was zero | k3s resolver (`apimachinery/net`) |
| Hide deprecated warnings | log noise |

### Drop — release tooling

| Patch | Area |
|-------|------|
| Add tag.sh script | release tooling (`tag.sh`) |
| Add Vagrantfile | dev tooling |
| Update `DefaultKubeBinaryVersion` during each minor release | k3s release tooling (`client-go`, `component-base` version/base.go) |
| Fix typo and remove default scheduler config | k3s scheduler defaults |

### Drop — provider stripping (optional)

| Patch | Area |
|-------|------|
| Drop client-go cloud auth | binary size; upstream code is unused under `providerless`-style builds |
| Drop storage plugins | binary size |
| Drop credential providers | binary size |

k8e builds providerless already; upstream's unused provider code is
harmless. Not carrying these keeps the overlay thin at a small binary-size
cost — revisit only if the <100MB budget is threatened.

### Keep — load-bearing behaviors

| Patch | Area | Why k8e needs it |
|-------|------|------------------|
| Add the ability to add extra admission plugins | `pkg/kubeapiserver/options/admission.go` | k8e stages admission configuration for the sandbox layer |
| Add ability to disable proxy hostname check | kube-proxy | kube-proxy behind k8e's gateway/Service topology |
| Fix CSI initialization conflict (capabilities) | `pkg/volume/csi/csi_plugin.go`, `pkg/capabilities/capabilities.go` | CSI volume init + node capability set for the k8e agent (one commit — earlier versions of this audit double-counted it as two rows) |
| Add stopCh to apiserver & context to kubelet commands | process embedding | **required**: k8e's embedded executor reads `apiapp.StartupConfig` and calls `NewAPIServerCommand(ctx.Done())` (`pkg/daemons/executor/embed.go:98,103`) — without this patch the embedded apiserver cannot be driven |
| Notify startup to grab a hold of handler and authenticator | process embedding | **required**: the control plane consumes the startup handler/authenticator via `waitForAPIServerHandlers` → `executor.APIServerHandlers` (`pkg/daemons/control/server.go`) |

**Carry as overlay: 5 patches** (all small: the largest is +11/−1).
The first three are behaviors; the last two are the apiserver embedding
hooks the executor called (moot under the 2026-12-20 removal decision —
the embedded executor is deleted). Earlier revisions of this audit
listed 6 by double-counting the single CSI/capabilities commit; the
k3s tag compare (25 commits) confirms one commit, not two.

## k3s-io/containerd (8 patches, 300+ files)

| Patch | Classification | Why |
|-------|----------------|-----|
| Check registry config for docker.io when pulling from registry-1.docker.io | **keep** | registry-mirror behavior k8e airgap installs rely on (KIP-34 open question 3 names registry mirrors) |
| Mirror repository rewrites (v1.1) | **keep** | registry mirror rewrites — same airgap story |
| Add rewrite support to hosts.toml loader | **keep** | hosts.toml is how k8e stages mirror config |
| Include additional snapshotter plugins | **drop (decision recorded)** | resolved: k3s bundles extra snapshotters; k8e standalone needs the runsc path (Spike A), not k3s's plugin set — the Worker implementation selects its own snapshotter, so k3s's plugin bundle is not carried |
| Add cri container/sandbox store metadata v2 and translations | **reimplement/track** | CRI store alignment with k3s's k8s pin; upstream containerd v2.3.4 has its own equivalent by v2.3.5+ — verify at switch time |
| update to v0.36.3 kubernetes dependencies | **track** | dependency pin for k3s's k8s version; k8e pins upstream — drop |
| Bump k8s to v0.37.0-rc.0 | **track** | same |
| Bump cri-api and rename signal enum keys | **track** | same |

**Carry as overlay: 3 registry-mirror patches** (the airgap/registry
story is load-bearing); snapshotter bundling decided at the Worker.

## k3s-io/etcd (4 patches, 9 files)

| Patch | Classification | Why |
|-------|----------------|-----|
| Export errorc channel accessor and ErrMemberRemoved/ErrMemberNotFound | **keep** (required) | **required, not evaluative**: k8e already calls `Server.ErrNotify()` in both embedded-etcd paths and checks `rafthttp.ErrMemberRemoved` on member removal (`pkg/etcd/etcd.go:982-983,1101`). Upstream v3.7.1 exports neither, so a direct switch cannot compile — carry this patch or provide an equivalent accessor |
| avoid panic after member is removed | **keep** (or upstream) | crash fix on member removal — worth carrying or upstreaming |
| Set default Client.callOpts in NewCtxClient | **keep** | resolved: one-line change (`client/v3/client.go`: `callOpts: defaultCallOpts` in NewCtxClient). Carried, not dropped: the direct `NewCtxClient` client is not limited to status/member RPCs — `getClient` stores it as `e.client` (`pkg/etcd/etcd.go:554`) and `watchEndpoints` writes the apiserver `AddressKey` through it (`pkg/etcd/apiaddresses_controller.go:74`). `defaultCallOpts` includes wait-for-ready; dropping it makes that `Put` fail immediately on a transient connection failure (logged, retried only at the next Endpoints event) instead of waiting for readiness. `NewSimpleResolver` supplies no wait-for-ready setting (its state sets only addresses, `pkg/etcd/resolver.go:34-36`), and the data path's `clientv3.New()` (`pkg/etcdstorage/client.go:46`) is a different client that does not cover this write path |
| Adding tag.sh script to add new version tags | **drop** | release tooling |

**Carry as overlay: 3 patches** (crash fix + the error-interface exports
+ the callOpts default; +1 drop).

## k3s-io/cri-dockerd (16 patches, 300+ files)

All 16 patches are k3s dependency alignment (k8s 1.30→1.33 bumps),
bug fixes (conntrack, logrus formatting, cgroupv2 manager), and
deprecation cleanups (runtime/v1alpha2 removal, ioutil). None are
k8e-specific behaviors.

**Carry as overlay: 0.** k8e tracks upstream cri-dockerd; the k3s
patches exist to keep cri-dockerd's k8s deps aligned with k3s's k8s pin,
which the upstream switch (KIP-34 D2) makes unnecessary. The conntrack
fixes are worth re-checking against upstream at switch time (they may
already be upstreamed).

## k3s-io/klog (4 patches)

go.mod replaces both `k8s.io/klog` (v1.0.0-k3s2) and `k8s.io/klog/v2`
(v2.140.0-k3s1); both forks are included here since the audit claims
completeness over go.mod's k3s replacements.

| Patch | Classification | Why |
|-------|----------------|-----|
| klog_file: workaround stdlib.user not supporting Nano Server | **drop** | Windows Nano Server path; k8e targets Linux |
| Merge PR #124 (backport windows user fix) | **drop** | same Windows user-resolution area |
| Panic on fatal instead of exiting | **drop** | resolved: the only klog-v1 caller in-tree is `pkg/authenticator/passwordfile/passwordfile.go:81` and it uses `klog.Warningf` only — no Fatal reliance anywhere |
| Unlock and flush logs before panic | **drop** | companion to the v1 panic-on-fatal change (dropped with it) |

**Carry as overlay: 0.** Evaluation closed 2026-12-19: klog v1 has no in-tree
Fatal callers, so the v1 fatal-semantics patches can go.

## k3s-io/klog/v2 (2 patches)

| Patch | Classification | Why |
|-------|----------------|-----|
| Panic on fatal instead of exiting | **keep** | resolved: **load-bearing** — the executor's embedded-component goroutines use the defer-recover + logrus pattern (`pkg/daemons/executor/embed.go:68-72`: kubelet runs with `defer recover()` → `logrus.Fatalf("kubelet panic: %v")`); with upstream os.Exit-on-fatal the deferred recover never fires and the process dies without context. Embedded components (upstream k8s code) do hit klog/v2 fatal paths internally |
| Only allow setting logger once | **keep** | resolved: carry with the panic-on-fatal cluster — the executor itself sets no logger (`logs.InitLogs()` only, `pkg/daemons/agent/agent.go:26`); each embedded component initializes its own, and first-logger-wins is the intended embedded semantics (prevents logger thrash across sequentially started components) |

**Carry as overlay: 2.** Evaluation closed 2026-12-19: both klog/v2 patches
preserve the embedding semantics the executor relies on.

## k3s-io/cri-tools (1 patch)

`go.mod` replaces `sigs.k8s.io/cri-tools` with the k3s fork;
k8e imports it for the embedded `crictl` command
(`cmd/server/main.go` registers `crictl2.Main` via reexec).

| Patch | Classification | Why |
|-------|----------------|-----|
| Make embeddable | **keep** | **required**: upstream crictl is a standalone binary entrypoint; k8e embeds its `Main` — dropping this patch breaks the crictl embedding |

**Carry as overlay: 1 patch.**

## Recommendation — revised for the 2026-12-20 removal decision (KIP-34 D2)

**The 14-patch overlay below is the *replace* path. It is NOT carried.**
The owner decided to remove the embedded Kubernetes control plane
instead of swapping k3s forks for upstream: standalone (`sandboxcore`,
Zig, local SQLite) is the default; cluster mode is an optional install
of `pkg/sandboxmatrix` onto an existing conformant cluster. This audit
is retained as evidence for that decision — its main finding is that
the k3s patch surface is dominated by process embedding (kubelet /
apiserver as goroutines in one binary) and release tooling, i.e. the
exact weight 2.0 removes.

The original replace-path analysis, kept verbatim for traceability:

1. The overlay to carry was **14 patches total**
   (5 kubernetes — 3 behaviors + 2 apiserver embedding hooks k8e
   called; 3 containerd registry-mirror; 3 etcd — crash fix +
   ErrNotify/ErrMemberRemoved exports + callOpts default; 1 cri-tools
   embeddable; 2 klog/v2 — panic-on-fatal + logger-once embedding
   semantics), all small diffs. The 2026-12-19 evaluation closure moved
   the two klog/v2 patches from evaluate to keep (+2) and kept the etcd
   callOpts default (+1: the AddressKey write path goes through the
   `NewCtxClient` client and relies on its wait-for-ready default);
   the rest resolved as drop: klog v1 fatal-semantics (no in-tree Fatal
   callers), containerd snapshotter bundling (Worker picks its own).
2. The registry-mirror trio is load-bearing containerd behavior — but
   its consumers (embedded kubelet/containerd image path) are deleted
   under removal, so it is moot.
3. The etcd error-interface exports were "required" only because k8e
   called `ErrNotify()` in both embedded-etcd paths — those paths are
   deleted under removal, so the patch is moot.
4. The two apiserver embedding hooks were required only for the embedded
   executor — deleted under removal, so moot.
5. Provider-stripping patches were optional binary-size wins, not
   correctness — moot (no embedded control plane to strip providers
   from).
6. Everything else is k3s-specific process embedding and release
   tooling — precisely what removal deletes.

Under removal, the audit rows that still matter for the kept surface
are: the cri-tools "Make embeddable" patch (the embedded `crictl`
command stays) and the klog/klog-v2 embedding semantics (if
`sandboxcore` keeps the same defer-recover logger pattern). Everything
else is historical context for why removal beats replacement.

## Follow-ups (execution PRs for the removal decision)

- [ ] Delete the embedded control plane per KIP-34 D2 removal inventory
      (daemons/control, executor, agent, server wiring, etcd, k3s aliases).
- [ ] Switch cluster-mode k8s libraries (client-go/apimachinery/api) to
      upstream tags; `pkg/sandboxmatrix` imports no `k8s.io/kubernetes`
      control-plane code.
- [ ] Keep the cri-tools "Make embeddable" patch equivalent (crictl stays).
- [ ] Verify the standalone Worker's snapshotter selection (the k3s
      snapshotter-bundle patch is not carried).
