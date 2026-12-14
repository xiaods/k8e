package cmds

import (
	"context"
	"sync"
	"time"

	"github.com/urfave/cli"
	"github.com/xiaods/k8e/pkg/daemons/config"
	"github.com/xiaods/k8e/pkg/version"
)

const (
	defaultSnapshotRentention    = 5
	defaultSnapshotIntervalHours = 12
)

type StartupHookArgs struct {
	APIServerReady       <-chan struct{}
	KubeConfigSupervisor string
	Skips                map[string]bool
	Disables             map[string]bool
}

type StartupHook func(context.Context, *sync.WaitGroup, StartupHookArgs) error

type Server struct {
	ClusterCIDR          cli.StringSlice
	AgentToken           string
	AgentTokenFile       string
	Token                string
	TokenFile            string
	ClusterSecret        string
	ServiceCIDR          cli.StringSlice
	ServiceNodePortRange string
	ClusterDNS           cli.StringSlice
	ClusterDomain        string
	// The port which kubectl clients can access k8s
	HTTPSPort int
	// The port which custom k8e API runs on
	SupervisorPort int
	// The port which kube-apiserver runs on
	APIServerPort            int
	APIServerBindAddress     string
	DataDir                  string
	DisableAgent             bool
	KubeConfigOutput         string
	KubeConfigMode           string
	KubeConfigGroup          string
	HelmJobImage             string
	TLSSan                   cli.StringSlice
	TLSSanSecurity           bool
	ExtraAPIArgs             cli.StringSlice
	ExtraEtcdArgs            cli.StringSlice
	ExtraSchedulerArgs       cli.StringSlice
	ExtraControllerArgs      cli.StringSlice
	ExtraCloudControllerArgs cli.StringSlice
	Rootless                 bool
	DatastoreBackend         string
	DatastoreEndpoint        string
	TandemBootstrap          bool
	TandemJoin               string
	TandemNodeID             string
	TandemRaftPeers          cli.StringSlice
	TandemBootstrapExpect    int
	TandemRaftPort           string
	TandemRaftCert           string
	TandemRaftKey            string
	TandemRaftCA             string
	TandemRaftVerifyClient   bool
	TandemRaftServerName     string
	DatastoreCAFile          string
	DatastoreCertFile        string
	DatastoreKeyFile         string
	AdvertiseIP              string
	AdvertisePort            int
	DisableScheduler         bool
	ServerURL                string
	EgressSelectorMode       string
	DefaultLocalStoragePath  string
	DisableCCM               bool
	DisableHelmController    bool
	DisableKubeProxy         bool
	DisableCilium            bool
	CiliumDNSProxyEnabled    bool
	DisableAPIServer         bool
	DisableControllerManager bool
	EmbeddedRegistry         bool
	ClusterReset             bool
	ClusterResetRestorePath  string
	EncryptSecrets           bool
	EncryptForce             bool
	EncryptOutput            string
	EncryptSkip              bool
	SystemDefaultRegistry    string
	StartupHooks             []StartupHook
	SupervisorMetrics        bool
	EtcdSnapshotName         string
	EtcdDisableSnapshots     bool
	EtcdExposeMetrics        bool
	EtcdSnapshotDir          string
	EtcdSnapshotCron         string
	EtcdSnapshotRetention    int
	EtcdSnapshotCompress     bool
	EtcdListFormat           string
	EtcdS3                   bool
	EtcdS3Endpoint           string
	EtcdS3EndpointCA         string
	EtcdS3SkipSSLVerify      bool
	EtcdS3AccessKey          string
	EtcdS3SecretKey          string
	EtcdS3BucketName         string
	EtcdS3Region             string
	EtcdS3Folder             string
	EtcdS3Proxy              string
	EtcdS3ConfigSecret       string
	EtcdS3Timeout            time.Duration
	EtcdS3Insecure           bool
	DisableSandboxMatrix     bool
	DisableE2B               bool
	E2BListen                string
	E2BAPIKey                string
	SandboxDisableLocalAuth  bool
	SandboxDefaultRuntime    string
	SandboxDefaultImage      string
	SandboxDefaultCPU        string
	SandboxDefaultMemory     string
	SandboxGRPCPort          int
	SandboxRuntimes          cli.StringSlice
	SandboxNamespace         string
	SandboxAdvertiseHostname string
	SandboxExposeBaseURL     string
	SkipTLSMirror            bool
	SkipEndpointSlice        bool
	SkipNodeRuntimeLabels    bool
}

