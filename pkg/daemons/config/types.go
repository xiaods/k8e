package config

import (
	"crypto/tls"
	"fmt"
	"net"
	"net/http"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/rancher/wharfie/pkg/registries"
	"github.com/rancher/wrangler/v3/pkg/generated/controllers/core"
	"github.com/rancher/wrangler/v3/pkg/leader"
	"github.com/xiaods/k8e/pkg/generated/controllers/k8e.sh"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	utilnet "k8s.io/apimachinery/pkg/util/net"
	"k8s.io/apiserver/pkg/authentication/authenticator"
	"k8s.io/client-go/tools/record"
	utilsnet "k8s.io/utils/net"
)

const (
	EgressSelectorModeAgent    = "agent"
	EgressSelectorModeCluster  = "cluster"
	EgressSelectorModeDisabled = "disabled"
	EgressSelectorModePod      = "pod"
	CertificateRenewDays       = 90
	StreamServerPort           = "10010"

	// DefaultSandboxNamespace is the single source of truth for the fallback
	// sandbox namespace. The effective value is SandboxConfig.Namespace
	// (--sandbox-namespace / K8E_SANDBOX_NAMESPACE); the gateway/orchestrator,
	// the embedded e2b surface, the CLI and the server cert SANs all resolve
	// their default from here so nothing hardcodes "sandbox-matrix".
	DefaultSandboxNamespace = "sandbox-matrix"
)

// TLSConfig holds TLS certificate file paths for etcd connections.
type TLSConfig struct {
	CAFile   string
	CertFile string
	KeyFile  string
}

// DatastoreConfig holds configuration for the etcd datastore.
type DatastoreConfig struct {
	// Backend selects the managed datastore driver by name (for example
	// "etcd" or "tandem"). Empty means the default driver, which remains
	// embedded etcd until issue #592's M3 migration gate.
	Backend         string
	TandemBootstrap bool
	TandemJoin      string
	// TandemNodeID is this node's rqlite member identity and its lease-owner
	// identity. It must be unique across a cluster: two members sharing one
	// cannot form a Raft membership, and two lease owners sharing one string
	// defeat the single-expiry-owner claim. Empty falls back to the hostname,
	// which is a guess rather than a guarantee.
	TandemNodeID string
	// TandemRaftPeers is the Raft address of every voting member, this node
	// included. rqlite's automatic clustering needs the full set on every
	// node. Empty means a single-node deployment.
	TandemRaftPeers []string
	// TandemBootstrapExpect is the number of voters to wait for. Zero derives
	// it from the peer list, and an empty peer list means single-node.
	TandemBootstrapExpect int
	// TandemRaftPort overrides the Raft listener port, which several nodes on
	// one host need. Empty keeps the default.
	TandemRaftPort string
	// TandemRaftCert, TandemRaftKey and TandemRaftCA protect the rqlite Raft
	// listener between members. Empty means K8E issues a node certificate for
	// the advertised Raft address from its own etcd peer CA; set all three to
	// supply one instead. A partial set is refused rather than downgraded to
	// plaintext, because every committed write crosses that link.
	TandemRaftCert string
	TandemRaftKey  string
	TandemRaftCA   string
	// TandemRaftVerifyClient requires a peer to present a certificate signed
	// by the CA, which is what makes the listener mutually authenticated
	// instead of merely encrypted.
	TandemRaftVerifyClient bool
	// TandemRaftServerName names the host a peer's certificate must carry.
	// Raft members dial each other by address, so without it every member
	// needs an IP SAN of its own.
	TandemRaftServerName string
	Endpoint             string
	BackendTLSConfig     TLSConfig
	ServerTLSConfig      TLSConfig
	NotifyInterval       time.Duration
}

// ETCDConfig holds runtime etcd connection information.
type ETCDConfig struct {
	Endpoints   []string
	TLSConfig   TLSConfig
	LeaderElect bool
}

type Node struct {
	Docker                   bool
	ContainerRuntimeEndpoint string
	ImageServiceEndpoint     string
	SELinux                  bool
	EnablePProf              bool
	SupervisorMetrics        bool
	EmbeddedRegistry         bool
	EgressSelectorMode       string
	Containerd               Containerd
	CRIDockerd               CRIDockerd
	Images                   string
	AgentConfig              Agent
	Token                    string
	Certificate              *tls.Certificate
	ServerHTTPSPort          int
	SupervisorPort           int
	DefaultRuntime           string
}

