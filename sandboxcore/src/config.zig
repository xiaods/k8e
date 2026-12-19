//! Build constants for the k8e-sandbox core service (KIP-35 Phase 0
//! skeleton).
//!
//! The skeleton runs with fixed defaults — the same zero-config convention
//! as sandboxd. The flag/env surface (via pkg/configfilearg) arrives when
//! the core service joins the k8e multicall and the standalone packaging.

pub const version = "0.0.0-skeleton";

/// Loopback by default: the skeleton serves plaintext HTTP with no auth
/// yet (the mTLS/auth seam lands with the gateway work). Change to
/// 0.0.0.0:7024 only on trusted networks.
pub const listen_addr = "127.0.0.1";
pub const listen_port: u16 = 7024;

/// SQLite-backed state (KIP-35 D4) lands with the standalone Worker; the
/// skeleton persists a single JSON state file here.
pub const state_dir = "/var/lib/k8e-sandbox";