var (
	ServerConfig Server
	DataDirFlag  = &cli.StringFlag{
		Name:        "data-dir,d",
		Usage:       "(data) Folder to hold state default /var/lib/" + version.Program + " or ${HOME}/." + version.Program + " if not root",
		Destination: &ServerConfig.DataDir,
		EnvVar:      version.ProgramUpper + "_DATA_DIR",
	}
	ServerToken = &cli.StringFlag{
		Name:        "token,t",
		Usage:       "(cluster) Shared secret used to join a server or agent to a cluster",
		Destination: &ServerConfig.Token,
		EnvVar:      version.ProgramUpper + "_TOKEN",
	}
	ClusterCIDR = &cli.StringSliceFlag{
		Name:  "cluster-cidr",
		Usage: "(networking) IPv4/IPv6 network CIDRs to use for pod IPs (default: 10.42.0.0/16)",
		Value: &ServerConfig.ClusterCIDR,
	}
	ServiceCIDR = &cli.StringSliceFlag{
		Name:  "service-cidr",
		Usage: "(networking) IPv4/IPv6 network CIDRs to use for service IPs (default: 10.43.0.0/16)",
		Value: &ServerConfig.ServiceCIDR,
	}
	ServiceNodePortRange = &cli.StringFlag{
		Name:        "service-node-port-range",
		Usage:       "(networking) Port range to reserve for services with NodePort visibility",
		Destination: &ServerConfig.ServiceNodePortRange,
		Value:       "30000-32767",
	}
	ClusterDNS = &cli.StringSliceFlag{
		Name:  "cluster-dns",
		Usage: "(networking) IPv4 Cluster IP for coredns service. Should be in your service-cidr range (default: 10.43.0.10)",
		Value: &ServerConfig.ClusterDNS,
	}
	ClusterDomain = &cli.StringFlag{
		Name:        "cluster-domain",
		Usage:       "(networking) Cluster Domain",
		Destination: &ServerConfig.ClusterDomain,
		Value:       "cluster.local",
	}
	ExtraAPIArgs = &cli.StringSliceFlag{
		Name:  "kube-apiserver-arg",
		Usage: "(flags) Customized flag for kube-apiserver process",
		Value: &ServerConfig.ExtraAPIArgs,
	}
	ExtraEtcdArgs = &cli.StringSliceFlag{
		Name:  "etcd-arg",
		Usage: "(flags) Customized flag for etcd process",
		Value: &ServerConfig.ExtraEtcdArgs,
	}
	ExtraSchedulerArgs = &cli.StringSliceFlag{
		Name:  "kube-scheduler-arg",
		Usage: "(flags) Customized flag for kube-scheduler process",
		Value: &ServerConfig.ExtraSchedulerArgs,
	}
	ExtraControllerArgs = &cli.StringSliceFlag{
		Name:  "kube-controller-manager-arg",
		Usage: "(flags) Customized flag for kube-controller-manager process",
		Value: &ServerConfig.ExtraControllerArgs,
	}
)