type EtcdS3 struct {
	AccessKey     string          `json:"accessKey,omitempty"`
	Bucket        string          `json:"bucket,omitempty"`
	ConfigSecret  string          `json:"configSecret,omitempty"`
	Endpoint      string          `json:"endpoint,omitempty"`
	EndpointCA    string          `json:"endpointCA,omitempty"`
	Folder        string          `json:"folder,omitempty"`
	Proxy         string          `json:"proxy,omitempty"`
	Region        string          `json:"region,omitempty"`
	SecretKey     string          `json:"secretKey,omitempty"`
	Insecure      bool            `json:"insecure,omitempty"`
	SkipSSLVerify bool            `json:"skipSSLVerify,omitempty"`
	Timeout       metav1.Duration `json:"timeout,omitempty"`
}

type Containerd struct {
	Address        string
	Log            string
	Root           string
	State          string
	Config         string
	Opt            string
	Template       string
	BlockIOConfig  string
	RDTConfig      string
	Registry       string
	NoDefault      bool
	NonrootDevices bool
	SELinux        bool
	Debug          bool
}

type CRIDockerd struct {
	Address string
	Root    string
}

type Agent struct {
	PodManifests            string
	NodeName                string
	NodeConfigPath          string
	ClientKubeletCert       string
	ClientKubeletKey        string
	ServingKubeletCert      string
	ServingKubeletKey       string
	ServiceCIDR             *net.IPNet
	ServiceCIDRs            []*net.IPNet
	ServiceNodePortRange    utilnet.PortRange
	ClusterCIDR             *net.IPNet
	ClusterCIDRs            []*net.IPNet
	ClusterDNS              net.IP
	ClusterDNSs             []net.IP
	ClusterDomain           string
	ResolvConf              string
	RootDir                 string
	KubeletConfigDir        string // KubeletConfiguration drop-in dir; see pkg/daemons/agent
	KubeConfigKubelet       string
	KubeConfigKubeProxy     string
	KubeConfigK8eController string
	NodeIP                  string
	NodeIPs                 []net.IP
	NodeExternalIP          string
	NodeExternalIPs         []net.IP
	NodeInternalDNSs        []string
	NodeExternalDNSs        []string
	RuntimeSocket           string
	ImageServiceSocket      string
	ListenAddress           string
	ClientCA                string
	CNIBinDir               string
	CNIConfDir              string
	ExtraKubeletArgs        []string
	ExtraKubeProxyArgs      []string
	PauseImage              string
	Snapshotter             string
	Systemd                 bool
	CNIPlugin               bool
	NodeTaints              []string
	NodeLabels              []string
	ImageCredProvBinDir     string
	ImageCredProvConfig     string
	IPSECPSK                string
	Registry                *registries.Registry
	SystemDefaultRegistry   string
	AirgapExtraRegistry     []string
	DisableCCM              bool
	MinTLSVersion           string
	CipherSuites            []string
	Rootless                bool
	ProtectKernelDefaults   bool
	DisableServiceLB        bool
	EnableIPv4              bool
	EnableIPv6              bool
	VLevel                  int
	VModule                 string
	LogFile                 string
	AlsoLogToStderr         bool
}

