# Cluster mode (KIP-35 D4 alpha)

The same `k8e-sandbox` binary as standalone mode, pointed at an
existing conformant Kubernetes cluster. D2 revision: **no embedded
control plane** — the operator brings a cluster, the controller
installs onto it.

**Status:** the install surface and the service-side runtime switch are
complete: `main.zig` selects `ClusterRuntime` from `K8E_SANDBOX_KUBE_API`
through the `runtime.Backend` seam, so Actor routes, warm pool,
reconciliation and the workbench proxy drive Pod-per-Actor over the
Kubernetes API. Unset → standalone runsc, unchanged; set → cluster Pod
backend. Cluster mode alpha limitations (shared workbench token,
plaintext Pod-network hop, no UID pinning) are documented below.

## Prerequisites

1. **A conformant cluster** (any CNCF-conformant Kubernetes; the
   controller uses the Pod API surface plus read-only `list` access to
   cluster nodes for Ready-aware placement and node takeover — no CRDs,
   no aggregation, no node writes). A **default StorageClass** (or a
   pre-bound volume for the `k8e-sandbox-state` claim) is required:
   without one the claim stays Pending and the controller Pod never
   starts. A statically provisioned hostPath/local volume must be
   writable by uid 1000 — `fsGroup` is ignored for those, so chown it
   or use a CSI volume.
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

The `/w/{id}/` workbench proxy authenticates to each sandbox's
embedded workbench with a bearer token (KIP-35 D3). The token is
**injected at runtime**, never baked into the image (a build-arg value
would land in the image config, readable by everyone who can pull it).
Alpha model: **one shared token** — the same value goes to the
controller (as a Secret) and to every sandbox (as the OCI process env
the launcher writes into the bundle). Per-pod tokens are the
cluster-GA hardening item; until then the workbench port (:8796) must
stay pod-internal.

1. Generate a token (48 hex chars) and build the sandbox image — the
   image itself carries **no** credential:

   ```bash
   TOKEN="$(openssl rand -hex 24)"   # or: od -An -N24 -tx1 /dev/urandom | tr -d ' \n'
   docker build -f sandbox/Dockerfile -t <registry>/k8e-sandbox:<tag> .
   docker push <registry>/k8e-sandbox:<tag>
   ```

2. Create the namespace and the Secret the controller Deployment reads
   (`K8E_SANDBOX_WORKBENCH_TOKEN` ← the `token` key of
   `k8e-sandbox-workbench`), **before** applying the manifests — the
   namespace step is idempotent and the missing Secret keeps the
   controller Pod from starting (a loud failure instead of silent 401s
   on every proxied request):

   ```bash
   kubectl create namespace sandbox-matrix --dry-run=client -o yaml | kubectl apply -f -
   kubectl create secret generic k8e-sandbox-workbench \
     -n sandbox-matrix --from-literal=token="$TOKEN"
   ```

   No Secret resource is shipped in manifests.yaml on purpose: an
   `apply` would otherwise overwrite an operator-provisioned token with
   whatever the manifest carries.

3. Apply the manifests:

```bash
kubectl apply -f sandbox/cluster/manifests.yaml
kubectl -n sandbox-matrix rollout status deploy/k8e-sandbox
```

The install creates:

- a `sandbox-matrix` namespace
- a ServiceAccount + Role/RoleBinding scoping it to **Pod CRUD in
  `sandbox-matrix`**, plus a ClusterRole/ClusterRoleBinding granting
  **read-only `get`/`list` on nodes** (Ready conditions drive
  placement and dead-node recovery via `POST /v1/cluster/takeover`;
  the controller never writes node objects). Actor state lives in the
  controller's own state file, not the API server
- a `k8e-sandbox-state` PersistentVolumeClaim mounted at
  `/var/lib/k8e-sandbox` (the Actor registry survives Pod replacement;
  ReadWriteOnce, one controller replica)
- a one-replica Deployment with `strategy: Recreate` (a rolling update
  would run two controllers against the same state claim; leader
  election is a cluster-GA item)
- a Service on :7024 — the fleet entry point (`/v1/...` routes and the
  `/w/{id}/` workbench proxy), selecting the controller-only
  `k8e-sandbox/role: controller` label so sandbox Pods (created with
  `app=k8e-sandbox`) never become fleet endpoints
- a NetworkPolicy that denies ingress to the controller except from
  pods labeled `k8e-sandbox/client: "true"` (same namespace) — see the
  auth limitation below

With `K8E_SANDBOX_KUBE_API` set, the controller Pod starts against the
cluster and serves the fleet API; a restart loop with
`ClusterModeNotWired` is no longer expected (check the API server
connectivity, SA token/CA and RuntimeClass instead).

