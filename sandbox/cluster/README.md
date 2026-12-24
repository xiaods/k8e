# Cluster mode (KIP-35 D4 alpha)

The same `k8e-sandbox` binary as standalone mode, pointed at an
existing conformant Kubernetes cluster. D2 revision: **no embedded
control plane** — the operator brings a cluster, the controller
installs onto it.

## Prerequisites

1. **A conformant cluster** (any CNCF-conformant Kubernetes; the
   controller uses only the Pod API surface — no CRDs, no aggregation).
2. **A `gvisor` RuntimeClass** on every node that will run sandbox
   Pods. Install runsc on the nodes (arch-matched gVisor release
   tarball; cgroup v2 without internal processes — the host
   prerequisites are the same as standalone mode and are recorded in
   `docs/kip-35-sandbox-core-service-workbench.md` and probed by
   `sandbox/spike-a-standalone-probe.sh`).
3. **The image** pushed where the cluster can pull it:
   `ghcr.io/xiaods/k8e-sandbox:latest` by default (override in
   manifests.yaml for air-gap).

## Install

```bash
kubectl apply -f sandbox/cluster/manifests.yaml
kubectl -n sandbox-matrix rollout status deploy/k8e-sandbox
```

The controller comes up with:

- a `sandbox-matrix` namespace
- a ServiceAccount + Role/RoleBinding scoping it to **Pod CRUD only**
  (the alpha's whole API surface — Actor state lives in the
  controller's own state file, not the API server)
- a one-replica Deployment (the Actor store is local; leader election
  is a cluster-GA item)
- a Service on :7024 — the fleet entry point (`/v1/...` routes and the
  `/w/{id}/` workbench proxy)

## How it differs from standalone

| | standalone | cluster |
|---|---|---|
| sandbox isolation | runsc subprocess, direct | Pod per Actor, RuntimeClass gvisor |
| exec | runsc exec | sandboxd HTTP on the Pod IP (:2024) |
| sleep/wake | runsc checkpoint/restore | not in alpha (delete + recreate) |
| config | env/flags, no cluster | `K8E_SANDBOX_KUBE_API` + SA token/CA |

The mode switch is just the API env var: `K8E_SANDBOX_KUBE_API` unset →
standalone; set → cluster (see `kube.zig configFromEnv`).

## Alpha limitations

- One replica (no leader election).
- No CRDs — the controller's state is a local file, so a restarted Pod
  reloads it from the controller's own volume (add a PVC for
  persistence beyond the alpha).
- exec rides the Pod network; a NetworkPolicy that blocks the
  controller's egress to sandbox Pods breaks exec.