// CriticalControlArgs contains parameters that all control plane nodes in HA must share
// The cli tag is used to provide better error information to the user on mismatch
type CriticalControlArgs struct {
	ClusterDNSs           []net.IP     `cli:"cluster-dns"`
	ClusterIPRanges       []*net.IPNet `cli:"cluster-cidr"`
	ClusterDNS            net.IP       `cli:"cluster-dns"`
	ClusterDomain         string       `cli:"cluster-domain"`
	ClusterIPRange        *net.IPNet   `cli:"cluster-cidr"`
	DisableCCM            bool         `cli:"disable-cloud-controller"`
	DisableHelmController bool         `cli:"disable-helm-controller"`
	EncryptSecrets        bool         `cli:"secrets-encryption"`
	EmbeddedRegistry      bool         `cli:"embedded-registry"`
	EgressSelectorMode    string       `cli:"egress-selector-mode"`
	ServiceIPRange        *net.IPNet   `cli:"service-cidr"`
	ServiceIPRanges       []*net.IPNet `cli:"service-cidr"`
	SupervisorMetrics     bool         `cli:"supervisor-metrics"`
}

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
	// DisableE2B disables the embedded E2B-compatible HTTP server (KIP-18).
	// On by default (false = enabled): the e2b server embeds in the k8e-server
	// process, listening on E2BListen (default 0.0.0.0:3676) and dialing the
	// in-process gRPC gateway over loopback. External exposure is via the
	// Cilium Gateway API (HTTPRoute/TCPRoute), never a direct host port.
	DisableE2B bool
	E2BListen  string
	// E2BAPIKey is an optional extra token for the embedded E2B server
	// (KIP-18). Official e2b SDKs require "e2b_" + hex (client-side
	// validateApiKey); the bare token is compared after stripping "e2b_".
	// The embedded server also loads keys from the sandbox-apikeys Secret
	// (same store as the gRPC gateway), so this flag may be empty when keys
	// are created with `k8e sandbox-apikey create`. Empty static key plus
	// empty Secret rejects every control-plane request with 401.
	E2BAPIKey string
	// DisableLocalAuth turns off the gateway's loopback exemption
	// (--sandbox-disable-local-auth / K8E_SANDBOX_DISABLE_LOCAL_AUTH): every
	// gRPC peer, including loopback, must then present a client certificate
	// signed by the sandbox CA. Default false preserves LocalAuth. The
	// embedded e2b client mints such a certificate from the sandbox CA at
	// startup; a local k8e-sandbox-cli (which dials loopback with no client
	// cert) is rejected while this is set unless it authenticates with an
	// API key.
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
	// SkipTLSMirror disables the leader-gated sandbox-e2b TLS mirror loop
	// (KIP-30 M3.2): the loop mirrors /var/lib/k8e/server/tls/sandbox-server
	// {.crt,.key} into the sandbox-e2b Secret so the Gateway https listener is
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

type Control struct {
	CriticalControlArgs
	AdvertisePort int
	AdvertiseIP   string
	// The port which kubectl clients can access k8s
	HTTPSPort int
	// The port which custom k8e API runs on
	SupervisorPort int
	// The port which kube-apiserver runs on
	APIServerPort        int
	APIServerBindAddress string
	AgentToken           string `json:"-"`
	Token                string `json:"-"`
	ServiceNodePortRange *utilnet.PortRange
	KubeConfigOutput     string
	KubeConfigMode       string
	KubeConfigGroup      string
	HelmJobImage         string
	DataDir              string
	Datastore            DatastoreConfig `json:"-"`
	Disables             map[string]bool
	DisableAgent         bool
	// Deprecated internal fields retained only while the legacy snapshot
	// package is removed; no CLI path sets these values.
	DisableETCD              bool
	ClusterInit              bool
	DisableAPIServer         bool
	DisableControllerManager bool
	DisableScheduler         bool
	Rootless                 bool
	ExtraAPIArgs             []string
	ExtraControllerArgs      []string
	ExtraCloudControllerArgs []string
	ExtraEtcdArgs            []string
	ExtraSchedulerAPIArgs    []string
	NoLeaderElect            bool
	JoinURL                  string
	IPSECPSK                 string
	DefaultLocalStoragePath  string
	Skips                    map[string]bool
	SystemDefaultRegistry    string
	ClusterReset             bool
	ClusterResetRestorePath  string
	MinTLSVersion            string
	CipherSuites             []string
	TLSMinVersion            uint16   `json:"-"`
	TLSCipherSuites          []uint16 `json:"-"`
	EtcdSnapshotName         string   `json:"-"`
	EtcdDisableSnapshots     bool     `json:"-"`
	EtcdExposeMetrics        bool     `json:"-"`
	EtcdSnapshotDir          string   `json:"-"`
	EtcdSnapshotCron         string   `json:"-"`
	EtcdSnapshotRetention    int      `json:"-"`
	EtcdSnapshotCompress     bool     `json:"-"`
	EtcdListFormat           string   `json:"-"`
	EtcdS3                   *EtcdS3  `json:"-"`
	ServerNodeName           string
	VLevel                   int
	VModule                  string
	DisableSandboxMatrix     bool
	SandboxConfig            SandboxConfig
	// CiliumDNSProxyEnabled opts into the Cilium L7 DNS proxy (FQDN network
	// policies). Off by default — see KIP-16 M10 / issue #510.
	CiliumDNSProxyEnabled bool

	BindAddress string
	SANs        []string
	SANSecurity bool
	PrivateIP   string
	Runtime     *ControlRuntime `json:"-"`
}

