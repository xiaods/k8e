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
FROM python:3.11-slim

# Basic tools agents commonly need: git, curl, bash, node/npm
RUN apt-get update && apt-get install -y --no-install-recommends \
        bash curl git ca-certificates \
    && rm -rf /var/lib/apt/lists/*

# Node.js via NodeSource, pinned to the 24.x line — the loopx floor is
# >= 24.21.0 (KIP-35 D3). The check fails the build when the installed
# minor is older than the floor, so a setup_24.x regression cannot ship.
RUN curl -fsSL https://deb.nodesource.com/setup_24.x | bash - \
    && apt-get install -y --no-install-recommends nodejs \
    && rm -rf /var/lib/apt/lists/* \
    && node -e "const [maj,min] = process.versions.node.split('.').map(Number); \
        if (maj < 24 || (maj === 24 && min < 21)) { \
            console.error('node ' + process.versions.node + ' < loopx floor 24.21.0'); \
            process.exit(1); \
        } \
        console.log('node ' + process.versions.node + ' >= 24.21.0 ok');"

# TypeScript runtime: tsx for direct execution, typescript for tsc compilation
RUN npm install -g tsx typescript

# Embedded agent stack (KIP-35 D3): pi + loopx are baked into the image.
# Installed system-wide (NOT into the /workspace venv) so a runtime volume
# mount at /workspace cannot shadow them.
#
# pi — npm package @earendil-works/pi-coding-agent; the agent session every
# sandbox carries. Reached by clients over its rpc mode (newline JSON-RPC on
# stdin/stdout); provider keys never land in the sandbox (core-service model
# proxy, KIP-35 D1).
RUN npm install -g @earendil-works/pi-coding-agent

# loopx — PyPI package; per-sandbox workbench + goal/todo/verify control
# plane. The absolute pip path targets the system interpreter on purpose:
# PATH already points at the /workspace venv, which is volume-shadowed at
# runtime.
RUN /usr/local/bin/pip install --no-cache-dir loopx

# loopx workflow skills — baked at build time (owner decision 2026-12-18):
# the image build runs the skills install so every sandbox boots with the
# loopx skills present; no runtime mount, no sandboxd update path. Skills
# update with the image (rebuild/pull), keeping first-boot offline-friendly.
# /root/.pi/agent/skills is pi's skill discovery dir; the sandbox runs as
# root, so /root is stable across the container lifetime.
RUN /usr/local/bin/loopx workflow-skills --install --skills-dir /root/.pi/agent/skills

# Upgrade pip
RUN pip install --no-cache-dir --upgrade pip

# Python venv — default Python environment for all sandbox workloads.
# PATH points to /workspace/.venv so pip install goes to the writable workspace volume.
RUN python -m venv /workspace/.venv
ENV PATH="/workspace/.venv/bin:$PATH" \
    VIRTUAL_ENV="/workspace/.venv"

# /workspace is the shared agent filesystem (PVC-mounted at runtime)
RUN mkdir -p /workspace
WORKDIR /workspace

# Copy the arch-matched static sandboxd binary from stage 1
COPY --from=picker /sandboxd /sandboxd

EXPOSE 2024 8796

# sandboxd is PID 1: handles zombie reaping and signal forwarding, and
# supervises the embedded agent stack (pi rpc session + loopx workbench).
ENTRYPOINT ["/sandboxd"]