var ServerFlags = []cli.Flag{
	ConfigFlag,
	DebugFlag,
	VLevel,
	VModule,
	LogFile,
	AlsoLogToStderr,
	BindAddressFlag,
	&cli.IntFlag{
		Name:        "https-listen-port",
		Usage:       "(listener) HTTPS listen port",
		Value:       6443,
		Destination: &ServerConfig.HTTPSPort,
	},
	&cli.StringFlag{
		Name:        "advertise-address",
		Usage:       "(listener) IPv4/IPv6 address that apiserver uses to advertise to members of the cluster (default: node-external-ip/node-ip)",
		Destination: &ServerConfig.AdvertiseIP,
	},
	&cli.IntFlag{
		Name:        "advertise-port",
		Usage:       "(listener) Port that apiserver uses to advertise to members of the cluster (default: listen-port)",
		Destination: &ServerConfig.AdvertisePort,
	},
	&cli.StringSliceFlag{
		Name:  "tls-san",
		Usage: "(listener) Add additional hostnames or IPv4/IPv6 addresses as Subject Alternative Names on the server TLS cert",
		Value: &ServerConfig.TLSSan,
	},
	&cli.BoolTFlag{
		Name:        "tls-san-security",
		Usage:       "(listener) Protect the server TLS cert by refusing to add Subject Alternative Names not associated with the kubernetes apiserver service, server nodes, or values of the tls-san option (default: true)",
		Destination: &ServerConfig.TLSSanSecurity,
	},
	DataDirFlag,
	ClusterCIDR,
	ServiceCIDR,
	ServiceNodePortRange,
	ClusterDNS,
	ClusterDomain,
	&cli.StringFlag{
		Name:        "egress-selector-mode",
		Usage:       "(networking) One of 'agent', 'cluster', 'pod', 'disabled'",
		Destination: &ServerConfig.EgressSelectorMode,
		Value:       "agent",
	},
	&cli.StringFlag{
		Name:        "write-kubeconfig,o",
		Usage:       "(client) Write kubeconfig for admin client to this file",
		Destination: &ServerConfig.KubeConfigOutput,
		EnvVar:      version.ProgramUpper + "_KUBECONFIG_OUTPUT",
	},
	&cli.StringFlag{
		Name:        "write-kubeconfig-mode",
		Usage:       "(client) Write kubeconfig with this mode",
		Destination: &ServerConfig.KubeConfigMode,
		EnvVar:      version.ProgramUpper + "_KUBECONFIG_MODE",
	},
	&cli.StringFlag{
		Name:        "write-kubeconfig-group",
		Usage:       "(client) Write kubeconfig with this group",
		Destination: &ServerConfig.KubeConfigGroup,
		EnvVar:      version.ProgramUpper + "_KUBECONFIG_GROUP",
	},
	&cli.StringFlag{
		Name:        "helm-job-image",
		Usage:       "(helm) Default image to use for helm jobs",
		Destination: &ServerConfig.HelmJobImage,
	},
	ServerToken,
	&cli.BoolFlag{Name: "bootstrap", Usage: "(cluster) Bootstrap the first Tandem/rqlite node", EnvVar: version.ProgramUpper + "_BOOTSTRAP", Destination: &ServerConfig.TandemBootstrap},
	&cli.StringFlag{Name: "join", Usage: "(cluster) Join Tandem/rqlite using a reachable Raft address, for example 10.0.0.1:4002", EnvVar: version.ProgramUpper + "_JOIN", Destination: &ServerConfig.TandemJoin},
	&cli.StringFlag{Name: "tandem-node-id", Usage: "(cluster) Unique rqlite member id and lease owner for this node; defaults to the hostname, which is a guess rather than a guarantee", EnvVar: version.ProgramUpper + "_TANDEM_NODE_ID", Destination: &ServerConfig.TandemNodeID},
	&cli.StringSliceFlag{Name: "tandem-raft-peer", Usage: "(cluster) Raft address of a voting member; repeat for every member including this one, for example 10.0.0.1:4002", EnvVar: version.ProgramUpper + "_TANDEM_RAFT_PEER", Value: &ServerConfig.TandemRaftPeers},
	&cli.IntFlag{Name: "tandem-bootstrap-expect", Usage: "(cluster) Number of rqlite voters to wait for before forming a cluster; defaults to the peer count", EnvVar: version.ProgramUpper + "_TANDEM_BOOTSTRAP_EXPECT", Destination: &ServerConfig.TandemBootstrapExpect},
	&cli.StringFlag{Name: "tandem-raft-port", Usage: "(cluster) Raft listener port; several nodes on one host need distinct ports", EnvVar: version.ProgramUpper + "_TANDEM_RAFT_PORT", Destination: &ServerConfig.TandemRaftPort},
	&cli.StringFlag{Name: "tandem-raft-cert", Usage: "(cluster) Certificate for the rqlite Raft listener; defaults to one K8E issues for the advertised Raft address", EnvVar: version.ProgramUpper + "_TANDEM_RAFT_CERT", Destination: &ServerConfig.TandemRaftCert},
	&cli.StringFlag{Name: "tandem-raft-key", Usage: "(cluster) Private key for --tandem-raft-cert", EnvVar: version.ProgramUpper + "_TANDEM_RAFT_KEY", Destination: &ServerConfig.TandemRaftKey},
	&cli.StringFlag{Name: "tandem-raft-ca", Usage: "(cluster) CA that signed the peer certificates; defaults to K8E's etcd peer CA", EnvVar: version.ProgramUpper + "_TANDEM_RAFT_CA", Destination: &ServerConfig.TandemRaftCA},
	&cli.BoolTFlag{Name: "tandem-raft-verify-client", Usage: "(cluster) Require every Raft peer to present a certificate signed by the CA, which is what makes the listener mutually authenticated (default: true)", EnvVar: version.ProgramUpper + "_TANDEM_RAFT_VERIFY_CLIENT", Destination: &ServerConfig.TandemRaftVerifyClient},
	&cli.StringFlag{Name: "tandem-raft-server-name", Usage: "(cluster) Hostname a peer's certificate must carry; lets one certificate serve a cluster whose members are dialled by IP", EnvVar: version.ProgramUpper + "_TANDEM_RAFT_SERVER_NAME", Destination: &ServerConfig.TandemRaftServerName},
	&cli.StringFlag{
		Name:        "token-file",
		Usage:       "(cluster) File containing the token",
		Destination: &ServerConfig.TokenFile,
		EnvVar:      version.ProgramUpper + "_TOKEN_FILE",
	},
	&cli.StringFlag{
		Name:        "agent-token",
		Usage:       "(cluster) Shared secret used to join agents to the cluster, but not servers",
		Destination: &ServerConfig.AgentToken,
		EnvVar:      version.ProgramUpper + "_AGENT_TOKEN",
	},
	&cli.StringFlag{
		Name:        "agent-token-file",
		Usage:       "(cluster) File containing the agent secret",
		Destination: &ServerConfig.AgentTokenFile,
		EnvVar:      version.ProgramUpper + "_AGENT_TOKEN_FILE",
	},
	&cli.StringFlag{
		Name:        "server,s",
		Usage:       "(cluster) Server to connect to, used to join a cluster",
		EnvVar:      version.ProgramUpper + "_URL",
		Destination: &ServerConfig.ServerURL,
	},
	&cli.BoolFlag{
		Name:        "cluster-reset",
		Usage:       "(cluster) Forget all peers and become sole member of a new cluster",
		EnvVar:      version.ProgramUpper + "_CLUSTER_RESET",
		Destination: &ServerConfig.ClusterReset,
	},
	&cli.StringFlag{
		Name:        "cluster-reset-restore-path",
		Usage:       "(db) Path to snapshot file to be restored",
		Destination: &ServerConfig.ClusterResetRestorePath,
	},
	ExtraAPIArgs,
	ExtraEtcdArgs,
	ExtraControllerArgs,
	ExtraSchedulerArgs,
	&cli.StringSliceFlag{
		Name:  "kube-cloud-controller-manager-arg",
		Usage: "(flags) Customized flag for kube-cloud-controller-manager process",
		Value: &ServerConfig.ExtraCloudControllerArgs,
	},
	&cli.StringFlag{
		Name:        "datastore-backend",
		Usage:       "(db) Managed datastore driver to run: etcd (default) or tandem",
		Destination: &ServerConfig.DatastoreBackend,
		EnvVar:      version.ProgramUpper + "_DATASTORE_BACKEND",
	},
	&cli.StringFlag{
		Name:        "datastore-endpoint",
		Usage:       "(db) Specify external etcd cluster endpoint URL",
		Destination: &ServerConfig.DatastoreEndpoint,
		EnvVar:      version.ProgramUpper + "_DATASTORE_ENDPOINT",
	},
	&cli.StringFlag{
		Name:        "datastore-cafile",
		Usage:       "(db) TLS Certificate Authority file used to secure datastore backend communication",
		Destination: &ServerConfig.DatastoreCAFile,
		EnvVar:      version.ProgramUpper + "_DATASTORE_CAFILE",
	},
	&cli.StringFlag{
		Name:        "datastore-certfile",
		Usage:       "(db) TLS certification file used to secure datastore backend communication",
		Destination: &ServerConfig.DatastoreCertFile,
		EnvVar:      version.ProgramUpper + "_DATASTORE_CERTFILE",
	},
	&cli.StringFlag{
		Name:        "datastore-keyfile",
		Usage:       "(db) TLS key file used to secure datastore backend communication",
		Destination: &ServerConfig.DatastoreKeyFile,
		EnvVar:      version.ProgramUpper + "_DATASTORE_KEYFILE",
	},
	&cli.BoolFlag{
		Name:        "etcd-expose-metrics",
		Usage:       "(db) Expose etcd metrics to client interface. (default: false)",
		Destination: &ServerConfig.EtcdExposeMetrics,
	},
	&cli.BoolFlag{
		Name:        "etcd-disable-snapshots",
		Usage:       "(db) Disable automatic etcd snapshots",
		Destination: &ServerConfig.EtcdDisableSnapshots,
	},
	&cli.StringFlag{
		Name:        "etcd-snapshot-name",
		Usage:       "(db) Set the base name of etcd snapshots (default: etcd-snapshot-<unix-timestamp>)",
		Destination: &ServerConfig.EtcdSnapshotName,
		Value:       "etcd-snapshot",
	},
	&cli.StringFlag{
		Name:        "etcd-snapshot-schedule-cron",
		Usage:       "(db) Snapshot interval time in cron spec. eg. every 5 hours '0 */5 * * *'",
		Destination: &ServerConfig.EtcdSnapshotCron,
		Value:       "0 */12 * * *",
	},
	&cli.IntFlag{
		Name:        "etcd-snapshot-retention",
		Usage:       "(db) Number of snapshots to retain",
		Destination: &ServerConfig.EtcdSnapshotRetention,
		Value:       defaultSnapshotRentention,
	},
	&cli.StringFlag{
		Name:        "etcd-snapshot-dir",
		Usage:       "(db) Directory to save db snapshots. (default: ${data-dir}/db/snapshots)",
		Destination: &ServerConfig.EtcdSnapshotDir,
	},
	&cli.BoolFlag{
		Name:        "etcd-snapshot-compress",
		Usage:       "(db) Compress etcd snapshot",
		Destination: &ServerConfig.EtcdSnapshotCompress,
	},
	&cli.BoolFlag{
		Name:        "etcd-s3",
		Usage:       "(db) Enable backup to S3",
		Destination: &ServerConfig.EtcdS3,
	},
	&cli.StringFlag{
		Name:        "etcd-s3-endpoint",
		Usage:       "(db) S3 endpoint url",
		Destination: &ServerConfig.EtcdS3Endpoint,
		Value:       "s3.amazonaws.com",
	},
	&cli.StringFlag{
		Name:        "etcd-s3-endpoint-ca",
		Usage:       "(db) S3 custom CA cert to connect to S3 endpoint",
		Destination: &ServerConfig.EtcdS3EndpointCA,
	},
	&cli.BoolFlag{
		Name:        "etcd-s3-skip-ssl-verify",
		Usage:       "(db) Disables S3 SSL certificate validation",
		Destination: &ServerConfig.EtcdS3SkipSSLVerify,
	},
	&cli.StringFlag{
		Name:        "etcd-s3-access-key",
		Usage:       "(db) S3 access key",
		EnvVar:      "AWS_ACCESS_KEY_ID",
		Destination: &ServerConfig.EtcdS3AccessKey,
	},
	&cli.StringFlag{
		Name:        "etcd-s3-secret-key",
		Usage:       "(db) S3 secret key",
		EnvVar:      "AWS_SECRET_ACCESS_KEY",
		Destination: &ServerConfig.EtcdS3SecretKey,
	},
	&cli.StringFlag{
		Name:        "etcd-s3-bucket",
		Usage:       "(db) S3 bucket name",
		Destination: &ServerConfig.EtcdS3BucketName,
	},
	&cli.StringFlag{
		Name:        "etcd-s3-region",
		Usage:       "(db) S3 region / bucket location (optional)",
		Destination: &ServerConfig.EtcdS3Region,
		Value:       "us-east-1",
	},
	&cli.StringFlag{
		Name:        "etcd-s3-folder",
		Usage:       "(db) S3 folder",
		Destination: &ServerConfig.EtcdS3Folder,
	},
	&cli.StringFlag{
		Name:        "etcd-s3-proxy",
		Usage:       "(db) Proxy server to use when connecting to S3, overriding any proxy-releated environment variables",
		Destination: &ServerConfig.EtcdS3Proxy,
	},
	&cli.StringFlag{
		Name:        "etcd-s3-config-secret",
		Usage:       "(db) Name of secret in the kube-system namespace used to configure S3, if etcd-s3 is enabled and no other etcd-s3 options are set",
		Destination: &ServerConfig.EtcdS3ConfigSecret,
	},
	&cli.BoolFlag{
		Name:        "etcd-s3-insecure",
		Usage:       "(db) Disables S3 over HTTPS",
		Destination: &ServerConfig.EtcdS3Insecure,
	},
	&cli.DurationFlag{
		Name:        "etcd-s3-timeout",
		Usage:       "(db) S3 timeout",
		Destination: &ServerConfig.EtcdS3Timeout,
		Value:       5 * time.Minute,
	},
	&cli.StringFlag{
		Name:        "default-local-storage-path",
		Usage:       "(storage) Default local storage path for local provisioner storage class",
		Destination: &ServerConfig.DefaultLocalStoragePath,
	},
	&cli.StringSliceFlag{
		Name:  "disable",
		Usage: "(components) Do not deploy packaged components and delete any deployed components (valid items: " + DisableItems + ")",
	},
	&cli.BoolFlag{
		Name:        "disable-scheduler",
		Usage:       "(components) Disable Kubernetes default scheduler",
		Destination: &ServerConfig.DisableScheduler,
	},
	&cli.BoolFlag{
		Name:        "disable-cloud-controller",
		Usage:       "(components) Disable " + version.Program + " default cloud controller manager",
		Destination: &ServerConfig.DisableCCM,
	},
	&cli.BoolFlag{
		Name:        "disable-helm-controller",
		Usage:       "(components) Disable Helm controller",
		Destination: &ServerConfig.DisableHelmController,
	},
	&cli.BoolFlag{
		Name:        "disable-cilium",
		Usage:       "(networking) Disable embedded Cilium CNI",
		Destination: &ServerConfig.DisableCilium,
	},
	&cli.BoolFlag{
		Name:        "cilium-dns-proxy",
		Usage:       "(networking) Enable Cilium DNS proxy (L7 FQDN policies). Off by default: the proxy previously broke DNS in gVisor sandbox pods (see KIP-16 M10 / issue #510).",
		Destination: &ServerConfig.CiliumDNSProxyEnabled,
	},
	&cli.BoolFlag{
		Name:        "disable-apiserver",
		Hidden:      true,
		Usage:       "(experimental/components) Disable running api server",
		Destination: &ServerConfig.DisableAPIServer,
	},
	&cli.BoolFlag{
		Name:        "disable-controller-manager",
		Hidden:      true,
		Usage:       "(experimental/components) Disable running kube-controller-manager",
		Destination: &ServerConfig.DisableControllerManager,
	},
	&cli.BoolFlag{
		Name:        "embedded-registry",
		Usage:       "(experimental/components) Enable embedded distributed container registry; requires use of embedded containerd; when enabled agents will also listen on the supervisor port",
		Destination: &ServerConfig.EmbeddedRegistry,
	},
	&cli.BoolFlag{
		Name:        "supervisor-metrics",
		Usage:       "(experimental/components) Enable serving " + version.Program + " internal metrics on the supervisor port; when enabled agents will also listen on the supervisor port",
		Destination: &ServerConfig.SupervisorMetrics,
	},
	NodeNameFlag,
	WithNodeIDFlag,
	NodeLabels,
	NodeTaints,
	ImageCredProvBinDirFlag,
	ImageCredProvConfigFlag,
	DockerFlag,
	CRIEndpointFlag,
	DefaultRuntimeFlag,
	ImageServiceEndpointFlag,
	DisableDefaultRegistryEndpointFlag,
	NonrootDevicesFlag,
	PauseImageFlag,
	SnapshotterFlag,
	PrivateRegistryFlag,
	&cli.StringFlag{
		Name:        "system-default-registry",
		Usage:       "(agent/runtime) Private registry to be used for all system images",
		EnvVar:      version.ProgramUpper + "_SYSTEM_DEFAULT_REGISTRY",
		Destination: &ServerConfig.SystemDefaultRegistry,
	},
	AirgapExtraRegistryFlag,
	NodeIPFlag,
	NodeExternalIPFlag,
	ResolvConfFlag,
	ExtraKubeletArgs,
	ProtectKernelDefaultsFlag,
	&cli.BoolFlag{
		Name:        "secrets-encryption",
		Usage:       "Enable secret encryption at rest",
		Destination: &ServerConfig.EncryptSecrets,
	},
	// Experimental flags
	EnablePProfFlag,
	&cli.BoolFlag{
		Name:        "rootless",
		Usage:       "(experimental) Run rootless",
		Destination: &ServerConfig.Rootless,
	},
	PreferBundledBin,
	SELinuxFlag,
	LBServerPortFlag,
	&cli.BoolFlag{
		Name:        "disable-sandbox-matrix",
		Usage:       "(components) Disable Agentic AI Sandbox Matrix",
		Destination: &ServerConfig.DisableSandboxMatrix,
	},
	&cli.BoolFlag{
		Name:        "disable-e2b",
		Usage:       "(components) Disable the embedded E2B-compatible HTTP server (KIP-18). On by default: sandbox-matrix and e2b-server both embed in k8e-server, exposed via the Cilium Gateway API.",
		Destination: &ServerConfig.DisableE2B,
		EnvVar:      "K8E_DISABLE_E2B",
	},
	&cli.StringFlag{
		Name:        "e2b-listen",
		Usage:       "(sandbox) E2B HTTP listen address (0.0.0.0 so the cluster's headless e2b-server Service/Endpoints can reach it; the Cilium Gateway API is the only external door)",
		Value:       "0.0.0.0:3676",
		Destination: &ServerConfig.E2BListen,
		EnvVar:      "K8E_E2B_LISTEN",
	},
	&cli.StringFlag{
		Name:        "e2b-apikey",
		Usage:       "(sandbox) API key for the embedded E2B-compatible server (KIP-18). Official e2b SDKs require \"e2b_\" + hex (client-side validateApiKey); configure the bare hex token (or omit this flag and let the server load keys from the sandbox-apikeys Secret created by `k8e sandbox-apikey create`). Pass the JSON e2b_key field to the SDK. K8E_E2B_APIKEY, K8E_SANDBOX_APIKEY",
		Destination: &ServerConfig.E2BAPIKey,
		EnvVar:      "K8E_E2B_APIKEY,K8E_SANDBOX_APIKEY",
	},
	&cli.BoolFlag{
		Name:        "sandbox-disable-local-auth",
		Usage:       "(sandbox) Require full mTLS (a client certificate) from EVERY gRPC gateway peer, including loopback. By default the gateway trusts loopback peers with no client certificate (LocalAuth), which is what the embedded e2b server and a local k8e-sandbox-cli dial with. With this flag set, those callers must present a certificate signed by the sandbox CA: the embedded e2b client mints one from the sandbox CA at startup, but a local k8e-sandbox-cli (no client cert) will be REJECTED until it authenticates with an API key (remote mode) — do not set this flag on a node where the CLI is used in local mode. K8E_SANDBOX_DISABLE_LOCAL_AUTH",
		Destination: &ServerConfig.SandboxDisableLocalAuth,
		EnvVar:      "K8E_SANDBOX_DISABLE_LOCAL_AUTH",
	},
	&cli.StringFlag{
		Name:        "sandbox-default-runtime",
		Usage:       "(sandbox) Default runtimeClass for sandbox pods (gvisor, kata, firecracker)",
		Value:       "gvisor",
		Destination: &ServerConfig.SandboxDefaultRuntime,
		EnvVar:      "K8E_SANDBOX_DEFAULT_RUNTIME",
	},
	&cli.StringFlag{
		Name:        "sandbox-default-image",
		Usage:       "(sandbox) Default container image for sandbox pods",
		Value:       "ghcr.io/xiaods/k8e-sandbox:latest",
		Destination: &ServerConfig.SandboxDefaultImage,
		EnvVar:      "K8E_SANDBOX_DEFAULT_IMAGE",
	},
	&cli.StringFlag{
		Name:        "sandbox-default-cpu",
		Usage:       "(sandbox) Default CPU limit for sandbox pods",
		Value:       "500m",
		Destination: &ServerConfig.SandboxDefaultCPU,
		EnvVar:      "K8E_SANDBOX_DEFAULT_CPU",
	},
	&cli.StringFlag{
		Name:        "sandbox-default-memory",
		Usage:       "(sandbox) Default memory limit for sandbox pods",
		Value:       "512Mi",
		Destination: &ServerConfig.SandboxDefaultMemory,
		EnvVar:      "K8E_SANDBOX_DEFAULT_MEMORY",
	},
	&cli.IntFlag{
		Name:        "sandbox-grpc-port",
		Usage:       "(sandbox) gRPC gateway listen port",
		Value:       50051,
		Destination: &ServerConfig.SandboxGRPCPort,
		EnvVar:      "K8E_SANDBOX_GRPC_PORT",
	},
	&cli.StringSliceFlag{
		Name:   "sandbox-runtimes",
		Usage:  "(sandbox) Runtime classes templates may pin and sessions may use (repeatable; default gvisor,kata,firecracker)",
		Value:  &ServerConfig.SandboxRuntimes,
		EnvVar: "K8E_SANDBOX_RUNTIMES",
	},
	&cli.StringFlag{
		Name:        "sandbox-namespace",
		Usage:       "(sandbox) Kubernetes namespace for sandbox workloads",
		Value:       config.DefaultSandboxNamespace,
		Destination: &ServerConfig.SandboxNamespace,
		EnvVar:      "K8E_SANDBOX_NAMESPACE",
	},
	&cli.StringFlag{
		Name:        "sandbox-advertise-hostname",
		Usage:       "(sandbox) External DNS name or IP remote clients use to reach the sandbox gRPC gateway (added to the server cert SANs). Required in AWS/remote setups where the host's interfaces only carry private IPs — set it to the public domain or EIP, e.g. sandbox.example.com or 203.0.113.10. Must be a bare DNS name or IP: no scheme, port, path, or whitespace. K8E_SANDBOX_ADVERTISED_HOSTNAME",
		Destination: &ServerConfig.SandboxAdvertiseHostname,
		EnvVar:      "K8E_SANDBOX_ADVERTISED_HOSTNAME",
	},
	&cli.BoolFlag{
		Name:        "skip-sandbox-endpointslice-controller",
		Usage:       "(sandbox) Disable the leader-gated sandbox-grpc-gateway EndpointSlice reconciler (KIP-30 M3.1). The reconciler owns the slice and writes one endpoint per server node's routable addresses, replacing the staged single-address slice. Set this when you manage the object externally (MetalLB-style VIP fronting, cloud LB membership). K8E_SKIP_ENDPOINTSLICE_CONTROLLER",
		Destination: &ServerConfig.SkipEndpointSlice,
		EnvVar:      "K8E_SKIP_ENDPOINTSLICE_CONTROLLER",
	},
	&cli.BoolFlag{
		Name:        "skip-sandbox-tls-mirror",
		Usage:       "(sandbox) Disable the leader-gated mirror of the sandbox server cert pair into the sandbox-e2b Secret (KIP-30 M3.2). The loop only takes over when the Secret is absent or already carries its label/field manager — set this when you manage that Secret externally (cert-manager, purchased cert, operator file). K8E_SKIP_SANDBOX_TLS_MIRROR",
		Destination: &ServerConfig.SkipTLSMirror,
		EnvVar:      "K8E_SKIP_SANDBOX_TLS_MIRROR",
	},
	&cli.BoolFlag{
		Name:        "skip-node-runtime-labels",
		Usage:       "(sandbox) Disable the leader-gated mirror of the sandbox.k8e.io/runtime-classes node annotation to sandbox.k8e.io/runtime-class-<class> node labels (KIP-30 M3.3). Set this when node labels are managed externally. K8E_SKIP_NODE_RUNTIME_LABELS",
		Destination: &ServerConfig.SkipNodeRuntimeLabels,
		EnvVar:      "K8E_SKIP_NODE_RUNTIME_LABELS",
	},
	&cli.StringFlag{
		Name:        "sandbox-expose-base-url",
		Usage:       "(sandbox) Public base URL (scheme://host[:port]) prefixed to KIP-24 exposed-service URLs: http://<base>/k8e/expose/<session>/<port>/. Defaults to http://<sandbox-advertise-hostname> then http://localhost. For NodePort-only gateways set it to the reachable entry, e.g. http://ec2-...compute.amazonaws.com:31422. K8E_SANDBOX_EXPOSE_BASE_URL",
		Destination: &ServerConfig.SandboxExposeBaseURL,
		EnvVar:      "K8E_SANDBOX_EXPOSE_BASE_URL",
	},

	// Hidden/Deprecated flags below

	&cli.BoolFlag{
		Name:        "disable-agent",
		Usage:       "Do not run a local agent and register a local kubelet",
		Hidden:      true,
		Destination: &ServerConfig.DisableAgent,
	},
	&cli.StringSliceFlag{
		Hidden: true,
		Name:   "kube-controller-arg",
		Usage:  "(flags) Customized flag for kube-controller-manager process",
		Value:  &ServerConfig.ExtraControllerArgs,
	},
	&cli.StringSliceFlag{
		Hidden: true,
		Name:   "kube-cloud-controller-arg",
		Usage:  "(flags) Customized flag for kube-cloud-controller-manager process",
		Value:  &ServerConfig.ExtraCloudControllerArgs,
	},
}

func NewServerCommand(action func(*cli.Context) error) cli.Command {
	return cli.Command{
		Name:      "server",
		Usage:     "Run management server",
		UsageText: appName + " server [OPTIONS]",
		Action:    action,
		Flags:     ServerFlags,
	}
}