// BindAddressOrLoopback returns an IPv4 or IPv6 address suitable for embedding in
// server URLs. If a bind address was configured, that is returned. If the
// chooseHostInterface parameter is true, and a suitable default interface can be
// found, that interface's address is returned.  If neither of the previous were used,
// the loopback address is returned. If the urlSafe parameter is true, IPv6 addresses
// are enclosed in square brackets, as per RFC2732.
func (c *Control) BindAddressOrLoopback(chooseHostInterface, urlSafe bool) string {
	ip := c.BindAddress
	if ip == "" && chooseHostInterface {
		if hostIP, _ := utilnet.ChooseHostInterface(); len(hostIP) > 0 {
			ip = hostIP.String()
		}
	}
	if urlSafe && utilsnet.IsIPv6String(ip) {
		return fmt.Sprintf("[%s]", ip)
	} else if ip != "" {
		return ip
	}
	return c.Loopback(urlSafe)
}

// Loopback returns an IPv4 or IPv6 loopback address, depending on whether the cluster
// service CIDRs indicate an IPv4/Dual-Stack or IPv6 only cluster. If the urlSafe
// parameter is true, IPv6 addresses are enclosed in square brackets, as per RFC2732.
func (c *Control) Loopback(urlSafe bool) string {
	if utilsnet.IsIPv6CIDR(c.ServiceIPRange) {
		if urlSafe {
			return "[::1]"
		}
		return "::1"
	}
	return "127.0.0.1"
}

type ControlRuntimeBootstrap struct {
	ETCDServerCA       string `rotate:"true"`
	ETCDServerCAKey    string `rotate:"true"`
	ETCDPeerCA         string `rotate:"true"`
	ETCDPeerCAKey      string `rotate:"true"`
	ServerCA           string `rotate:"true"`
	ServerCAKey        string `rotate:"true"`
	ClientCA           string `rotate:"true"`
	ClientCAKey        string `rotate:"true"`
	ServiceKey         string `rotate:"true"`
	PasswdFile         string
	RequestHeaderCA    string `rotate:"true"`
	RequestHeaderCAKey string `rotate:"true"`
	IPSECKey           string
	EncryptionConfig   string
	EncryptionHash     string
}

type ControlRuntime struct {
	ControlRuntimeBootstrap

	HTTPBootstrap                        bool
	APIServerReady                       <-chan struct{}
	ContainerRuntimeReady                <-chan struct{}
	ETCDReady                            <-chan struct{}
	StartupHooksWg                       *sync.WaitGroup
	ClusterControllerStarts              map[string]leader.Callback
	LeaderElectedClusterControllerStarts map[string]leader.Callback

	ClientKubeAPICert string
	ClientKubeAPIKey  string
	NodePasswdFile    string

	SigningClientCA   string
	SigningServerCA   string
	ServiceCurrentKey string

	KubeConfigAdmin           string
	KubeConfigSupervisor      string
	KubeConfigController      string
	KubeConfigScheduler       string
	KubeConfigAPIServer       string
	KubeConfigCloudController string

	ServingKubeAPICert string
	ServingKubeAPIKey  string
	ServingKubeletKey  string
	ServerToken        string
	AgentToken         string
	APIServer          http.Handler
	Handler            http.Handler
	Tunnel             http.Handler
	Authenticator      authenticator.Request

	EgressSelectorConfig  string
	CloudControllerConfig string

	ClientAuthProxyCert string
	ClientAuthProxyKey  string

	ClientAdminCert           string
	ClientAdminKey            string
	ClientSupervisorCert      string
	ClientSupervisorKey       string
	ClientControllerCert      string
	ClientControllerKey       string
	ClientSchedulerCert       string
	ClientSchedulerKey        string
	ClientKubeProxyCert       string
	ClientKubeProxyKey        string
	ClientKubeletKey          string
	ClientCloudControllerCert string
	ClientCloudControllerKey  string
	ClientK8eControllerCert   string
	ClientK8eControllerKey    string

	ServerETCDCert           string
	ServerETCDKey            string
	PeerServerClientETCDCert string
	PeerServerClientETCDKey  string
	ClientETCDCert           string
	ClientETCDKey            string

	// TandemRaftNodeCert and TandemRaftNodeKey are the credentials the rqlite
	// Raft listener on this node presents to its peers. They are issued from
	// ETCDPeerCA — which every server already shares — and carry the advertised
	// Raft address as a SAN, because a peer verifies the certificate against
	// the address it dialled. They are deliberately not part of
	// ControlRuntimeBootstrap: they are per-node, so they must not be copied
	// to a joining server.
	TandemRaftNodeCert string
	TandemRaftNodeKey  string

	K8e        *k8e.Factory
	Core       *core.Factory
	Event      record.EventRecorder
	EtcdConfig ETCDConfig
}

