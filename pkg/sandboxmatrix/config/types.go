package config

// DefaultSandboxNamespace is the single source of truth for the fallback
// sandbox namespace. The effective value is SandboxConfig.Namespace
// (--sandbox-namespace / K8E_SANDBOX_NAMESPACE); the gateway/orchestrator,
// the HTTP expose proxy, the CLI and the server cert SANs all resolve
// their default from here so nothing hardcodes "sandbox-matrix".
//
// Extracted from pkg/daemons/config (KIP-34 D2 removal: the embedded
// control plane is deleted; this is the kept surface's shared config).
const DefaultSandboxNamespace = "sandbox-matrix"

// SandboxConfig holds configuration for the Agentic AI Sandbox Matrix.
type SandboxConfig struct {
	DefaultRuntime string
	DefaultImage   string
	DefaultCPU     string
	DefaultMemory  string
	GRPCPort       int
	Namespace      string
	// AllowedRuntimes is the runtime-class allowlist templates may pin and
	// sessions may use (KIP-31: the gateway resolver and the build controller
	// validate against it). Empty means the built-in default set
	// (gvisor, kata, firecracker).
	AllowedRuntimes []string
	// LayerStoreDir, when set, enables the server-side content-addressed
	// snapshot layer registry (KIP-16 M2 / issue #511).
	LayerStoreDir string
	// CiliumDNSProxyEnabled opts into Cilium toFQDNs egress enforcement for
	// sessions with allowedHosts (KIP-16 M10 / issue #510).
	CiliumDNSProxyEnabled bool
	// LeaderElectionIdentity is the per-node identity used to contend for the
	// sandboxmatrix-controller Lease in HA clusters. Empty means hostname.
	// Only the elected leader runs the warm-pool/GC/idle reconcilers; the
	// gRPC gateway runs on every node regardless.
	LeaderElectionIdentity string
	// HTTPListen is the sandbox HTTP listener address (default
	// 0.0.0.0:3676): the in-process KIP-24 expose reverse proxy that fronts
	// exposed in-pod service ports. External exposure is via the Cilium
	// Gateway API (HTTPRoute/TCPRoute), never a direct host port.
	HTTPListen string
	// DisableLocalAuth turns off the gateway's loopback exemption
	// (--sandbox-disable-local-auth / K8E_SANDBOX_DISABLE_LOCAL_AUTH): every
	// gRPC peer, including loopback, must then present a client certificate
	// signed by the sandbox CA. Default false preserves LocalAuth. A local
	// k8e-sandbox-cli (which dials loopback with no client cert) is rejected
	// while this is set unless it authenticates with an API key.
	DisableLocalAuth bool
	// AdvertiseHostname is the external DNS name (or IP) remote clients dial to reach
	// the sandbox gRPC gateway; it is added to the gateway's server cert SANs. In AWS
	// the host's interfaces only carry private VPC IPs, so the public domain/EIP must be
	// supplied explicitly (--sandbox-advertise-hostname / K8E_SANDBOX_ADVERTISED_HOSTNAME)
	// for mTLS handshakes against the public name to succeed.
	AdvertiseHostname string
	// ExposeBaseURL is the public base URL (scheme://host[:port]) prefixed to
	// KIP-24 exposed-service URLs (http://<base>/k8e/expose/<session>/<port>/).
	// When unset, defaults to http://<advertise-hostname>, then to
	// http://<advertise-ip> (the host private IP pinned as the Cilium Gateway's
	// LoadBalancer address), then http://localhost.
	// Set it to the reachable gateway entry, e.g. http://gw.example.com or
	// http://ec2-...:31422 when using NodePort without a LoadBalancer IP.
	ExposeBaseURL string
	// AdvertiseIP is the routable host private IP resolved at server start
	// (--advertise-address → apiserver bind → default-route interface; never
	// loopback). It is both the Cilium Gateway LoadBalancer address (one-click
	// expose on bare metal) and the default host for exposed-service URLs.
	AdvertiseIP string
	// SkipEndpointSliceController disables the leader-gated
	// sandbox-grpc-gateway EndpointSlice reconciler (KIP-30 M3.1): the
	// reconciler owns the slice and writes one endpoint per server node's
	// routable addresses, replacing the staged single-address slice. Set
	// true for operators who manage the object externally (MetalLB-style
	// VIP fronting, cloud LB membership).
	SkipEndpointSliceController bool
	// SkipTLSMirror disables the leader-gated sandbox-gateway-tls TLS mirror loop
	// (KIP-30 M3.2): the loop mirrors /var/lib/k8e/server/tls/sandbox-server
	// {.crt,.key} into the sandbox-gateway-tls Secret so the Gateway https listener is
	// valid out of the box. The loop takes over only when the Secret is absent
	// or already carries its label/field manager — a hand-created Secret
	// (cert-manager, purchased cert, operator file) is never touched. Set to
	// true for operators who manage that Secret externally.
	SkipTLSMirror bool
	// SkipNodeRuntimeLabels disables the leader-gated mirror of the
	// sandbox.k8e.io/runtime-classes node annotation to the
	// sandbox.k8e.io/runtime-class-<class> node labels (KIP-30 M3.3). Set
	// true when node labels are managed externally.
	SkipNodeRuntimeLabels bool
}
