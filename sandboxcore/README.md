# sandboxcore — the k8e-sandbox core service (Phase 0 skeleton)

The single process that owns the sandbox lifecycle (KIP-35 D1): create,
manage, converse, assign tasks. This directory ships the **Phase 0
skeleton** per the [KIP-35 phased plan](https://github.com/xiaods/k8e/blob/main/docs/kip-35-sandbox-core-service-workbench.md):
the HTTP fleet plane, the in-memory store with JSON persistence, and the
seams the next spikes plug into.

## Scope

Shipped here:

- **Fleet HTTP API** (`src/api.zig`) — register/list/get/delete sandboxes,
  fleet index page, healthz. The gRPC `SandboxService` contract stays the
  programmatic surface; this is the core service's own fleet plane.
- **Store** (`src/state.zig`) — sandbox records with sequential ids
  (`sb-000001`, ...), mutex-guarded, JSON round-trip tested. Pure logic:
  no file/socket I/O, so it builds and tests on any host.
- **Standalone Worker runtime** (`src/runtime.zig`) — the gVisor driver
  for standalone mode: a pure-Zig subprocess supervisor over the `runsc`
  binary (no containerd, no Kubernetes). Actor lifecycle routes call it:
  schedule = OCI bundle + `runsc create`/`start`, sleep = `runsc
  checkpoint`, wake = `runsc restore -detach`, delete = `runsc
  kill`+`delete` (confirmed by `runsc list`, then the Actor-owned files
  are removed). `exec` (`runsc exec <id> <argv...>`) is a driver helper,
  not a delivered Actor route: Actor `/exec` requests return 404 — it is
  the primitive the reconciliation/heartbeat work builds on. Every
  invocation is recorded (outcome included: exit code, timeout, or spawn
  failure). Failures answer 502 with the store untouched; a failed start
  rolls the scheduling back. Unit tests drive a fake `runsc` script so
  they run on any POSIX host.
- **Request framing** (`src/httpio.zig`) — HTTP/1.x parser mirroring
  sandboxd's (kept as a separate copy until a shared Zig lib lands).
- **Server** (`src/main.zig`) — raw-socket accept loop, one thread per
  connection. Mutations are persisted **before** they are acknowledged
  (atomic tmp + fsync + rename under a persist lock with a mutation
  sequence, so concurrent handlers can never publish an older snapshot
  over a newer one). On a persist failure sandbox mutations are rolled
  back and answered 500; Worker/Actor mutations are retained in memory
  (rollback = .none), answered 500, and converge with the next
  successful snapshot. Only a missing state file is a first boot — a
  corrupt or unreadable one stops startup with the file untouched
  instead of overwriting the last good snapshot with an empty registry.

Not here yet (by design):

- **Standalone Worker** (Spike A) — launching gVisor sandboxes via
  containerd/`runsc`; records are `registered` until the Worker transitions
  them.
- **Workbench proxy** (Spike B) — `/w/{id}/` returns 501; it becomes the
  authenticated proxy into each sandbox's embedded LoopX Workbench.
- **Auth/mTLS, SQLite, warm pool** — gateway seam, real state backend, and
  pooling land with the Phase 1 standalone MVP.

## Build & test

```bash
cd sandboxcore
zig build sandboxcore        # k8e-sandbox-{x86_64,aarch64}-linux-musl → ../bin
zig build test --summary all # host unit tests (state, api, httpio)
```

Run (Linux): `../bin/k8e-sandbox-x86_64-linux-musl` — serves
`127.0.0.1:7024`, state in `/var/lib/k8e-sandbox/state.json`
(constants in `src/config.zig`; the skeleton is zero-config like
sandboxd — flags/env arrive with the packaging work).

## API

| Method | Path | Description |
|--------|------|-------------|
| GET | `/` | Fleet index (HTML): sandbox list + workbench links |
| GET | `/healthz` | `{"status":"ok","version":"..."}` |
| POST | `/v1/sandboxes` | Register a sandbox: `{"name":"...","tenantId":"..."}` → 201 |
| GET | `/v1/sandboxes` | List: `{"sandboxes":[...]}` |
| GET | `/v1/sandboxes/{id}` | One record |
| DELETE | `/v1/sandboxes/{id}` | Remove a record |
| POST | `/v1/workers` | Register a Worker: `{"capacity":N}` → 201 |
| GET | `/v1/workers` | List Workers with live utilization (`running`) |
| GET | `/v1/workers/{id}` | One Worker |
| DELETE | `/v1/workers/{id}` | Remove a Worker — 409 while Actors are assigned |
| POST | `/v1/actors` | Schedule an Actor: `{"name":"...","tenantId":"..."}` → 201 (503 when every Worker is full) |
| GET | `/v1/actors` | List: `{"actors":[...]}` |
| GET | `/v1/actors/{id}` | One Actor |
| POST | `/v1/actors/{id}/sleep` | running → sleeping: releases the Worker slot, records the checkpoint path (404 when absent, 409 when not running) |
| POST | `/v1/actors/{id}/wake` | sleeping → running: re-schedules onto any Worker with room (404 when absent, 409 when not sleeping, 503 when none) |
| POST | `/v1/actors/{id}/clone` | Branch a sleeping Actor from its checkpoint: the clone is created sleeping on its own checkpoint copy (404 when absent, 409 when not sleeping) |
| POST | `/v1/actors/{id}/tasks` | Assign a task: `{"goalText":"..."}` → dispatched to the sandbox's workbench, recorded in the ledger (404 when absent, 409 when sleeping) |
| GET | `/v1/actors/{id}/tasks` | The Actor's task ledger |
| POST | `/v1/actors/bulk-reset` | Restore a batch to their checkpoints: `{"ids":[...]}` → per-item results; an already-sleeping Actor's sleep 409 counts as progress, a failed item is reported and skipped (400 when ids is empty) |
| GET | `/v1/tasks` | Fleet task index, `?actorId=` filter (percent-decoded) |
| POST | `/v1/cluster/takeover` | Cluster mode only (503 in standalone; 405 for other methods): delete non-terminating Pods pinned to nodes with an explicit `Ready != True` condition (nodes with no conditions or absent from the inventory are never evicted), and reschedule their active `running` Actors onto Ready nodes. 502 on inventory failure or no Ready nodes; the 200 body reports per-Actor outcomes |
| POST | `/v1/images` | Stage an image: `{"name":"...","tarball":"<path>"}` for a local rootfs tar, or `{"name":"...","reference":"[http(s)://]host[:port]/repo[:tag\|@sha256:...]}"` to pull from an OCI Distribution (Docker v2) registry — the image streaming MVP. The staged rootfs replaces the name atomically; a failed pull leaves the last good image. Browser `Origin` requests are refused (403) |
| DELETE | `/v1/actors/{id}` | Remove an Actor |
| ANY | `/w/{id}/...` | Workbench proxy seam — 501 until Spike B |

The Actor/Worker surface is the roadmap pillar 1 minimal prototype: the
core service holds Actor state (running/sleeping + checkpoint ref) and
schedules onto logical Workers with finite capacity. Sleeping Actors
release their Worker slot and resume on ANY Worker with room — the
assignment is not sticky. Producing the checkpoint file is the real
Worker's job (runsc checkpoint, Spike C); the prototype records the
canonical path.

## Stress benchmark

`zig build stress` (ReleaseFast) runs the control-plane baseline: a
mixed Actor lifecycle (schedule → snapshot → sleep → snapshot → wake →
snapshot → delete → snapshot) under 4 threads against a ~1.3k-actor
population, then a growth ramp snapshotting every 500 creates.

Baseline (aarch64 Linux, Kiri Docker VM, 2026-12-20; every mutation —
including drain deletes — followed by a snapshot render, matching
main.zig's per-request persist; VM host load varies run to run, ranges
are across five runs):

- ~1.1-1.5k lifecycles/s (4.3-5.9k store mutations/s) at ~1k actors
- avg mutation 0.38-0.52 ms + avg snapshot render 0.29-0.42 ms per mutation
- snapshot render grows **linearly** with store size: 0.19 ms @ 1.5k
  actors → 1.35 ms @ 11k (~150 KB per 1k actors) — at the roadmap's
  100k-1M registered sessions the per-mutation snapshot would cost
  12-120 ms, which is why pillar 3's dedicated incremental control plane
  exists. These numbers are its baseline.

## Conventions

- Linux-only binary (musl cross-compiles for x86_64 + ARM64, matching the
  2.0 platform matrix); all logic modules are host-portable and tested.
- CI runs `zig build test` here (see `.github/workflows/testing.yml`);
  the repo builds Zig with 0.17.1 everywhere (CI and release), so stick
  to the API shapes sandboxd already uses.
