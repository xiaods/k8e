# Cluster mode (KIP-35 D4 alpha)

The same `k8e-sandbox` binary as standalone mode, pointed at an
existing conformant Kubernetes cluster. D2 revision: **no embedded
control plane** — the operator brings a cluster, the controller
installs onto it.

**Status:** the install surface is complete (kube client,
ClusterRuntime, manifests, controller image), but the service-side
runtime switch — `main.zig` selecting `ClusterRuntime` from
`K8E_SANDBOX_KUBE_API` — is **not wired yet**. Until that lands, a
cluster-configured controller exits with `ClusterModeNotWired` instead
of silently running the standalone runtime inside a Pod: green
readiness with no Kubernetes lifecycle behind it is exactly the wrong
signal. The manifests are the install surface the wiring PR completes.

## Prerequisites

1. **A conformant cluster** (any CNCF-conformant Kubernetes; the
   controller uses only the Pod API surface — no CRDs, no aggregation).
2. **A `gvisor` RuntimeClass** on every node that will run sandbox
   Pods. Install runsc on the nodes (arch-matched gVisor release
   tarball; cgroup v2 without internal processes — the host
   prerequisites are the same as standalone mode and are recorded in
   `docs/kip-35-sandbox-core-service-workbench.md` and probed by
   `sandbox/spike-a-standalone-probe.sh`).
3. **The controller image** built from `sandbox/cluster/Dockerfile`
   and pushed where the cluster can pull it:
   `ghcr.io/xiaods/k8e-sandbox-controller:v0.1.0-alpha.1` by default
   (override in manifests.yaml for air-gap). Build from the repository
   root after `zig build sandboxcore`:
   `docker build -f sandbox/cluster/Dockerfile -t ghcr.io/xiaods/k8e-sandbox-controller:v0.1.0-alpha.1 .`
   This is **not** the sandbox image (`sandbox/Dockerfile`): that image
   runs `sandboxd` as PID 1 — an unauthenticated execution daemon that
   must never hold the controller's Pod-CRUD ServiceAccount
   credentials.

## Install

```bash
kubectl apply -f sandbox/cluster/manifests.yaml
kubectl -n sandbox-matrix rollout status deploy/k8e-sandbox
```

The install creates:

- a `sandbox-matrix` namespace
- a ServiceAccount + Role/RoleBinding scoping it to **Pod CRUD only**
  (the alpha's whole API surface — Actor state lives in the
  controller's own state file, not the API server)
- a one-replica Deployment with `strategy: Recreate` (the Actor store
  is local; leader election is a cluster-GA item, and a rolling update
  would run two controllers with separate state files against the same
  namespace)
- a Service on :7024 — the fleet entry point (`/v1/...` routes and the
  `/w/{id}/` workbench proxy), selecting the controller-only
  `k8e-sandbox/role: controller` label so sandbox Pods (created with
  `app=k8e-sandbox`) never become fleet endpoints
- a NetworkPolicy that denies ingress to the controller except from
  pods labeled `k8e-sandbox/client: "true"` (same namespace) — see the
  auth limitation below

Until the wiring lands, the controller Pod restarts with
`ClusterModeNotWired` in its logs; that is the expected state, not a
manifest bug.

## How it differs from standalone

| | standalone | cluster |
|---|---|---|
| sandbox isolation | runsc subprocess, direct | Pod per Actor, RuntimeClass gvisor (wired next) |
| exec | runsc exec | sandboxd HTTP on the Pod IP (:2024) (wired next) |
| sleep/wake | runsc checkpoint/restore | not in alpha (delete + recreate) |
| config | env/flags, no cluster | `K8E_SANDBOX_KUBE_API` + SA token/CA |

The client seam already understands the cluster env: `K8E_SANDBOX_KUBE_API`
unset → `configFromEnv` returns null and the service runs standalone;
set → the kube client is configured from the env plus the mounted
ServiceAccount token and CA (see `kube.zig configFromEnv`). What is not
wired yet is the service-side switch that hands Actor lifecycle
operations to `ClusterRuntime` — the controller refuses a
cluster-configured start until it is.

## Alpha limitations

- The service-side runtime switch is not wired: the controller fail-fasts
  with `ClusterModeNotWired` under cluster config (see Status above).
- One replica, `strategy: Recreate` (no leader election; a rolling
  update must not run two controllers with separate state files).
- No CRDs and no volume: the Actor registry lives in
  `/var/lib/k8e-sandbox` inside the controller container, so it is lost
  when the container is recreated (a replacement Pod starts with an
  empty registry; separately created sandbox Pods are not adopted back).
  PVC-backed recovery across Pod replacement is deferred until a
  state-directory mount is added.
- The fleet API is plaintext HTTP with **no authentication**; the
  Workbench proxy checks that an Actor is assigned, not who calls it.
  Ingress is restricted by the NetworkPolicy (opt-in client label,
  same namespace; requires a CNI that enforces NetworkPolicy) — without
  one, keep the Service on a trusted network. Standalone keeps its
  loopback default (`K8E_SANDBOX_LISTEN_ADDR` overrides the bind
  address; the manifest sets `0.0.0.0` only inside the controller Pod).
- exec rides the Pod network; a NetworkPolicy that blocks the
  controller's egress to sandbox Pods breaks exec.