## How it differs from standalone

| | standalone | cluster |
|---|---|---|
| sandbox isolation | runsc subprocess, direct | Pod per Actor, RuntimeClass gvisor |
| exec | runsc exec | sandboxd HTTP on the Pod IP (:2024) |
| sleep/wake | runsc checkpoint/restore | not in alpha (delete + recreate) |
| workbench | in-sandbox curl to :8796 | HTTP to Pod IP:8796 (bearer in `privileged_headers`) |
| config | env/flags, no cluster | `K8E_SANDBOX_KUBE_API` + SA token/CA |

`K8E_SANDBOX_KUBE_API` unset → `configFromEnv` returns null and the
service runs standalone; set → the kube client is configured from the
env plus the mounted ServiceAccount token and CA (`kube.zig
configFromEnv`), and the service-side switch hands Actor lifecycle
operations to `ClusterRuntime` through `runtime.Backend`.

## Placement and oversubscription

Cluster scheduling pins each sandbox Pod to a node the controller
picks itself (`spec.nodeName`); the kube scheduler is bypassed for
these Pods. Two placement modes:

- **Count-based** (`K8E_SANDBOX_NODES_BUDGET`, default 0 = scheduler
  decides): the least-loaded Ready node with fewer than N of this
  controller's Pods wins; a full cluster fails loudly
  (`NodeCapacityExhausted`).
- **Resource-aware** (`K8E_SANDBOX_CPU_REQUEST` / `K8E_SANDBOX_MEMORY_REQUEST`,
  e.g. `500m` / `512Mi`): each Pod declares those requests, and the
  node's capacity is `status.allocatable * K8E_SANDBOX_OVERSUBSCRIPTION%`
  (default 100 = no oversubscription; 200 = 2x overcommit — gVisor
  sandboxes are mostly idle, the operator chooses the ratio). Used
  capacity is the sum of this controller's non-terminating Pods'
  requests on the node; a Ready node without a parseable allocatable
  is skipped (unknown capacity is never treated as unlimited). The
  least-loaded node by max(cpu, memory) utilisation wins.

Resource mode takes precedence: when a request is configured,
`K8E_SANDBOX_NODES_BUDGET` is not consulted (the two modes are not
combined). Both modes are fail-closed: only Ready nodes are candidates,
a full cluster is `NodeCapacityExhausted`, a node whose allocatable
cannot be parsed is skipped, and invalid env values (non-numeric, zero
request, oversubscription outside 100–1000%) refuse startup. A Pod
whose request dimension is missing or unparseable counts the configured
default, never zero; a Pod with a `deletionTimestamp` or a terminal
phase (`Succeeded`/`Failed`) no longer counts as used capacity.

## Leader election and background maintenance

The controller can run a background maintenance tick — warm-pool
reclaim (idle TTL) plus the safe reconcile healings — on a timer.
It is **off by default**: set `K8E_SANDBOX_MAINTENANCE_INTERVAL_SECS`
(e.g. `30`) to enable it.

- **Cluster mode** gates the tick behind a `coordination.k8s.io/v1`
  Lease named `K8E_SANDBOX_LEASE_NAME` (default
  `k8e-sandbox-controller`, in the controller namespace): the holder
  renews `renewTime` each tick; a follower takes over once the lease
  is expired (`renewTime + leaseDurationSeconds <= now`, default 15s).
  Every replica still serves the fleet API; only the leader runs the
  maintenance tick. The election is ticked at a third of the lease
  duration (5s for the default 15s lease), independent of the
  maintenance interval — a 30s maintenance interval does not let the
  lease expire between renewals. The identity is
  `K8E_SANDBOX_IDENTITY`, else `POD_NAME`, else the hostname (never a
  shared constant: two replicas with the same identity would both
  think the lease is theirs); startup fails if no identity can be
  determined. API errors, a malformed lease, and 409 conflicts mean
  "not leader this tick" — an error never promotes a replica. A
  foreign lease is only taken over after `renewTime + duration + one
  duration` of clock-skew tolerance (worst-case failover 2 × duration).
  The install manifest grants the lease RBAC (`get`/`create`/`update`
  on `leases`). The shipped Deployment still runs **one replica**: the
  state PVC is ReadWriteOnce, so scaling out needs shared state
  first; the election exists for the maintenance loop to be safe
  once that lands.
- **Standalone mode** runs the tick unconditionally (no Kubernetes, no
  election).