func NewRuntime(containerRuntimeReady <-chan struct{}) *ControlRuntime {
	return &ControlRuntime{
		ContainerRuntimeReady:                containerRuntimeReady,
		ClusterControllerStarts:              map[string]leader.Callback{},
		LeaderElectedClusterControllerStarts: map[string]leader.Callback{},
	}
}

type ArgString []string

func (a ArgString) String() string {
	b := strings.Builder{}
	for _, s := range a {
		if b.Len() > 0 {
			b.WriteString(" ")
		}
		b.WriteString(s)
	}
	return b.String()
}

// GetArgs appends extra arguments to existing arguments with logic to override any default
// arguments whilst also allowing to prefix and suffix default string slice arguments.
func GetArgs(initialArgs map[string]string, extraArgs []string) []string {
	const hyphens = "--"

	multiArgs := make(map[string][]string)

	for _, unsplitArg := range extraArgs {
		splitArg := strings.SplitN(strings.TrimPrefix(unsplitArg, hyphens), "=", 2)
		arg := splitArg[0]
		value := "true"
		if len(splitArg) > 1 {
			value = splitArg[1]
		}

		// After the first iteration, initial args will be empty when handling
		// duplicate arguments as they will form part of existingValues
		cleanedArg := strings.TrimRight(arg, "-+")
		initialValue, initialValueExists := initialArgs[cleanedArg]
		existingValues, existingValuesFound := multiArgs[cleanedArg]

		newValues := make([]string, 0)
		if strings.HasSuffix(arg, "+") { // Append value to initial args
			if initialValueExists {
				newValues = append(newValues, initialValue)
			}
			if existingValuesFound {
				newValues = append(newValues, existingValues...)
			}
			newValues = append(newValues, value)

		} else if strings.HasSuffix(arg, "-") { // Prepend value to initial args
			newValues = append(newValues, value)
			if initialValueExists {
				newValues = append(newValues, initialValue)
			}
			if existingValuesFound {
				newValues = append(newValues, existingValues...)
			}
		} else { // Append value ignoring initial args
			if existingValuesFound {
				newValues = append(newValues, existingValues...)
			}
			newValues = append(newValues, value)
		}

		delete(initialArgs, cleanedArg)
		multiArgs[cleanedArg] = newValues

	}

	// Add any remaining initial args to the map
	for arg, value := range initialArgs {
		multiArgs[arg] = []string{value}
	}

	// Get args so we can output them sorted whilst preserving the order of
	// repeated keys
	var keys []string
	for arg := range multiArgs {
		keys = append(keys, arg)
	}
	sort.Strings(keys)

	var args []string
	for _, arg := range keys {
		values := multiArgs[arg]
		for _, value := range values {
			cmd := fmt.Sprintf("%s%s=%s", hyphens, strings.TrimPrefix(arg, hyphens), value)
			args = append(args, cmd)
		}
	}

	return args
}
