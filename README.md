<div align="center">

<img src="docs/assets/k8e-sandbox-logo-light.svg" alt="K8E sandbox" width="440" height="77" />

<br/>

[![Status](https://img.shields.io/badge/Status-Under%20Development-red?style=for-the-badge&logo=construction&logoColor=white)](#%EF%B8%8F-under-active-development--not-for-production)
[![Go Version](https://img.shields.io/badge/Go-1.25+-00ADD8?style=for-the-badge&logo=go&logoColor=white)](https://golang.org)
[![License](https://img.shields.io/badge/License-Apache%202.0-blue?style=for-the-badge&logo=apache&logoColor=white)](https://github.com/xiaods/k8e/blob/main/LICENSE)
[![Stars](https://img.shields.io/github/stars/xiaods/k8e?style=for-the-badge&logo=github&color=FFD700)](https://github.com/xiaods/k8e/stargazers)
[![Release](https://img.shields.io/github/v/release/xiaods/k8e?style=for-the-badge&logo=github&color=green)](https://github.com/xiaods/k8e/releases)
[![Arch](https://img.shields.io/badge/Arch-x86__64%20%7C%20ARM64-blueviolet?style=for-the-badge)](#%EF%B8%8F-platform-support)

</div>

<br/>

> # ⚠️ Under Active Development — NOT for Production
>
> **K8E Sandbox 2.0 is under active development.** Everything on this page — the architecture, the APIs, the feature list, the performance targets — describes where the project is *going*, not what ships today. Interfaces and behavior can change or disappear at any time without notice, and the software may be unstable, incomplete, or insecure.
>
> **Do not deploy K8E Sandbox 2.0 in production.** Do not rely on it for security-sensitive isolation, do not point it at sensitive data, and do not build anything on it that must keep working.
>
> 📍 Track progress in the [**Sandbox 2.0 Roadmap**](docs/roadmap-sandbox-2.0.md) and the [KIP index](docs/README.md).

---

## 🤖 What is K8E Sandbox 2.0?

**K8E** is the **Open Source Agentic AI Sandbox Matrix** — a self-hosted sandbox platform for running secure, isolated AI agent workloads, packaged as a **single binary under 100MB** that turns any Linux host into an agent execution platform in **60 seconds**.

**Sandbox 2.0** is a ground-up redesign of that platform, based on the [Google Agent Substrate](https://github.com/kubernetes-sigs/agent-sandbox) (CNCF Sandbox project) architecture and performance targets, combined with k8e's own strengths. The goal: evolve the current warm-pool sandbox matrix into a **production-grade, high-density Actor runtime** that supports sleep/wake of large-scale stateful Agent sessions — while keeping single-binary minimal deployment, multi-isolation runtimes, and full ecosystem compatibility.

2.0 is positioned around **self-hosted, local-first deployment**, with **Post-Quantum Cryptography (PQC)** as an optional security enhancement for long-term safety.

> 🔒 **One cluster. Many agents. Zero trust between them.**

### Core design principles

- **Self-hosted, local-first** — single binary, fully offline capable, no external control plane, no license server, no metering, no call-home
- **Single binary under 100MB** with the 60-second startup experience
- **Multi-isolation runtimes** — gVisor (default) / Kata Containers / Firecracker
- **Actor-Worker decoupling** — session state separated from warm compute, absorbed from Agent Substrate
- **Full MCP, CLI, and Skill compatibility** — zero breaking changes for retained surfaces
- **No cloud vendor lock-in** — no dependency on any specific cloud or external control plane

---

## 📣 What changes in 2.0

Sandbox 2.0 makes deliberate breaking changes. If you use 1.x today, read this:

| Change | Detail |
|---|---|
| ❌ **E2B protocol & SDK removed** | The E2B-compatible HTTP/Connect surface is dropped entirely (owner decision, [issue #687](https://github.com/xiaods/k8e/issues/687)). No compatibility considered. Use the native gRPC API, CLI, or MCP. |
| ❌ **RISC-V no longer supported** | Platforms are **x86_64 and ARM64 only** from 2.0 onward. |
| 🔁 **k3s dependency removed** | 2.0 builds on upstream Kubernetes and generic conformant clusters. |
| 🦫 **Zig-first single-process service** | Zig becomes the primary language for the k8e single-process service ([KIP-34](docs/kip-34-zig-first-single-process-service.md)). |
| 🧩 **New product form factor** | A single **k8e-sandbox core service** owns the sandbox lifecycle — users never operate Kubernetes directly ([KIP-35](docs/kip-35-sandbox-core-service-workbench.md)). |

---

## 🏗️ Product form factor: the k8e-sandbox core service

k8e-sandbox 2.0 is a **sandbox runtime product**, not a Kubernetes panel. One **core service** owns the sandbox lifecycle — create, manage, converse, assign tasks:

- **Web workbench per sandbox** — the **LoopX Workbench** is embedded in every sandbox and manages the agent processes inside it (the pi session, goals, todos, approvals, verification evidence). The core service fronts the fleet: sandbox list/create/manage plus an authenticated proxy into each workbench.
- **Embedded agent in every sandbox** — the pi agent auto-starts on boot with **loopx** skills baked into the image; anything said to a sandbox is routed into its pi session, and loopx governs goal → todo → verify execution.
- **Standalone mode (default, local-first)** — *no Kubernetes*: the core service drives gVisor sandboxes directly via containerd, with state in local SQLite. One binary.
- **Cluster mode (optional)** — connect to a Kubernetes cluster, install the k8e-sandbox control plane on it, take over nodes, and launch gVisor sandboxes there for horizontal scale.

---

## ⭐ Core feature pillars

| # | Pillar | What it delivers |
|---|---|---|
| 1 | **Actor-Worker model** | Actors hold session state; the WorkerPool provides warm compute. Idle Actors sleep to release compute and quickly resume on any available Worker. State storage is local-first. |
| 2 | **Sub-second suspend / resume** | Full memory + filesystem snapshot and restore based on gVisor, optimizing same-node resume toward **P95 < 500–800ms**. Snapshots stored locally by default. |
| 3 | **Dedicated high-throughput control plane** | A lightweight control plane for Actor lifecycle, reducing etcd pressure and supporting high-churn scenarios — running fully locally. |
| 4 | **Image streaming & state management** | Image streaming (Nydus or equivalent), a strengthened content-addressed snapshot (CAS) store, large environment catalogs, incremental restoration, fully local image registries. |
| 5 | **High density & high churn** | **100k–1M+ registered sessions** on a reasonably sized cluster, sustaining high starts/resumes throughput. |
| 6 | **RL / Evaluation primitives** | Trajectory branch, session clone, bulk reset, durable state — primitives for large-scale Agent RL and evaluation workloads. |
| 7 | **Security & identity (incl. PQC)** | Per-Actor SPIFFE identity, enhanced egress control, keyless credential injection, and PQC support including mTLS and Merkle Tree certificates. |
| 8 | **Compatibility & experience** | Zero-breaking upgrade path for existing users (non-E2B, non-RISC-V). |

### 🔐 Post-Quantum Cryptography (PQC)

2.0 introduces post-quantum cryptography using NIST-standardized algorithms, **hybrid mode first** (classical + PQC), built on **OpenSSL native PQC capabilities** — the OQS provider is explicitly forbidden (test-only use). Coverage: gRPC gateway mTLS, internal control-plane mTLS, SPIFFE identity issuance/verification with Merkle Tree certificates, optional snapshot encryption, and quantum-resistant API keys and session credentials. **Off by default**, enabled on demand, with a target of **<10–15% overhead** when enabled.

---

## 🚀 Self-hosted, local-first deployment

Local-first is a first-class 2.0 feature, not an afterthought:

- **Single-binary delivery** — all components in one <100MB binary; no external dependencies or control plane required
- **One-command startup** — `curl | sh` or direct execution brings up a full cluster on any Linux host within 60 seconds
- **Fully offline capable** — air-gap support; images, snapshots, and the control plane can all be localized
- **Local-first data and state** — Actor state, snapshots, and workspaces stored locally or in user-designated storage by default
- **No licensing, no metering** — no license server, no per-session billing, no data call-home
- **Local observability** — logs, metrics, and events through the local CLI and standard tools
- **Progressive scaling** — start on a single machine, scale smoothly to multiple nodes while keeping the local-first control and data path

---

## 🧭 Roadmap & status

The [Sandbox 2.0 Roadmap](docs/roadmap-sandbox-2.0.md) is a **Draft**. The phased plan:

| Phase | Window | Focus | Status |
|---|---|---|---|
| **Phase 0** — Baseline & prototype | 2026 Q4 – 2027 Q1 | Actor/WorkerPool abstraction + minimal prototype, gVisor memory-snapshot validation, control-plane stress framework, RISC-V & E2B removal, local-first storage baseline, PQC technology selection | 🚧 **In progress** |
| **Phase 1** — 2.0 Alpha | 2027 Q1 – Q2 | Actor-Worker decoupling, gVisor full checkpoint/restore, dedicated control plane v1, image streaming MVP, basic RL primitives, PQC hybrid experimental (gRPC mTLS) | ⏳ Planned |
| **Phase 2** — 2.0 Beta | 2027 Q2 – Q3 | High-density scheduling, Kata/Firecracker state management, full SPIFFE + Merkle Tree certificates, state commit/replay, PQC production path, large-scale benchmarks | ⏳ Planned |
| **Phase 3** — 2.0 GA | 2027 Q4+ | Production stability, migration tooling, GPU/accelerator exploration, reference architectures, PQC officially recommended, public benchmarks & whitepaper | ⏳ Planned |

### Key success targets

| Metric | Target |
|--------|--------|
| Resume latency | Same-node resume P99 < 500–800ms |
| Cold start latency | TTFI P95 < 1s |
| Registered session scale | 100k–1M+ per cluster |
| Throughput | Sustained 1k–5k+ starts/resumes per second |
| Reliability | Zero failures in large-scale RL/Eval scenarios (durable state) |
| Compatibility | Zero breakage for CLI / Skill / MCP |
| Local-first | Single-binary startup, fully offline capable, no external dependencies |
| PQC | Hybrid mode available; full mTLS & Merkle Tree certificate support; controllable overhead |

---

## 🛠️ Platform support

| Architecture | Status |
|--------------|--------|
| x86_64 | ✅ Supported |
| ARM64 | ✅ Supported |
| RISC-V | ❌ No longer supported (removed starting 2.0) |

Isolation runtimes: **gVisor** (default) · **Kata Containers** · **Firecracker microVM**

---

## 🗺️ Target architecture

```
            k8e-sandbox-cli  /  MCP clients  /  Skills
                            │  (gRPC over mTLS, PQC-hybrid capable)
                            ▼
              ┌─────────────────────────────────┐
              │   K8E-SANDBOX CORE SERVICE      │
              │   Actor control plane · fleet   │
              │   API · authn/z · observability │
              │   ┌───────────────────────────┐ │
              │   │  authenticated workbench  │ │
              │   │  proxy (LoopX Workbench)  │ │
              └───┴───────────────────────────┴─┘
                     │                       │
      Standalone (default)            Cluster mode (optional)
      containerd + local SQLite       upstream Kubernetes control plane
      no Kubernetes required          nodes taken over by k8e-sandbox
                     │                       │
                     ▼                       ▼
        ┌─────────────────────────────────────────────┐
        │  SANDBOX PODS — gVisor / Kata / Firecracker │
        │  embedded pi agent + LoopX Workbench        │
        │  Actor state · CAS snapshots · SPIFFE id    │
        └─────────────────────────────────────────────┘
```

**This is the target architecture for 2.0 — it is being built right now and does not exist in shipped releases yet.** See the [roadmap](docs/roadmap-sandbox-2.0.md) and [KIP-35](docs/kip-35-sandbox-core-service-workbench.md) for the delivery plan.

---

## 🤝 Contributing

2.0 is a large undertaking and contributions are welcome — especially on the [Phase 0](docs/roadmap-sandbox-2.0.md#phased-plan) workstreams:

```bash
git clone https://github.com/<your-username>/k8e.git && cd k8e
git checkout -b feat/my-feature
make && make test
git push origin feat/my-feature
```

- 🐛 [Bug Reports](https://github.com/xiaods/k8e/issues/new)
- 💡 [Feature Requests](https://github.com/xiaods/k8e/issues/new)
- 🔍 [Open PRs](https://github.com/xiaods/k8e/pulls)
- 📐 [KIPs — design docs & roadmap](docs/README.md)

---

## 🛡️ Security

Report vulnerabilities via [GitHub Security Advisories](https://github.com/xiaods/k8e/security/advisories). Do not open public issues for security bugs.

> ⚠️ Reminder: 2.0 is under active development and **not production-ready**. Do not depend on its isolation or cryptographic guarantees for anything that matters.

---

## 📄 License

Apache License 2.0 — see [LICENSE](https://github.com/xiaods/k8e/blob/main/LICENSE).

---

## 🙏 Acknowledgments

| Project | Contribution |
|---|---|
| 🐄 [**K3s**](https://github.com/k3s-io/k3s) | Lightweight Kubernetes foundation that inspired K8E |
| ☸️ [**Kubernetes**](https://github.com/kubernetes/kubernetes) | The orchestration engine everything is built on |
| 🤖 [**agent-sandbox / Agent Substrate**](https://github.com/kubernetes-sigs/agent-sandbox) | Actor-Worker architecture and performance targets for 2.0 |
| 🔷 [**Cilium**](https://github.com/cilium/cilium) | eBPF-powered networking and per-session egress control |
| 🌐 [**CNCF**](https://cncf.io) | Fostering the open-source cloud native ecosystem |

---

<div align="center">

**k8e.sh — Open Source Agentic AI Sandbox Matrix**

[![GitHub](https://img.shields.io/badge/GitHub-xiaods%2Fk8e-181717?style=for-the-badge&logo=github)](https://github.com/xiaods/k8e)
[![Website](https://img.shields.io/badge/Website-k8e.sh-00D4FF?style=for-the-badge&logo=googlechrome&logoColor=white)](https://k8e.sh)
[![Docs](https://img.shields.io/badge/Docs-k8e.sh%2Fdocs-green?style=for-the-badge&logo=gitbook&logoColor=white)](https://k8e.sh/guide/what-is-k8e.html)
[![Roadmap](https://img.shields.io/badge/Roadmap-Sandbox%202.0-orange?style=for-the-badge&logo=map&logoColor=white)](docs/roadmap-sandbox-2.0.md)

*If K8E powers your agents, give us a ⭐ — it means the world to us!*

</div>