The tick reclaims idle warm Actors (persisting the store when it
deleted any) and then applies the safe reconcile healings; policy
drift is only logged, never auto-applied — the same rules the
on-demand `/v1/reconcile` and `/v1/warm-pool/reconcile` routes use.

## The workbench token

The token is **injected at runtime**: the controller reads it from the
`k8e-sandbox-workbench` Secret into `K8E_SANDBOX_WORKBENCH_TOKEN`
(`kube.zig` config), and each sandbox's launcher writes it into the
OCI process env (`config.json`'s `env` — standalone: `createBundle`;
cluster: the Pod env). sandboxd reads its own environ and forwards it
to the supervised workbench, so only each sandbox's PID 1 ever holds
the value — the image config carries no credential at all.

Alpha model: **one shared token**. Every sandbox gets the same
credential, so a leak opens the workbench of every sandbox that can
reach :8796, not just one. One mitigation holds in alpha:

- :8796 stays **pod-internal** — never exposed through a Service or a
  port mapping (the manifests do not expose it).

With the cluster Worker switch (`K8E_SANDBOX_KUBE_API`), the `/w/{id}/`
proxy rides the Pod network: the controller uses plaintext HTTP to
`<pod-ip>:8796` with the shared bearer in `Authorization`, and sets
`privileged_headers` plus `.redirect_behavior = .unhandled` so redirects
are neither followed nor leak the bearer to another host. The workbench
port has no TLS; confidentiality on this new hop is provided **only at
the network layer**: a CNI that enforces NetworkPolicy must restrict
:8796 ingress to the controller Pod, Pod IPs must not be reachable from
untrusted workloads, and :8796 must stay pod-internal. The shipped
ingress NetworkPolicy filters only the controller's :7024, not this hop
— omitting a Service for :8796 does not encrypt it. Without an enforcing
CNI, any workload able to reach Pod IPs on :8796 can observe the bearer
and workbench request data. TLS/mTLS on the workbench hop and per-pod
tokens are cluster-GA items.

Known alpha limitations (recorded in KIP-35): the shared value reaches
Actor-controlled code through the in-sandbox curl argv (a follow-up
moves it into a curl config file), any rootfs the Worker API boots
receives the token in its launch env (a caller-staged image's init
included), and rotating the Worker's bearer does not propagate to
already-created Actors. Per-sandbox tokens, Worker API authorization
and a rotation story are the cluster-GA hardening items.

## Alpha limitations

- The service-side runtime switch (`K8E_SANDBOX_KUBE_API`) selects the
  Pod backend; the controller → Pod IP:8796 workbench hop is plaintext
  and relies on the network-layer restriction described above.
- One replica, `strategy: Recreate` (no leader election; a rolling
  update must not run two controllers against the same ReadWriteOnce
  state claim).
- No CRDs: the Actor registry is a single state file at
  `/var/lib/k8e-sandbox/state.json` (config.state_dir), mounted on the
  `k8e-sandbox-state` PersistentVolumeClaim so it survives Pod
  replacement: a replacement controller reloads its Actors and resolves
  each sandbox Pod lazily by name (Actor id), so a still-existing Pod is
  reused on the next operation. A Pod that vanished while the controller
  was down stays `running` in the registry until `/v1/reconcile` reports
  the drift (it does not auto-heal). The PVC is ReadWriteOnce (one
  controller replica) and 1Gi, mounted at the whole `state_dir`, so
  standalone images/sandboxes directories would also land on it if
  anything staged images on the controller. Separately created sandbox
  Pods whose Actor is not in the registry are still not adopted back.
- The fleet API is plaintext HTTP with **no authentication**; the
  Workbench proxy checks that an Actor is assigned, not who calls it.
  Ingress is restricted by the NetworkPolicy (opt-in client label,
  same namespace; requires a CNI that enforces NetworkPolicy) — without
  one, keep the Service on a trusted network. Standalone keeps its
  loopback default (`K8E_SANDBOX_LISTEN_ADDR` overrides the bind
  address; the manifest sets `0.0.0.0` only inside the controller Pod).
- One image-level shared workbench token (the `k8e-sandbox-workbench`
  Secret / sandbox-image `LOOPX_WORKBENCH_TOKEN`): every sandbox built
  from the image shares it, so the image registry must be private and
  :8796 must stay pod-internal. The token also reaches the launch env
  of any rootfs the Worker API boots (a caller-staged image's init
  included) and does not rotate across already-created Actors.
  Per-pod tokens, Worker API authorization and a rotation story are
  the GA items.
- exec rides the Pod network; a NetworkPolicy that blocks the
  controller's egress to sandbox Pods breaks exec.
