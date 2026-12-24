# syntax=docker/dockerfile:1
# k8e-sandbox: PID 1 is sandboxd (Zig static binary), runs inside gVisor/Firecracker/Kata.
# Root inside the sandbox is safe — isolation is enforced by the RuntimeClass boundary.

# NOTE: no forced default here. `ARG TARGETARCH` below is populated by BuildKit
# from the target platform when building with `docker buildx build --platform ...`
# (automatic platform args). Declaring `ARG TARGETARCH=amd64` globally would pin
# the picker stage to amd64 and ship the x86_64 sandboxd into arm64 images.
ARG TARGETARCH

# ── Stage 1: pick the correct sandboxd binary for this arch ──────────────────
FROM busybox:musl AS picker
ARG TARGETARCH
COPY bin/sandboxd-x86_64-linux-musl   /bins/sandboxd-amd64
COPY bin/sandboxd-aarch64-linux-musl  /bins/sandboxd-arm64
RUN cp /bins/sandboxd-${TARGETARCH} /sandboxd && chmod +x /sandboxd

# ── Stage 2: runtime image ───────────────────────────────────────────────────
# node:24-bookworm-slim is the standard Node.js distribution channel: node
# v24.x satisfies pi's engine floor (>= 22.19.0) and the loopx floor
# (>= 24.21.0, KIP-35 D3) without piping any setup script into a shell
# (docker:S8482/S6506). Python comes from the same Debian sources.
FROM node:24-bookworm-slim

# Basic tools agents commonly need + Python 3.11 toolchain from Debian.
# python-is-python3 restores the conventional `python` command name.
RUN apt-get update && apt-get install -y --no-install-recommends \
        bash curl git ca-certificates \
        python3.11 python3-venv python3-pip python-is-python3 \
    && rm -rf /var/lib/apt/lists/*

# Fail the build when the node minor is older than the loopx floor, so a
# base-image regression cannot ship.
RUN node -e "const [maj,min] = process.versions.node.split('.').map(Number); \
    if (maj < 24 || (maj === 24 && min < 21)) { \
        console.error('node ' + process.versions.node + ' < loopx floor 24.21.0'); \
        process.exit(1); \
    } \
    console.log('node ' + process.versions.node + ' >= 24.21.0 ok');"

# TypeScript runtime: tsx for direct execution, typescript for tsc compilation.
# Pinned versions (docker:S8543) and --ignore-scripts (docker:S6505): these are
# prebuilt pure-JS packages with no install hooks to skip.
RUN npm install -g --ignore-scripts tsx@4.23.16 typescript@7.1.2

# Embedded agent stack (KIP-35 D3): pi + loopx are baked into the image.
# Installed system-wide (NOT into the /workspace venv) so a runtime volume
# mount at /workspace cannot shadow them.
#
# pi — npm package @earendil-works/pi-coding-agent; the agent session every
# sandbox carries. Reached by clients over its rpc mode (newline JSON-RPC on
# stdin/stdout); provider keys never land in the sandbox (core-service model
# proxy, KIP-35 D1). Pinned + --ignore-scripts: ships a prebuilt bundle with
# no install lifecycle scripts.
RUN npm install -g --ignore-scripts @earendil-works/pi-coding-agent@1.10.0

# loopx — PyPI package; per-sandbox workbench + goal/todo/verify control
# plane. The absolute pip path targets the system interpreter on purpose:
# PATH already points at the /workspace venv, which is volume-shadowed at
# runtime. Pinned version (docker:S8544) and --only-binary (docker:S8541):
# 2.4.3 ships a pure-Python wheel, so no setup.py is ever executed.
# --break-system-packages is the documented PEP 668 escape hatch for image
# builds (bookworm's system python is externally managed).
RUN pip3 install --break-system-packages --no-cache-dir \
        --only-binary :all: loopx==2.4.3

# loopx workflow skills — baked at build time (owner decision 2026-12-18):
# the image build runs the skills install so every sandbox boots with the
# loopx skills present; no runtime mount, no sandboxd update path. Skills
# update with the image (rebuild/pull), keeping first-boot offline-friendly.
# /home/node/.pi/agent/skills is pi's skill discovery dir ($HOME-based).
RUN /usr/local/bin/loopx workflow-skills --install --skills-dir /home/node/.pi/agent/skills

# Python venv — default Python environment for all sandbox workloads.
# PATH points to /workspace/.venv so pip install goes to the writable workspace volume.
RUN python -m venv /workspace/.venv \
    && /workspace/.venv/bin/pip install --no-cache-dir --upgrade pip==26.3.1
ENV PATH="/workspace/.venv/bin:$PATH" \
    VIRTUAL_ENV="/workspace/.venv"

# Run as the image's built-in non-root `node` user (uid 1000; docker:S6471).
# Isolation is still enforced by the RuntimeClass boundary; this removes
# the in-container root default. /workspace is chowned so the PVC mount at
# runtime is writable by the sandbox user.
# pi-session log lives in /var/log/sandboxd — daemon-owned, outside the
# /workspace user namespace so a retained workspace can never shadow or
# be overwritten by agent boot output.
RUN mkdir -p /var/log/sandboxd \
    && chown node:node /var/log/sandboxd \
    && chown -R node:node /workspace /home/node
WORKDIR /workspace

USER node

# Copy the arch-matched static sandboxd binary from stage 1
COPY --from=picker /sandboxd /sandboxd

# The embedded workbench's bearer token (loopx workbench requires
# LOOPX_WORKBENCH_TOKEN, >= 16 chars). The same value goes into the core
# service's K8E_SANDBOX_WORKBENCH_TOKEN (the k8e-sandbox-workbench
# Secret, see sandbox/cluster/README.md) so the /w/{id}/ proxy can
# present it. Alpha model: ONE image-level shared token — every sandbox
# built from this image carries the same credential, so a leak (or a
# real token baked into a public image) opens the workbench of every
# sandbox that can reach :8796, not just one. The registry holding this
# image must be private and :8796 must stay pod-internal (never exposed
# through a Service or port mapping). Per-sandbox tokens are the
# cluster-GA hardening item.
ARG LOOPX_WORKBENCH_TOKEN
ENV LOOPX_WORKBENCH_TOKEN=${LOOPX_WORKBENCH_TOKEN}
# Fail the build rather than ship an image whose workbench credential is
# empty (sandboxd would pass an empty token and every /w/{id}/ proxied
# request would 401).
RUN if [ -z "$LOOPX_WORKBENCH_TOKEN" ]; then \
        echo "ERROR: LOOPX_WORKBENCH_TOKEN is empty — rebuild with" >&2; \
        echo "  --build-arg LOOPX_WORKBENCH_TOKEN=<48-hex>" >&2; \
        echo "(e.g. openssl rand -hex 24; the SAME value must become the" >&2; \
        echo "k8e-sandbox-workbench Secret's token key — see sandbox/cluster/README.md)" >&2; \
        exit 1; \
    fi

EXPOSE 2024 8796

# sandboxd is PID 1: handles zombie reaping and signal forwarding, and
# supervises the embedded agent stack (pi rpc session + loopx workbench).
ENTRYPOINT ["/sandboxd"]
