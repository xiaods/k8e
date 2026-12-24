# syntax=docker/dockerfile:1
# k8e-sandbox controller image (KIP-35 D4 alpha install).
#
# The SAME core binary as standalone mode, staged as a static musl
# executable — cluster behavior comes from the env in manifests.yaml,
# not a different build. This is NOT the sandbox image (sandbox/
# Dockerfile): that image runs sandboxd as PID 1 inside gVisor Pods,
# and an unauthenticated execution daemon must never hold the
# controller's Pod-CRUD ServiceAccount credentials.
#
# Build from the repository root (bin/ is populated by
# `zig build sandboxcore`):
#   docker build -f sandbox/cluster/Dockerfile -t \
#     ghcr.io/xiaods/k8e-sandbox-controller:latest .
ARG TARGETARCH

# ── Stage 1: pick the correct core binary for this arch ─────────────────────
FROM busybox:musl AS picker
ARG TARGETARCH
COPY bin/k8e-sandbox-x86_64-linux-musl /bins/k8e-sandbox-amd64
COPY bin/k8e-sandbox-aarch64-linux-musl /bins/k8e-sandbox-arm64
RUN cp /bins/k8e-sandbox-${TARGETARCH} /k8e-sandbox && chmod +x /k8e-sandbox

# ── Stage 2: runtime image ───────────────────────────────────────────────────
# scratch: the core is a static musl binary (see sandboxcore/build.zig)
# with no runtime dependencies beyond the kernel.
FROM scratch
COPY --from=picker /k8e-sandbox /k8e-sandbox

# The Actor store lives under /var/lib/k8e-sandbox (config.state_dir).
# No volume is mounted in alpha: state is lost when the container is
# recreated — see sandbox/cluster/README.md.
EXPOSE 7024

ENTRYPOINT ["/k8e-sandbox"]
