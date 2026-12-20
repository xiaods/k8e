# KIP-34 Phase 0: k3s fork patch audit

| Author | Updated | Status |
|--------|---------|--------|
| @xiaods | 2026-12-19 | Audit complete — classification below; carries the thin-overlay proposal for KIP-34 D2. |

This audit answers KIP-34 open question 3: *which k3s behaviors are
load-bearing for k8e?* It enumerates every patch the k3s-io forks carry
on top of the upstream releases k8e's `go.mod` replaces, and classifies
each as **keep** (carry in the thin overlay), **drop** (k3s-specific, not
needed), or **reimplement/track** (version alignment that upstream
tracking handles differently).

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
| Fix CSI initialization conflict | `pkg/volume/csi/csi_plugin.go` | CSI volume path |
| Fix CSI node plugin registration (capabilities) | `pkg/capabilities/capabilities.go` | node capability set for the k8e agent |
| Add stopCh to apiserver & context to kubelet commands | process embedding | **required**: k8e's embedded executor reads `apiapp.StartupConfig` and calls `NewAPIServerCommand(ctx.Done())` (`pkg/daemons/executor/embed.go:98,103`) — without this patch the embedded apiserver cannot be driven |
| Notify startup to grab a hold of handler and authenticator | process embedding | **required**: the control plane consumes the startup handler/authenticator via `waitForAPIServerHandlers` → `executor.APIServerHandlers` (`pkg/daemons/control/server.go`) |

**Carry as overlay: 6 patches** (all small: the largest is +11/−1).
The first four are behaviors; the last two are the apiserver embedding
hooks k8e already calls and must be carried (or replaced by equivalent
upstream-facing seams) for the switch build to compile.

## k3s-io/containerd (8 patches, 300+ files)

| Patch | Classification | Why |
|-------|----------------|-----|
| Check registry config for docker.io when pulling from registry-1.docker.io | **keep** | registry-mirror behavior k8e airgap installs rely on (KIP-34 open question 3 names registry mirrors) |
| Mirror repository rewrites (v1.1) | **keep** | registry mirror rewrites — same airgap story |
| Add rewrite support to hosts.toml loader | **keep** | hosts.toml is how k8e stages mirror config |
| Include additional snapshotter plugins | **evaluate** | k3s bundles extra snapshotters; k8e standalone needs the runsc path (Spike A), not k3s's plugin set — decide at the Worker implementation |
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
| Set default Client.callOpts in NewCtxClient | **evaluate** | client default change; verify k8e's etcd client behavior at switch |
| Adding tag.sh script to add new version tags | **drop** | release tooling |

**Carry as overlay: 2 patches** (crash fix + the error-interface
exports; +1 evaluate, +1 drop).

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
| Panic on fatal instead of exiting | **evaluate** | changes fatal-level semantics for embedded logging; before recommending removal, check whether the v1 callers (only `pkg/authenticator/passwordfile/passwordfile.go` in-tree) rely on the fork's panic behavior — the executor's logger setup uses klog/v2 and does not cover this evaluation |
| Unlock and flush logs before panic | **evaluate** | companion to the panic-on-fatal change |

**Carry as overlay: 0** (pending the panic-on-fatal evaluation).

## k3s-io/klog/v2 (2 patches)

| Patch | Classification | Why |
|-------|----------------|-----|
| Panic on fatal instead of exiting | **evaluate** | same fatal-semantics change as v1 |
| Only allow setting logger once | **evaluate** | single-set assumption; verify the embedded executor's logger setup sets it exactly once |

**Carry as overlay: 0** (pending the evaluation above).

## k3s-io/cri-tools (1 patch)

`go.mod` replaces `sigs.k8s.io/cri-tools` with the k3s fork;
k8e imports it for the embedded `crictl` command
(`cmd/server/main.go` registers `crictl2.Main` via reexec).

| Patch | Classification | Why |
|-------|----------------|-----|
| Make embeddable | **keep** | **required**: upstream crictl is a standalone binary entrypoint; k8e embeds its `Main` — dropping this patch breaks the crictl embedding |

**Carry as overlay: 1 patch.**

## Recommendation for the upstream switch (KIP-34 D2)

1. The overlay to carry is **~12 patches total**
   (6 kubernetes — 4 behaviors + 2 apiserver embedding hooks k8e
   already calls; 3 containerd registry-mirror; 2 etcd — crash fix +
   ErrNotify/ErrMemberRemoved exports; 1 cri-tools embeddable), all
   small diffs.
2. The registry-mirror trio is the only cluster of load-bearing
   containerd behavior — it must land before airgap installs work on
   upstream containerd.
3. The etcd error-interface exports are required, not evaluative: k8e
   calls `Server.ErrNotify()` in both embedded-etcd paths and checks
   `rafthttp.ErrMemberRemoved`; upstream v3.7.1 exports neither, so the
   switch does not compile without carrying the patch (or an
   equivalent accessor).
4. The two apiserver embedding hooks are likewise required: the
   executor reads `apiapp.StartupConfig`, calls
   `NewAPIServerCommand(ctx.Done())`, and the control plane consumes
   the startup handlers — carry both patches or replace the callers.
5. Provider-stripping patches are optional binary-size wins, not
   correctness.
6. Everything else is k3s-specific process embedding and release
   tooling — dropped by the upstream switch with no k8e impact, except
   the pending evaluations: containerd snapshotter bundling, the etcd
   `Client.callOpts` default, the cri-dockerd conntrack fixes, the klog
   panic-on-fatal semantics, and the klog/v2 single-set logger change.

## Follow-ups

- [ ] Carry the ~12-patch overlay as a reviewed patch series against
      upstream tags (the switch PR).
- [ ] Verify the containerd CRI store metadata v2 equivalence at the
      switch (upstream v2.3.5+).
- [ ] Carry the etcd error-interface exports (`ErrNotify` accessor,
      `ErrMemberRemoved`/`ErrMemberNotFound`) — both embedded-etcd
      paths depend on them.
- [ ] Re-check cri-dockerd conntrack fixes against upstream at the
      switch.
- [ ] Evaluate the klog/klog-v2 panic-on-fatal and single-set-logger
      changes against the executor's logger setup.
