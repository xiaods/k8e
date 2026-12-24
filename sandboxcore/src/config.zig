//! Build constants for the k8e-sandbox core service (KIP-35 Phase 0
//! skeleton).
//!
//! The skeleton runs with fixed defaults — the same zero-config convention
//! as sandboxd. The flag/env surface (via pkg/configfilearg) arrives when
//! the core service joins the k8e multicall and the standalone packaging.

const std = @import("std");

pub const version = "0.0.0-skeleton";

/// Loopback by default: the skeleton serves plaintext HTTP with no auth
/// yet (the mTLS/auth seam lands with the gateway work). The cluster
/// install overrides the bind address to 0.0.0.0 via
/// K8E_SANDBOX_LISTEN_ADDR (the kubelet probe and the Service need the
/// Pod IP, and the manifest pairs the override with a NetworkPolicy);
/// never widen it beyond a trusted network.
pub const listen_addr = "127.0.0.1";
pub const listen_port: u16 = 7024;

/// SQLite-backed state (KIP-35 D4) lands with the standalone Worker; the
/// skeleton persists a single JSON state file here.
pub const state_dir = "/var/lib/k8e-sandbox";

/// Default sandbox image rootfs for standalone Actors: the Spike B image
/// staged under the state dir (runsc consumes it as the bundle's rootfs).
/// A request may override per Actor with "image".
pub const default_rootfs = "/var/lib/k8e-sandbox/images/default";

/// Staged sandbox images live under <images_dir>/<name>; POST /v1/images
/// unpacks a tarball here atomically.
pub const images_dir = "/var/lib/k8e-sandbox/images";

/// Standalone sandboxes live under <sandbox_root>/<id>/ (bundle +
/// checkpoint); runsc is resolved from --runsc-bin/RUNSC_BIN, the
/// conventional /usr/local/bin, or PATH.
pub const sandbox_root = "/var/lib/k8e-sandbox/sandboxes";

/// runsc invocation timeout: lifecycle ops are short; a hung runsc must
/// not wedge the Actor state machine.
pub const runsc_timeout_ns: u64 = 30 * std.time.ns_per_s;
