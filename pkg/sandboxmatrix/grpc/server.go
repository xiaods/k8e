// Package grpc implements the SandboxService gRPC gateway.
package grpc

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/sirupsen/logrus"
	"github.com/xiaods/k8e/pkg/sandbox/apikey"
	"github.com/xiaods/k8e/pkg/sandboxlayer"
	sandboxv1 "github.com/xiaods/k8e/pkg/sandboxmatrix/api/v1alpha1"
	pb "github.com/xiaods/k8e/pkg/sandboxmatrix/grpc/pb/sandbox/v1"
	"github.com/xiaods/k8e/pkg/sandboxmatrix/ratelimit"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials"
	"google.golang.org/grpc/metadata"
	"google.golang.org/grpc/peer"
	"google.golang.org/grpc/status"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/client-go/dynamic"
	"k8s.io/client-go/kubernetes"
)

const apiKeySecretName = "sandbox-apikeys"

const sandboxdPort = 2024

// SandboxdPort is exported for use by the controller.
const SandboxdPort = sandboxdPort

// sandboxdClient is a dedicated HTTP client for sandboxd calls with a base timeout.
var sandboxdClient = &http.Client{Timeout: 5 * time.Minute}

// sandboxdURL builds a sandboxd HTTP URL for the given pod IP and path.
func sandboxdURL(podIP, path string) string {
	return fmt.Sprintf("http://%s:%d%s", podIP, sandboxdPort, path)
}

// sandboxdPost sends a JSON POST request to sandboxd and returns the response.
func sandboxdPost(ctx context.Context, podIP, path string, body interface{}) (*http.Response, error) {
	data, _ := json.Marshal(body)
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, sandboxdURL(podIP, path), bytes.NewReader(data))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	return sandboxdClient.Do(req)
}

// sandboxdGet sends a GET request to sandboxd and returns the response.
func sandboxdGet(ctx context.Context, podIP, path string) (*http.Response, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, sandboxdURL(podIP, path), http.NoBody)
	if err != nil {
		return nil, err
	}
	return sandboxdClient.Do(req)
}

// decodeSandboxdResponse decodes a sandboxd JSON body into v.
//
// The decode error is returned, never swallowed. A zero-valued v is
// indistinguishable from a sandboxd response that genuinely carried no
// data, so swallowing the error turned a malformed body into a silent
// "the command produced no output". That is exactly what happened when
// sandboxd emitted a raw ESC (0x1B) inside a JSON string — a strict JSON
// parser rejects it, and the run's real bytes were dropped on the floor.
func decodeSandboxdResponse(r io.Reader, v any) error {
	if err := json.NewDecoder(r).Decode(v); err != nil {
		return fmt.Errorf("decode sandboxd response: %w", err)
	}
	return nil
}

// pipPkgNameRe validates Python package names per PEP 508.
var pipPkgNameRe = regexp.MustCompile(`^[a-zA-Z0-9]([a-zA-Z0-9._-]*[a-zA-Z0-9])?$`)

// pipSpecRe is the strict allowlist for one pip requirement specifier: a name,
// optional extras and optional version specifier(s). It excludes whitespace and
// every shell metacharacter except the version-comparison characters, which are
// neutralised by shellSingleQuote before the command is built.
var pipSpecRe = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._+\-!~<>=*,\[\]]*$`)

// sanitizePipPackage validates a pip package specifier against shell injection.
// Accepts bare names, version constraints (requests>=2.28), extras
// (pkg[extra]) and comma-separated specifiers (pkg>=1,<2).
func sanitizePipPackage(raw string) (string, error) {
	if !pipSpecRe.MatchString(raw) {
		return "", fmt.Errorf("invalid package specifier: %q", raw)
	}
	// Validate the base name before any extras/version specifier.
	name := raw
	if idx := strings.IndexAny(name, "[<>=!~"); idx >= 0 {
		name = name[:idx]
	}
	if !pipPkgNameRe.MatchString(name) {
		return "", fmt.Errorf("invalid package name: %q", raw)
	}
	return raw, nil
}

// shellSingleQuote wraps s in single quotes for /bin/sh. The pip specifier
// allowlist excludes single quotes, so no escaping is needed, but the helper
// keeps the quoting correct if the allowlist is ever widened.
func shellSingleQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}

// ServerConfig holds the configuration for a sandbox gRPC Server.
type ServerConfig struct {
	K8s kubernetes.Interface
	Dyn dynamic.Interface
	// Namespace is the Kubernetes namespace the gateway reads and writes
	// sandbox resources in (sessions, pods, secrets, SandboxMatrix CRs).
	// Threaded from SandboxConfig.Namespace (--sandbox-namespace); empty
	// falls back to DefaultNamespace.
	Namespace      string
	CACertFile     string
	CAKeyFile      string
	ServerCertFile string
	ServerKeyFile  string
	GRPCPort       int
	LocalAuth      bool // allow loopback connections without client cert
	// LayerStoreDir, when set, enables the server-side content-addressed
	// snapshot layer registry (KIP-16 M2 / issue #511).
	LayerStoreDir string
	// FQDNEnabled enables Cilium toFQDNs egress for sessions with allowedHosts
	// (requires Cilium DNS proxy; KIP-16 M10 / issue #510).
	FQDNEnabled bool
	// AdvertiseHostname is the external DNS name (or IP) remote clients use to reach
	// the gateway; it is added to the server cert SANs so mTLS handshakes against
	// that name succeed. In AWS it is typically a public domain/EIP name, distinct
	// from the private interface IPs (which are also SANs for pod-side dialing).
	AdvertiseHostname string
	// ExposeBaseURL is the public base URL (scheme://host[:port]) for KIP-24
	// exposed-service URLs. Unset → http://<advertise-hostname> →
	// http://<advertise-ip> → http://localhost.
	ExposeBaseURL string
	// AdvertiseIP is the routable host private IP resolved at server start
	// (same value the Cilium Gateway pins as its LoadBalancer address). Used
	// as the default host for exposed-service URLs so `k8e sandbox expose`
	// returns a working URL one-click, with no flags.
	AdvertiseIP string
	// DefaultImage is the sandbox image cold-started session pods run
	// (--sandbox-default-image). KIP-31 P0 unifies the session path with the
	// warm-pool path, which already honored this setting; a resolved template
	// image overrides it (M0).
	DefaultImage string
	// AllowedRuntimes is the runtime-class allowlist templates may pin
	// (KIP-31). Empty means the built-in default set (gvisor, kata,
	// firecracker).
	AllowedRuntimes []string
	// HTTPListen is the address the gateway's HTTP listener binds (the KIP-24
	// expose reverse proxy + /health). Empty disables the listener.
	HTTPListen string
}

// Server implements the SandboxService gRPC interface.
type Server struct {
	pb.UnimplementedSandboxServiceServer
	k8s                   kubernetes.Interface
	dyn                   dynamic.Interface
	orch                  *Orchestrator
	namespace             string
	lisAddr               string
	caCertFile            string
	caKeyFile             string
	serverCertFile        string
	serverKeyFile         string
	advertiseHostname     string
	advertiseIP           string
	exposeBaseURLOverride string
	caCert                *x509.Certificate
	caKey                 *ecdsa.PrivateKey
	// apiKeysMu guards apiKeys + apiKeyByToken against concurrent Login reads
	// while reloadConfigLoop swaps the maps every 30s.
	apiKeysMu     sync.RWMutex
	apiKeys       map[string]string // name → key
	apiKeyByToken map[string]string // key → name (O(1) Login lookup)
	// apiKeyTenants maps an API key name to the tenant it is bound to. A key
	// with a tenant may only create and reach sessions in that tenant; keys
	// without one keep full access (single-tenant installs). Guarded by
	// apiKeysMu, like apiKeys.
	apiKeyTenants map[string]string
	issuedStore   *issuedCertStore
	revocList     *RevocationList
	localAuth     bool
	rateLimiter   *ratelimit.Limiter
	layerStore    *sandboxlayer.Store
	// terminal registry (KIP-19): branded terminal_id → sandboxd terminal.
	terminalsMu sync.RWMutex
	terminals   map[string]terminalEntry
	terminalSeq uint64
	// podIPCache short-circuits the CRD Get + Pod List that every file/exec
	// RPC used to pay per call (3+ API round-trips before any sandboxd work).
	// Short TTL keeps staleness bounded; Destroy/Pause/Resume invalidate
	// eagerly.
	podIPMu    sync.Mutex
	podIPCache map[string]podIPCacheEntry
	// httpListen is the KIP-24 expose reverse proxy HTTP address (see
	// ServerConfig.HTTPListen). Empty disables the listener.
	httpListen string
}

type podIPCacheEntry struct {
	ip        string
	expiresAt time.Time
	// tenant is the session's tenant at cache time. The cache is keyed by
	// session ID only, so the entry carries the tenant to keep a cached pod IP
	// from being served to a caller that cannot see the session (KIP-30).
	tenant string
}

// podIPTTL bounds how stale a cached pod IP may be. Short enough that a
// recycled pod IP is never used for long; long enough that the hot file/exec
// path skips the API server almost always.
const podIPTTL = 2 * time.Second

// sandboxNamespace returns the sandbox namespace, defaulting to
// DefaultNamespace when the Server was built without an explicit one (e.g.
// direct struct construction). Keeps every gateway read path consistent with
// --sandbox-namespace even when NewServer's defaulting is bypassed.
func (s *Server) sandboxNamespace() string {
	if s.namespace == "" {
		return DefaultNamespace
	}
	return s.namespace
}

func NewServer(cfg ServerConfig) *Server {
	port := cfg.GRPCPort
	if port == 0 {
		port = 50051
	}
	namespace := cfg.Namespace
	if namespace == "" {
		namespace = DefaultNamespace
	}
	s := &Server{
		k8s:                   cfg.K8s,
		dyn:                   cfg.Dyn,
		namespace:             namespace,
		lisAddr:               fmt.Sprintf("0.0.0.0:%d", port),
		caCertFile:            cfg.CACertFile,
		caKeyFile:             cfg.CAKeyFile,
		serverCertFile:        cfg.ServerCertFile,
		serverKeyFile:         cfg.ServerKeyFile,
		advertiseHostname:     cfg.AdvertiseHostname,
		advertiseIP:           cfg.AdvertiseIP,
		exposeBaseURLOverride: cfg.ExposeBaseURL,
		localAuth:             cfg.LocalAuth,
		httpListen:            cfg.HTTPListen,
		rateLimiter:           ratelimit.NewLimiter(ratelimit.DefaultRateConfig()),
		terminals:             make(map[string]terminalEntry),
		podIPCache:            make(map[string]podIPCacheEntry),
	}
	s.orch = NewOrchestrator(cfg.K8s, cfg.Dyn, namespace)
	if cfg.DefaultImage != "" {
		s.orch.SetDefaultImage(cfg.DefaultImage)
	}
	s.orch.SetAllowedRuntimes(cfg.AllowedRuntimes)
	if cfg.FQDNEnabled {
		s.orch.SetFQDNEGressEnabled(true)
	}
	if cfg.ExposeBaseURL != "" {
		s.orch.exposeURLBase = strings.TrimSuffix(cfg.ExposeBaseURL, "/")
	} else if cfg.AdvertiseHostname != "" {
		s.orch.exposeURLBase = "http://" + cfg.AdvertiseHostname
	} else if cfg.AdvertiseIP != "" {
		s.orch.exposeURLBase = "http://" + cfg.AdvertiseIP
	}
	// KIP-24: restore exposures persisted on session annotations so gateway
	// restarts do not silently drop agent-published URLs.
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		s.orch.RestoreExposedRegistry(ctx, s.sandboxNamespace())
	}()
	RegisterSandboxMetrics(s.orch)
	if cfg.LayerStoreDir != "" {
		if ls, err := sandboxlayer.New(cfg.LayerStoreDir); err == nil {
			s.layerStore = ls
		}
	}
	return s
}

// loadAPIKeys reads API keys from the sandbox-apikeys Secret.
// Supports legacy flat map and KIP-17 v2 records with TTL; expired keys are dropped.
func (s *Server) loadAPIKeys(ctx context.Context) {
	secret, err := s.k8s.CoreV1().Secrets(s.sandboxNamespace()).Get(ctx, apiKeySecretName, metav1.GetOptions{})
	if err != nil {
		if apierrors.IsNotFound(err) {
			// The Secret is gone: every previously issued client certificate
			// must stop working, so reconcile revocations against an empty set.
			logrus.Warnf("sandbox gRPC: api-key secret %q not found; revoking all issued client certificates", apiKeySecretName)
			s.revokeRemovedKeys(nil)
			s.replaceAPIKeysAndTenants(nil, nil)
			return
		}
		// Transient read failure: keep the last known key set. Revoking on a
		// hiccup would lock every client out, and dropping the keys would
		// reject every remote Login until the Secret is readable again.
		logrus.Warnf("sandbox gRPC: api-key secret unreadable; keeping the last known key set: %v", err)
		return
	}
	data, ok := secret.Data["keys.json"]
	if !ok {
		s.revokeRemovedKeys(nil)
		s.replaceAPIKeysAndTenants(nil, nil)
		return
	}
	records, err := apikey.Parse(data)
	if err != nil {
		logrus.Warnf("sandbox gRPC: api-key secret corrupted: %v", err)
		return
	}
	store := apikey.ActiveSecrets(records, time.Now())
	// Keep the tenant binding for every active key, so the gateway can enforce
	// tenant isolation per request without re-reading the Secret.
	tenants := make(map[string]string)
	for name := range store {
		if rec, ok := records[name]; ok {
			if tenant := strings.TrimSpace(rec.Tenant); tenant != "" {
				tenants[name] = tenant
			}
		}
	}
	s.revokeRemovedKeys(store)
	s.replaceAPIKeysAndTenants(store, tenants)
	logrus.Infof("sandbox gRPC: loaded %d active API key(s) (%d total in secret)", len(store), len(records))
}

// revokeRemovedKeys revokes the client certificates of every issued key name
// that is not in the active set. It runs on every successful load — not only
// when the previous in-memory snapshot is known — so a key deleted while the
// gateway was down is revoked on the next load after restart, and the
// revocation is persisted so it survives future restarts.
func (s *Server) revokeRemovedKeys(active map[string]string) {
	if s.revocList == nil || s.issuedStore == nil {
		return
	}
	for _, name := range s.issuedStore.KeyNames() {
		if _, ok := active[name]; ok {
			continue
		}
		s.revocList.RevokeByKeyName(s.issuedStore, name)
		logrus.Infof("sandbox gRPC: revoked certificates for inactive API key %q", name)
	}
}

// replaceAPIKeys swaps the name→key map and rebuilds the O(1) reverse index under write lock.
func (s *Server) replaceAPIKeys(store map[string]string) {
	s.replaceAPIKeysAndTenants(store, nil)
}

// replaceAPIKeysAndTenants swaps the name→key map, the key→name reverse index,
// and the name→tenant binding under a single write lock, so a request can
// never observe new keys paired with stale tenants.
func (s *Server) replaceAPIKeysAndTenants(store, tenants map[string]string) {
	var byToken map[string]string
	if store != nil {
		byToken = make(map[string]string, len(store))
		for name, key := range store {
			byToken[key] = name
		}
	}
	s.apiKeysMu.Lock()
	s.apiKeys = store
	s.apiKeyByToken = byToken
	s.apiKeyTenants = tenants
	s.apiKeysMu.Unlock()
}

// lookupAPIKeyName resolves an API key token to its name in O(1).
func (s *Server) lookupAPIKeyName(token string) string {
	s.apiKeysMu.RLock()
	defer s.apiKeysMu.RUnlock()
	if s.apiKeyByToken == nil {
		return ""
	}
	return s.apiKeyByToken[token]
}

// reloadConfigLoop periodically reloads API keys and rate limits from the SandboxMatrix CRD.
func (s *Server) reloadConfigLoop(ctx context.Context) {
	// Immediate cleanup goroutine for stale rate limit tenants
	go func() {
		reapTicker := time.NewTicker(5 * time.Minute)
		defer reapTicker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-reapTicker.C:
				s.rateLimiter.ReapStale(10 * time.Minute)
			}
		}
	}()

	ticker := time.NewTicker(30 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			s.loadAPIKeys(ctx)
			s.reloadRateLimits(ctx)
		}
	}
}

// reloadRateLimits reads rate limit config from the SandboxMatrix CRD and applies it.
func (s *Server) reloadRateLimits(ctx context.Context) {
	matrixGVR := schema.GroupVersionResource{Group: "k8e.sh", Version: "v1alpha1", Resource: "sandboxmatrices"}
	matrices, err := s.dyn.Resource(matrixGVR).Namespace(s.sandboxNamespace()).List(ctx, metav1.ListOptions{})
	if err != nil || len(matrices.Items) == 0 {
		return
	}
	obj := matrices.Items[0].Object
	var spec sandboxv1.RateLimitSpec
	if raw, found, _ := unstructured.NestedFieldNoCopy(obj, "spec", "rateLimits"); found {
		if data, err := json.Marshal(raw); err == nil {
			json.Unmarshal(data, &spec)
		}
	}
	s.rateLimiter.ReloadConfig(&spec)
}

// Start registers the gRPC server and begins listening on lisAddr (default 0.0.0.0:50051).
func (s *Server) Start(ctx context.Context) error {
	// Check port availability before binding to give a clear error
	testConn, err := net.DialTimeout("tcp", s.lisAddr, 100*time.Millisecond)
	if err == nil {
		testConn.Close()
		return fmt.Errorf("grpc port %s is already in use — another gateway may be running", s.lisAddr)
	}

	lis, err := net.Listen("tcp", s.lisAddr)
	if err != nil {
		return fmt.Errorf("grpc listen: %w", err)
	}

	// Initialize the issued-cert ledger and revocation list BEFORE the first
	// API-key load: loadAPIKeys reconciles revocations against the active key
	// set and needs both stores (including on the first load after a restart,
	// so a key deleted while the gateway was down is revoked).
	if s.caCertFile != "" {
		tlsDir := filepath.Dir(s.caCertFile)
		s.issuedStore = newIssuedCertStore(filepath.Join(tlsDir, "sandbox-issued.json"))
		s.revocList = newRevocationList(filepath.Join(tlsDir, "sandbox-revoked.json"))
	}

	// Load API keys from Secret for remote client authentication
	s.loadAPIKeys(ctx)
	// Reload API keys and rate limits every 30s
	go s.reloadConfigLoop(ctx)
	// Clean up expired pending approvals from disconnected clients
	go s.orch.StartApprovalGC(ctx)
	// Rebuild background run registry from existing Session CRDs
	go s.orch.RebuildRunRegistry(ctx, s.sandboxNamespace())

	// Initialize sandbox CA and server certificate
	caKey, caCert, err := ensureCA(s.caCertFile, s.caKeyFile)
	if err != nil {
		return fmt.Errorf("sandbox CA: %w", err)
	}
	s.caKey = caKey
	s.caCert = caCert

	if err := ensureServerCert(s.caKey, s.caCert, s.serverCertFile, s.serverKeyFile, s.advertiseHostname); err != nil {
		return fmt.Errorf("sandbox server cert: %w", err)
	}

	serverTLS, err := tls.LoadX509KeyPair(s.serverCertFile, s.serverKeyFile)
	if err != nil {
		return fmt.Errorf("load server cert: %w", err)
	}

	creds, err := buildMTLSCreds(s.caCert, serverTLS)
	if err != nil {
		return fmt.Errorf("grpc mTLS credentials: %w", err)
	}

	opts := []grpc.ServerOption{
		grpc.Creds(creds),
		// Raise the gRPC message size limits from the 4MiB default: snapshot
		// restore / file payloads routinely exceed it (see KIP-16 M7).
		grpc.MaxRecvMsgSize(64 * 1024 * 1024),
		grpc.MaxSendMsgSize(64 * 1024 * 1024),
		grpc.ChainUnaryInterceptor(s.rateLimiter.UnaryInterceptor, s.mTLSAuthInterceptor),
		grpc.ChainStreamInterceptor(s.rateLimiter.StreamInterceptor, s.mTLSStreamInterceptor),
	}
	gs := grpc.NewServer(opts...)
	pb.RegisterSandboxServiceServer(gs, s)
	logrus.Infof("sandbox gRPC gateway listening on %s", s.lisAddr)
	// KIP-24: the expose reverse proxy rides its own HTTP listener in the
	// same host process (Gateway API HTTPRoute :80/:443 → :3676).
	go s.serveExposeHTTP(ctx)
	go func() {
		<-ctx.Done()
		gs.GracefulStop()
	}()
	return gs.Serve(lis)
}

func (s *Server) CreateSession(ctx context.Context, req *pb.CreateSessionRequest) (*pb.CreateSessionResponse, error) {
	if err := validateSessionEnv(req.Env); err != nil {
		return nil, status.Errorf(codes.InvalidArgument, "env: %v", err)
	}
	if err := validateSecretRefs(req.SecretRefs); err != nil {
		return nil, status.Errorf(codes.InvalidArgument, "secret_refs: %v", err)
	}
	if err := s.orch.CheckCapacity(ctx); err != nil {
		return nil, err
	}
	session, err := s.orch.CreateSession(ctx, req)
	if err != nil {
		// The orchestrator classifies its failures (NotFound for an unknown
		// template, InvalidArgument, PermissionDenied, ...). Pass those
		// through — clients rely on the specific codes (a resolver NotFound must
		// surface as an error, not a generic 500) — and wrap only unclassified
		// errors as Internal.
		if status.Code(err) != codes.Unknown {
			return nil, err
		}
		return nil, status.Errorf(codes.Internal, "create session: %v", err)
	}
	return &pb.CreateSessionResponse{SessionId: session.Name, PodIp: session.Status.PodIP}, nil
}

func (s *Server) GetSession(ctx context.Context, req *pb.GetSessionRequest) (*pb.GetSessionResponse, error) {
	if req.SessionId == "" {
		return nil, status.Error(codes.InvalidArgument, "session_id required")
	}
	sess, err := s.orch.getSession(ctx, req.SessionId)
	if err != nil {
		return nil, status.Errorf(codes.NotFound, "session %s not found", req.SessionId)
	}
	// KIP-24 expose chain: the HTTP expose proxy reads the pod IP from
	// GetSession (no fallback like the gateway's own getPodIP). CreateSession
	// stamps Status.PodIP from the pod object at creation time, which is
	// usually BEFORE the pod is assigned an IP — so the field can stay empty
	// forever and every exposed URL 503s with "session has no pod IP yet".
	// Backfill it from the live pod list (and persist it) when empty.
	if sess.Status.PodIP == "" {
		if pods, perr := s.k8s.CoreV1().Pods(s.sandboxNamespace()).List(ctx, metav1.ListOptions{
			LabelSelector: labelSessionID + "=" + req.SessionId,
		}); perr == nil {
			for i := range pods.Items {
				if pods.Items[i].Status.PodIP != "" {
					sess.Status.PodIP = pods.Items[i].Status.PodIP
					s.cachePodIP(req.SessionId, sess.Status.PodIP, sess.Spec.TenantID)
					s.orch.updateSessionStatus(ctx, sess)
					break
				}
			}
		}
	}
	return sessionToProtoView(sess, s.orch.countBackgroundRuns(req.SessionId)), nil
}

func (s *Server) ListSessions(ctx context.Context, req *pb.ListSessionsRequest) (*pb.ListSessionsResponse, error) {
	phase := req.Phase
	if phase == "" {
		phase = string(sandboxv1.SandboxPhaseActive)
	}
	sessions, err := s.orch.listSessions(ctx, s.sandboxNamespace(), phase)
	if err != nil {
		return nil, status.Errorf(codes.Internal, "list sessions: %v", err)
	}
	out := make([]*pb.GetSessionResponse, 0, len(sessions))
	for _, sess := range sessions {
		out = append(out, sessionToProtoView(sess, s.orch.countBackgroundRuns(sess.Name)))
	}
	return &pb.ListSessionsResponse{Sessions: out}, nil
}

func (s *Server) DestroySession(ctx context.Context, req *pb.DestroySessionRequest) (*pb.DestroySessionResponse, error) {
	if err := s.orch.DestroySession(ctx, req.SessionId); err != nil {
		return nil, status.Errorf(codes.Internal, "destroy session: %v", err)
	}
	s.invalidatePodIP(req.SessionId)
	return &pb.DestroySessionResponse{Ok: true}, nil
}

// PauseSession releases the sandbox pod (CPU/memory) keeping the workspace
// PVC and session CRD (pause keeps the session resumable).
func (s *Server) PauseSession(ctx context.Context, req *pb.PauseSessionRequest) (*pb.PauseSessionResponse, error) {
	if req.SessionId == "" {
		return nil, status.Error(codes.InvalidArgument, "session_id required")
	}
	if err := s.orch.PauseSession(ctx, req.SessionId); err != nil {
		return nil, err
	}
	s.invalidatePodIP(req.SessionId)
	return &pb.PauseSessionResponse{Ok: true}, nil
}

// ResumeSession re-creates a paused sandbox's pod with its workspace PVC.
func (s *Server) ResumeSession(ctx context.Context, req *pb.ResumeSessionRequest) (*pb.ResumeSessionResponse, error) {
	if req.SessionId == "" {
		return nil, status.Error(codes.InvalidArgument, "session_id required")
	}
	if _, err := s.orch.ResumeSession(ctx, req.SessionId); err != nil {
		return nil, err
	}
	s.invalidatePodIP(req.SessionId)
	return &pb.ResumeSessionResponse{Ok: true}, nil
}

func (s *Server) Exec(ctx context.Context, req *pb.ExecRequest) (*pb.ExecResponse, error) {
	if req.Background {
		return s.execBackground(ctx, req)
	}
	return s.execForeground(ctx, req)
}

// execBackground submits an async run and returns immediately with the run_id.
func (s *Server) execBackground(ctx context.Context, req *pb.ExecRequest) (*pb.ExecResponse, error) {
	env, envErr := s.resolveSessionEnv(ctx, req.SessionId)
	if envErr != nil {
		return nil, envErr
	}
	runID, err := s.orch.ExecBackground(ctx, req.SessionId, req.Command, req.Timeout, req.Workdir, env)
	if err != nil {
		return nil, status.Errorf(codes.Internal, "background submit: %v", err)
	}
	return &pb.ExecResponse{
		RunId: runID, Status: execStatusStarted, SessionId: req.SessionId, Language: req.Language,
	}, nil
}

// execForeground runs a command synchronously via the session's sandboxd.
func (s *Server) execForeground(ctx context.Context, req *pb.ExecRequest) (*pb.ExecResponse, error) {
	// Fetch the session ONCE and derive both the pod IP and the env from it —
	// the old path did a CRD Get in getPodIP and ANOTHER in resolveSessionEnv
	// (plus a Pod List), i.e. 3 API round-trips before any sandboxd work.
	sess, sessErr := s.orch.getSession(ctx, req.SessionId)
	if sessErr != nil {
		return nil, status.Errorf(codes.NotFound, "session %s not found", req.SessionId)
	}
	var err error
	podIP := sess.Status.PodIP
	if podIP == "" {
		// Session exists but the pod is not scheduled yet — poll as before.
		podIP, err = s.pollForPodIP(ctx, req.SessionId)
		if err != nil {
			return nil, err
		}
	}
	s.cachePodIP(req.SessionId, podIP, sess.Spec.TenantID)
	timeout := req.Timeout
	if timeout == 0 {
		timeout = 30
	}
	workdir := req.Workdir
	if workdir == "" {
		workdir = "/workspace"
	}

	env, envErr := s.resolveSessionEnvFromSession(ctx, sess)
	if envErr != nil {
		return nil, envErr
	}
	// Per-call env wins over the session's own env for the keys it names.
	env = mergeExecEnv(env, req.Env)
	body := sandboxdExecBody(req.SessionId, req.Command, timeout, workdir, env)
	start := time.Now()
	httpCtx, cancel := context.WithTimeout(ctx, time.Duration(timeout+5)*time.Second)
	defer cancel()

	resp, err := sandboxdPost(httpCtx, podIP, "/exec", body)
	elapsed := time.Since(start).Milliseconds()
	if err != nil {
		return nil, status.Errorf(codes.Unavailable, "sandboxd exec: %v", err)
	}
	defer resp.Body.Close()

	var result struct {
		Stdout     string `json:"stdout"`
		Stderr     string `json:"stderr"`
		ExitCode   int32  `json:"exit_code"`
		DurationMs int64  `json:"duration_ms"`
		Truncated  bool   `json:"truncated"`
		TimedOut   bool   `json:"timed_out"`
	}
	// A decode failure must not be swallowed: an empty result would be
	// reported to the caller as "the command produced no output", which is
	// indistinguishable from a command that genuinely printed nothing.
	if derr := decodeSandboxdResponse(resp.Body, &result); derr != nil {
		return nil, status.Errorf(codes.Internal, "sandboxd exec: %v", derr)
	}
	duration := result.DurationMs
	if duration <= 0 {
		duration = elapsed
	}
	// Prefer sandboxd truncation flag; also mark if streams hit gateway-side cap observation.
	truncated := result.Truncated || len(result.Stdout) >= maxExecOutputBytes || len(result.Stderr) >= maxExecOutputBytes
	timedOut := result.TimedOut || (timeout > 0 && duration >= int64(timeout)*1000 && result.ExitCode != 0)
	return &pb.ExecResponse{
		Stdout:     result.Stdout,
		Stderr:     result.Stderr,
		ExitCode:   result.ExitCode,
		SessionId:  req.SessionId,
		Status:     classifyExecStatus(timedOut, false),
		DurationMs: duration,
		Truncated:  truncated,
		Language:   req.Language,
	}, nil
}

func (s *Server) ExecStream(req *pb.ExecRequest, stream pb.SandboxService_ExecStreamServer) error {
	podIP, err := s.getPodIP(stream.Context(), req.SessionId)
	if err != nil {
		return err
	}
	timeout := req.Timeout
	if timeout == 0 {
		timeout = 30
	}
	workdir := req.Workdir
	if workdir == "" {
		workdir = "/workspace"
	}
	env, envErr := s.resolveSessionEnv(stream.Context(), req.SessionId)
	if envErr != nil {
		return envErr
	}
	// Per-call env rides on the request and wins over the session's own env
	// for the keys it names.
	env = mergeExecEnv(env, req.Env)
	body := sandboxdExecBody(req.SessionId, req.Command, timeout, workdir, env)
	httpCtx, cancel := context.WithTimeout(stream.Context(), time.Duration(timeout+5)*time.Second)
	defer cancel()

	resp, err := sandboxdPost(httpCtx, podIP, "/exec/stream", body)
	if err != nil {
		return status.Errorf(codes.Unavailable, "sandboxd stream: %v", err)
	}
	defer resp.Body.Close()

	buf := make([]byte, 4096)
	for {
		n, err := resp.Body.Read(buf)
		if n > 0 {
			if serr := stream.Send(&pb.ExecStreamResponse{Chunk: string(buf[:n])}); serr != nil {
				return serr
			}
		}
		if err == io.EOF {
			return nil
		}
		if err != nil {
			return status.Errorf(codes.Internal, "stream read: %v", err)
		}
	}
}

// resolveSessionEnv loads non-sensitive env and resolves secret_refs from K8s Secrets.
// Secret resolution failures return a gRPC error (fail closed for secrets).
func (s *Server) resolveSessionEnv(ctx context.Context, sessionID string) (map[string]string, error) {
	sess, err := s.orch.getSession(ctx, sessionID)
	if err != nil {
		logrus.WithError(err).WithField("session_id", sessionID).
			Warn("sandbox gRPC: failed to load session for env; continuing with sandboxd defaults")
		return nil, nil
	}
	return s.resolveSessionEnvFromSession(ctx, sess)
}

// resolveSessionEnvFromSession resolves the env map (spec env + referenced
// secrets) from an already-fetched session, avoiding a second CRD Get on the
// hot Exec/WriteFile/ReadFile paths.
func (s *Server) resolveSessionEnvFromSession(ctx context.Context, sess *sandboxv1.SandboxSession) (map[string]string, error) {
	if sess == nil {
		return nil, nil
	}
	var out map[string]string
	if len(sess.Spec.Env) > 0 {
		out = make(map[string]string, len(sess.Spec.Env)+len(sess.Spec.SecretRefs))
		for k, v := range sess.Spec.Env {
			out[k] = v
		}
	}
	if len(sess.Spec.SecretRefs) == 0 {
		return out, nil
	}
	if out == nil {
		out = make(map[string]string, len(sess.Spec.SecretRefs))
	}
	for _, ref := range sess.Spec.SecretRefs {
		val, rerr := s.readSecretKey(ctx, ref.SecretName, ref.Key, sess.Spec.TenantID)
		if rerr != nil {
			return nil, status.Errorf(codes.FailedPrecondition,
				"secret_ref %s/%s for env %s: %v", ref.SecretName, ref.Key, ref.EnvVar, rerr)
		}
		out[ref.EnvVar] = val
	}
	return out, nil
}

// getSessionEnv is a best-effort non-secret env load (tests / legacy helpers).
func (s *Server) getSessionEnv(ctx context.Context, sessionID string) map[string]string {
	env, err := s.resolveSessionEnv(ctx, sessionID)
	if err != nil {
		return nil
	}
	return env
}

// secretTenantLabel binds a Secret to a tenant. A session may only resolve
// secret_refs to Secrets labelled with its own tenant.
const secretTenantLabel = "sandbox.k8e.io/tenant"

// checkSecretTenantScope enforces that a session in the given tenant may read the
// named Secret.
//
// A labelled Secret is readable only by its own tenant. An unlabelled Secret is
// legacy-compatible for the shared default tenant (existing single-tenant
// installs keep working), but a non-default tenant may not reference it —
// otherwise the label would be advisory and any tenant could read any other
// tenant's provider key by naming it.
func checkSecretTenantScope(secretName string, labels map[string]string, tenant string) error {
	tenant = strings.TrimSpace(tenant)
	if tenant == "" {
		tenant = defaultTenantID
	}
	owner := strings.TrimSpace(labels[secretTenantLabel])
	if owner == "" {
		if tenant == defaultTenantID {
			return nil
		}
		return fmt.Errorf("secret %q has no %q label; a non-default tenant may only reference its own labelled secrets", secretName, secretTenantLabel)
	}
	if owner != tenant {
		return fmt.Errorf("secret %q belongs to tenant %q, not %q", secretName, owner, tenant)
	}
	return nil
}

// readSecretKey reads a single key from a K8s Secret for session env
// injection. Fails closed:
//   - gateway-internal secrets (the gateway's own API key ring) are never
//     resolvable, even for sessions that persisted a forbidden secret_ref
//     before the CreateSession name gate existed;
//   - the Secret must be scoped to the session's tenant (secretTenantLabel),
//     so one tenant cannot read another tenant's Secret by naming it.
func (s *Server) readSecretKey(ctx context.Context, secretName, key, tenant string) (string, error) {
	if !isSessionSecretRefAllowed(secretName, key) {
		return "", fmt.Errorf("secret_ref %s/%s is not allowed (gateway-internal secret)", secretName, key)
	}
	sec, err := s.k8s.CoreV1().Secrets(s.sandboxNamespace()).Get(ctx, secretName, metav1.GetOptions{})
	if err != nil {
		return "", err
	}
	if err := checkSecretTenantScope(secretName, sec.Labels, tenant); err != nil {
		return "", err
	}
	raw, ok := sec.Data[key]
	if !ok {
		return "", fmt.Errorf("key %q not found in secret %q", key, secretName)
	}
	return string(raw), nil
}

func (s *Server) WriteFile(ctx context.Context, req *pb.WriteFileRequest) (*pb.WriteFileResponse, error) {
	podIP, err := s.getPodIP(ctx, req.SessionId)
	if err != nil {
		return nil, err
	}
	mode := req.Mode
	if mode == "" {
		mode = "w"
	}
	// Chunked-transfer fields (KIP-24 push): offset positions the write;
	// encoding "base64" carries binary-safe payloads. Legacy calls send the
	// zero values and sandboxd behaves exactly as before.
	body := map[string]any{"path": req.Path, "content": req.Content, "mode": mode, "offset": req.Offset, "encoding": req.Encoding}
	resp, err := sandboxdPost(ctx, podIP, "/files/write", body)
	if err != nil {
		return nil, status.Errorf(codes.Unavailable, "sandboxd write: %v", err)
	}
	resp.Body.Close()
	return &pb.WriteFileResponse{Ok: resp.StatusCode == http.StatusOK}, nil
}

func (s *Server) ReadFile(ctx context.Context, req *pb.ReadFileRequest) (*pb.ReadFileResponse, error) {
	podIP, err := s.getPodIP(ctx, req.SessionId)
	if err != nil {
		return nil, err
	}
	url := fmt.Sprintf("/files/read?path=%s", req.Path)
	if req.Offset > 0 || req.Length > 0 || req.Encoding != "" {
		// Chunked-transfer window (KIP-24 pull); legacy requests keep the
		// bare URL so old sandboxd binaries stay compatible.
		url = fmt.Sprintf("/files/read?path=%s&offset=%d&length=%d&enc=%s", req.Path, req.Offset, req.Length, req.Encoding)
	}
	resp, err := sandboxdGet(ctx, podIP, url)
	if err != nil {
		return nil, status.Errorf(codes.Unavailable, "sandboxd read: %v", err)
	}
	defer resp.Body.Close()
	// A missing file is a 404 from sandboxd. It must NOT be flattened into an
	// empty response: a flattened 200 would make a missing file read return ""
	// instead of a NotFound error.
	if resp.StatusCode == http.StatusNotFound {
		return nil, status.Errorf(codes.NotFound, "file not found: %s", req.Path)
	}
	if resp.StatusCode != http.StatusOK {
		return nil, status.Errorf(codes.Internal, "sandboxd read: http %d", resp.StatusCode)
	}
	var result struct {
		Content  string `json:"content"`
		Encoding string `json:"encoding"`
	}
	if derr := json.NewDecoder(resp.Body).Decode(&result); derr != nil {
		return nil, status.Errorf(codes.Internal, "sandboxd read: decode response: %v", derr)
	}
	return &pb.ReadFileResponse{Content: result.Content, Encoding: result.Encoding}, nil
}

// listFilesURL builds the sandboxd /files/list URL for a request. The path
// and depth are optional: without them sandboxd walks the whole workspace,
// which is O(workspace) — a sandbox with a populated .venv holds thousands
// of files, and a caller that only asked for one directory would pay for
// all of them (plus a stat per entry).
func listFilesURL(req *pb.ListFilesRequest) string {
	u := fmt.Sprintf("/files/list?since=%d", req.Since)
	if req.Path != "" {
		u += "&path=" + url.QueryEscape(req.Path)
	}
	if req.Depth != 0 {
		u += fmt.Sprintf("&depth=%d", req.Depth)
	}
	return u
}
func (s *Server) ListFiles(ctx context.Context, req *pb.ListFilesRequest) (*pb.ListFilesResponse, error) {
	podIP, err := s.getPodIP(ctx, req.SessionId)
	if err != nil {
		return nil, err
	}
	resp, err := sandboxdGet(ctx, podIP, listFilesURL(req))
	if err != nil {
		return nil, status.Errorf(codes.Unavailable, "sandboxd list: %v", err)
	}
	defer resp.Body.Close()
	var result struct {
		Files []struct {
			Path     string `json:"path"`
			Modified int64  `json:"modified"`
			Type     string `json:"type"`
			Size     int64  `json:"size"`
		} `json:"files"`
	}
	if derr := decodeSandboxdResponse(resp.Body, &result); derr != nil {
		return nil, status.Errorf(codes.Internal, "sandboxd list: %v", derr)
	}
	entries := make([]*pb.FileEntry, len(result.Files))
	for i, f := range result.Files {
		// sandboxd reports dirs as "dir"; the client vocabulary is "directory"
		// (dsh FsInfo). Old sandboxd omits type/size entirely — leave them unset
		// and let clients fall back to per-entry stat.
		e := &pb.FileEntry{Path: f.Path, Modified: f.Modified}
		switch f.Type {
		case "file", "symlink", "other":
			e.Type = f.Type
		case "dir":
			e.Type = "directory"
		}
		if f.Type != "" {
			e.Size = f.Size
		}
		entries[i] = e
	}
	return &pb.ListFilesResponse{Files: entries}, nil
}

func (s *Server) PipInstall(ctx context.Context, req *pb.PipInstallRequest) (*pb.PipInstallResponse, error) {
	if len(req.Packages) == 0 {
		return nil, status.Error(codes.InvalidArgument, "no packages specified")
	}
	safe := make([]string, 0, len(req.Packages))
	for _, p := range req.Packages {
		validated, err := sanitizePipPackage(p)
		if err != nil {
			return nil, status.Errorf(codes.InvalidArgument, "%v", err)
		}
		safe = append(safe, shellSingleQuote(validated))
	}
	cmd := "pip install --no-cache-dir " + strings.Join(safe, " ")
	execResp, err := s.Exec(ctx, &pb.ExecRequest{SessionId: req.SessionId, Command: cmd, Timeout: 120})
	if err != nil {
		return nil, err
	}
	return &pb.PipInstallResponse{Output: execResp.Stdout + execResp.Stderr, ExitCode: execResp.ExitCode}, nil
}

func (s *Server) RunSubAgent(ctx context.Context, req *pb.RunSubAgentRequest) (*pb.RunSubAgentResponse, error) {
	return s.orch.RunSubAgent(ctx, req)
}

func (s *Server) ConfirmAction(ctx context.Context, req *pb.ConfirmActionRequest) (*pb.ConfirmActionResponse, error) {
	return s.orch.ConfirmAction(ctx, req)
}

func (s *Server) ApproveAction(ctx context.Context, req *pb.ApproveActionRequest) (*pb.ApproveActionResponse, error) {
	return s.orch.ApproveAction(ctx, req)
}

// GetTranscript reads a bounded, offset-resumable window of a session's exec
// transcript (file-backed in sandboxd; KIP-16 M4 / issue #512).
func (s *Server) GetTranscript(ctx context.Context, req *pb.GetTranscriptRequest) (*pb.GetTranscriptResponse, error) {
	podIP, err := s.getPodIP(ctx, req.SessionId)
	if err != nil {
		return nil, err
	}
	path := fmt.Sprintf("/transcript?session=%s&offset=%d&limit=%d",
		url.QueryEscape(req.SessionId), req.Offset, req.Limit)
	resp, err := sandboxdGet(ctx, podIP, path)
	if err != nil {
		return nil, status.Errorf(codes.Unavailable, "sandboxd transcript: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusNotFound {
		// No transcript yet for this session — return an empty window at 0.
		return &pb.GetTranscriptResponse{SessionId: req.SessionId, Eof: true}, nil
	}
	if resp.StatusCode != http.StatusOK {
		return nil, status.Errorf(codes.Internal, "sandboxd transcript: http %d", resp.StatusCode)
	}
	var result struct {
		Output          string `json:"output"`
		Offset          int64  `json:"offset"`
		NextOffset      int64  `json:"next_offset"`
		TruncatedBefore bool   `json:"truncated_before"`
		Eof             bool   `json:"eof"`
	}
	if derr := decodeSandboxdResponse(resp.Body, &result); derr != nil {
		return nil, status.Errorf(codes.Internal, "sandboxd transcript: %v", derr)
	}
	return &pb.GetTranscriptResponse{
		SessionId:       req.SessionId,
		Output:          result.Output,
		Offset:          result.Offset,
		NextOffset:      result.NextOffset,
		TruncatedBefore: result.TruncatedBefore,
		Eof:             result.Eof,
	}, nil
}

// GetEvents reads the daemon's NDJSON event stream (exec/files/bg events;
// KIP-16 M5 / issue #513).
func (s *Server) GetEvents(ctx context.Context, req *pb.GetEventsRequest) (*pb.GetEventsResponse, error) {
	podIP, err := s.getPodIP(ctx, req.SessionId)
	if err != nil {
		return nil, err
	}
	limit := req.Limit
	if limit == 0 {
		limit = 500
	}
	path := fmt.Sprintf("/events?limit=%d", limit)
	resp, err := sandboxdGet(ctx, podIP, path)
	if err != nil {
		return nil, status.Errorf(codes.Unavailable, "sandboxd events: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusNotFound {
		return &pb.GetEventsResponse{}, nil // no events yet
	}
	if resp.StatusCode != http.StatusOK {
		return nil, status.Errorf(codes.Internal, "sandboxd events: http %d", resp.StatusCode)
	}
	var raw []json.RawMessage
	if err := json.NewDecoder(resp.Body).Decode(&raw); err != nil {
		return nil, status.Errorf(codes.Internal, "sandboxd events decode: %v", err)
	}
	lines := make([]string, len(raw))
	for i, r := range raw {
		lines[i] = string(r)
	}
	return &pb.GetEventsResponse{
		Events:    lines,
		Returned:  int64(len(lines)),
		Truncated: int64(len(lines)) == limit,
	}, nil
}

// requireLayerStore returns an error when the server-side layer registry is
// not enabled (ServerConfig.LayerStoreDir unset).
func (s *Server) requireLayerStore() (*sandboxlayer.Store, error) {
	if s.layerStore == nil {
		return nil, status.Error(codes.FailedPrecondition,
			"server-side snapshot registry disabled; set ServerConfig.LayerStoreDir")
	}
	return s.layerStore, nil
}

// snapshotStoreFor returns the layer store view the caller may use. A caller
// whose API key is bound to a tenant gets a tenant-namespaced manifest view
// (KIP-30 principle 6): it can put, get, overwrite and list only its own
// tenant's snapshots. An unbound caller (loopback, or a key without a tenant)
// keeps the store's global view, so single-tenant installs are unchanged.
// Layer storage stays shared: digests are content-addressed, so they carry no
// cross-tenant information.
func (s *Server) snapshotStoreFor(ctx context.Context) (*sandboxlayer.Store, error) {
	store, err := s.requireLayerStore()
	if err != nil {
		return nil, err
	}
	tenant, bound := callerTenantFromContext(ctx)
	if !bound {
		return store, nil
	}
	scoped, err := store.Tenant(tenant)
	if err != nil {
		return nil, status.Errorf(codes.Internal, "snapshot tenant scope: %v", err)
	}
	return scoped, nil
}

// SnapshotPut publishes a snapshot manifest (its layer list) to the server-side
// registry (KIP-16 M2 / issue #511).
func (s *Server) SnapshotPut(ctx context.Context, req *pb.SnapshotPutRequest) (*pb.SnapshotPutResponse, error) {
	store, err := s.snapshotStoreFor(ctx)
	if err != nil {
		return nil, err
	}
	if req.Name == "" || len(req.Layers) == 0 {
		return nil, status.Error(codes.InvalidArgument, "name and layers required")
	}
	// Defense in depth: the store validates both before it touches disk, but the
	// gateway is the trust boundary, so the same inputs are rejected here with
	// InvalidArgument instead of surfacing as an internal error later.
	if err := sandboxlayer.ValidateManifestName(req.Name); err != nil {
		return nil, status.Errorf(codes.InvalidArgument, "snapshot name: %v", err)
	}
	for _, d := range req.Layers {
		if !sandboxlayer.IsValidDigest(d) {
			return nil, status.Errorf(codes.InvalidArgument, "snapshot layer %s: not a sha256 digest", d)
		}
	}
	if err := store.SaveManifest(req.Name, req.Layers); err != nil {
		return nil, status.Errorf(codes.Internal, "snapshot put: %v", err)
	}
	return &pb.SnapshotPutResponse{Name: req.Name, Layers: int64(len(req.Layers))}, nil
}

// SnapshotGet returns a snapshot manifest's ordered layer list.
func (s *Server) SnapshotGet(ctx context.Context, req *pb.SnapshotGetRequest) (*pb.SnapshotGetResponse, error) {
	store, err := s.snapshotStoreFor(ctx)
	if err != nil {
		return nil, err
	}
	m, err := store.LoadManifest(req.Name)
	if err != nil {
		return nil, status.Errorf(codes.NotFound, "snapshot %s: %v", req.Name, err)
	}
	return &pb.SnapshotGetResponse{Name: req.Name, Layers: m.Layers}, nil
}

// SnapshotList returns the snapshot manifest names the caller may see: a
// tenant-bound caller lists only its own tenant's snapshots, an unbound caller
// the global (legacy) registry.
func (s *Server) SnapshotList(ctx context.Context, req *pb.SnapshotListRequest) (*pb.SnapshotListResponse, error) {
	store, err := s.snapshotStoreFor(ctx)
	if err != nil {
		return nil, err
	}
	names, err := store.ListManifests()
	if err != nil {
		return nil, status.Errorf(codes.Internal, "snapshot list: %v", err)
	}
	return &pb.SnapshotListResponse{Names: names}, nil
}

// GetProcesses lists processes visible in the sandbox pod's pid namespace
// (KIP-16 M5 follow-up: namespace-identity process topology).
func (s *Server) GetProcesses(ctx context.Context, req *pb.GetProcessesRequest) (*pb.GetProcessesResponse, error) {
	podIP, err := s.getPodIP(ctx, req.SessionId)
	if err != nil {
		return nil, err
	}
	resp, err := sandboxdGet(ctx, podIP, "/processes")
	if err != nil {
		return nil, status.Errorf(codes.Unavailable, "sandboxd processes: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, status.Errorf(codes.Internal, "sandboxd processes: http %d", resp.StatusCode)
	}
	var result struct {
		Processes []struct {
			Pid   int32  `json:"pid"`
			Comm  string `json:"comm"`
			State string `json:"state"`
		} `json:"processes"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&result); err != nil {
		return nil, status.Errorf(codes.Internal, "sandboxd processes decode: %v", err)
	}
	procs := make([]*pb.ProcessInfo, len(result.Processes))
	for i, p := range result.Processes {
		procs[i] = &pb.ProcessInfo{Pid: p.Pid, Comm: p.Comm, State: p.State}
	}
	return &pb.GetProcessesResponse{Processes: procs}, nil
}

// PollRun checks the status of a background execution.
func (s *Server) PollRun(ctx context.Context, req *pb.PollRunRequest) (*pb.PollRunResponse, error) {
	return s.orch.PollRun(ctx, req.RunId)
}

// ExposeService registers an in-pod service port for gateway proxying and
// returns the public URL through the k8e API Gateway (KIP-24): the gateway's
// HTTP expose proxy (fronted by the Cilium Gateway API on :80/:443) reverse-
// proxies /k8e/expose/<session>/<port>/ to http://<podIP>:<port>.
func (s *Server) ExposeService(ctx context.Context, req *pb.ExposeServiceRequest) (*pb.ExposeServiceResponse, error) {
	return s.orch.ExposeService(ctx, req.SessionId, req.Port, req.Host, s.exposeBaseURL())
}

// exposeBaseURL is the public gateway base URL exposed services are reachable
// at. Prefers the advertised external hostname (--sandbox-advertise-hostname,
// KIP-22), then the resolved host private IP (the same address pinned as the
// Cilium Gateway's LoadBalancer IP — one-click working URLs on bare metal);
// falls back to localhost for loopback/local deployments.
func (s *Server) exposeBaseURL() string {
	if s.exposeBaseURLOverride != "" {
		return strings.TrimSuffix(s.exposeBaseURLOverride, "/")
	}
	if s.advertiseHostname != "" {
		return "http://" + s.advertiseHostname
	}
	if s.advertiseIP != "" {
		return "http://" + s.advertiseIP
	}
	return "http://localhost"
}

// UnexposeService removes the gateway proxy registration for a port. Idempotent.
func (s *Server) UnexposeService(ctx context.Context, req *pb.UnexposeServiceRequest) (*pb.UnexposeServiceResponse, error) {
	return s.orch.UnexposeService(ctx, req.SessionId, req.Port)
}

// ListExposed lists live tunnel exposures for a session.
func (s *Server) ListExposed(ctx context.Context, req *pb.ListExposedRequest) (*pb.ListExposedResponse, error) {
	return s.orch.ListExposed(ctx, req.SessionId)
}

// UpdateAllowedHosts replaces the session egress allowlist live (spec + CNP).
func (s *Server) UpdateAllowedHosts(ctx context.Context, req *pb.UpdateAllowedHostsRequest) (*pb.UpdateAllowedHostsResponse, error) {
	hosts, err := s.orch.UpdateAllowedHosts(ctx, req.SessionId, req.Hosts)
	if err != nil {
		return nil, err
	}
	return &pb.UpdateAllowedHostsResponse{Hosts: hosts}, nil
}

// Login authenticates the client (via mTLS or API key) and returns a signed client certificate.
func (s *Server) Login(ctx context.Context, req *pb.LoginRequest) (*pb.LoginResponse, error) {
	keyName, isLocal := peerIdentity(ctx)
	// A revoked client certificate must not be able to mint a fresh one by
	// calling Login with the revoked cert: the mTLS interceptor exempts Login
	// (it is how a client obtains its first cert), so the revocation check has
	// to happen here too. API-key callers (no cert) are unaffected — the key
	// itself is the root credential.
	if !isLocal && keyName != "" && s.revocList != nil && s.revocList.IsRevoked(certFingerprintFromContext(ctx)) {
		return nil, status.Error(codes.PermissionDenied, "client certificate has been revoked")
	}

	if keyName == "" {
		md, ok := metadata.FromIncomingContext(ctx)
		if !ok {
			return nil, status.Error(codes.Unauthenticated, "missing metadata")
		}
		auth := md.Get("authorization")
		if len(auth) == 0 {
			return nil, status.Error(codes.Unauthenticated, "missing API key or client certificate")
		}
		token := strings.TrimPrefix(auth[0], "Bearer ")
		keyName = s.lookupAPIKeyName(token)
		if keyName == "" {
			return nil, status.Error(codes.Unauthenticated, "invalid API key")
		}
	}

	// 90-day leaf certs (issue #538): long enough for agent/CI sessions, short
	// enough for key rotation. Clients renew when <30 days remain.
	const clientCertTTLDays = 90
	certPEM, fingerprint, err := signClientCert(s.caKey, s.caCert, req.Csr, keyName, clientCertTTLDays)
	if err != nil {
		return nil, status.Errorf(codes.Internal, "sign certificate: %v", err)
	}

	if s.issuedStore != nil {
		// Opportunistic prune keeps the on-disk ledger from growing without bound.
		s.issuedStore.PruneExpired()
		s.issuedStore.Add(keyName, fingerprint, time.Now(), time.Now().Add(time.Duration(clientCertTTLDays)*24*time.Hour))
	}

	logrus.WithFields(logrus.Fields{
		"key_name":         keyName,
		"device_name":      req.DeviceName,
		"client_version":   req.ClientVersion,
		"cert_fingerprint": fingerprint,
	}).Info("sandbox gRPC: client certificate issued")

	caPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: s.caCert.Raw})

	return &pb.LoginResponse{
		Cert:      certPEM,
		CaCert:    string(caPEM),
		ValidDays: clientCertTTLDays,
	}, nil
}

// sessionTenantOf reads the tenant of a session CRD as stored by the
// unstructured API. Missing/absent values map to "", the unbound tenant.
func sessionTenantOf(u *unstructured.Unstructured) string {
	tenant, _, _ := unstructured.NestedString(u.Object, "spec", "tenantID")
	return tenant
}

func (s *Server) getPodIP(ctx context.Context, sessionID string) (string, error) {
	// The cache must not bypass ownership: it is keyed by session ID only, so a
	// cached entry records the session's tenant and is served to a caller bound
	// to that same tenant (an unbound caller keeps full access). Any other
	// bound caller falls through to the authoritative CRD check below.
	tenant, bound := callerTenantFromContext(ctx)
	s.podIPMu.Lock()
	if e, ok := s.podIPCache[sessionID]; ok && time.Now().Before(e.expiresAt) && (!bound || e.tenant == tenant) {
		ip := e.ip
		s.podIPMu.Unlock()
		return ip, nil
	}
	s.podIPMu.Unlock()

	u, err := s.dyn.Resource(sessionGVR).Namespace(s.sandboxNamespace()).Get(ctx, sessionID, metav1.GetOptions{})
	if err != nil {
		return "", status.Errorf(codes.NotFound, "session %s not found", sessionID)
	}
	// Tenant isolation: this is the shared lookup for the file, exec, transcript,
	// events, process and terminal RPCs, so the check here covers all of them.
	if bound {
		if got, _, _ := unstructured.NestedString(u.Object, "spec", "tenantID"); got != tenant {
			return "", status.Errorf(codes.NotFound, "session %s not found", sessionID)
		}
	}
	podIP, _, _ := unstructured.NestedString(u.Object, "status", "podIP")
	if podIP == "" {
		// Session exists but pod not scheduled yet — poll (as before).
		return s.pollForPodIP(ctx, sessionID)
	}
	s.cachePodIP(sessionID, podIP, sessionTenantOf(u))
	return podIP, nil
}

// cachePodIP records a pod IP under a short TTL. tenant is the session's
// tenant at cache time (not the caller's): it lets a later bound caller use
// the fast path in getPodIP only when it may see the session at all.
func (s *Server) cachePodIP(sessionID, podIP, tenant string) {
	s.podIPMu.Lock()
	if s.podIPCache == nil {
		s.podIPCache = make(map[string]podIPCacheEntry)
	}
	s.podIPCache[sessionID] = podIPCacheEntry{ip: podIP, tenant: tenant, expiresAt: time.Now().Add(podIPTTL)}
	s.podIPMu.Unlock()
}

// invalidatePodIP drops a session's cached IP when its pod may have changed
// (destroy/pause/resume/auto-resume), so a stale IP never routes to a dead pod.
func (s *Server) invalidatePodIP(sessionID string) {
	s.podIPMu.Lock()
	delete(s.podIPCache, sessionID)
	s.podIPMu.Unlock()
}

func (s *Server) pollForPodIP(ctx context.Context, sessionID string) (string, error) {
	wait := 1 * time.Second
	maxWait := 5 * time.Second
	// The pod the session points at is the authoritative one. A resume
	// re-creates the pod while the old one is still terminating, and both
	// carry the session-id label — listing by label could therefore hand
	// back the DEAD pod's address, and every later call would then talk to
	// a pod that no longer exists ("connection timed out" to a stale IP).
	preferred := s.sessionPodName(ctx, sessionID)
	for i := 0; i < 12; i++ {
		select {
		case <-ctx.Done():
			return "", status.Errorf(codes.Canceled, "context cancelled waiting for pod IP")
		case <-time.After(wait):
		}
		if ip := s.livePodIP(ctx, sessionID, preferred); ip != "" {
			return ip, nil
		}
		wait *= 2
		if wait > maxWait {
			wait = maxWait
		}
	}
	return "", status.Errorf(codes.FailedPrecondition, "session %s has no pod IP after 60s", sessionID)
}

// sessionPodName returns the pod the session CRD points at, or "" when the
// session is unknown.
func (s *Server) sessionPodName(ctx context.Context, sessionID string) string {
	u, err := s.dyn.Resource(sessionGVR).Namespace(s.sandboxNamespace()).Get(ctx, sessionID, metav1.GetOptions{})
	if err != nil {
		return ""
	}
	name, _, _ := unstructured.NestedString(u.Object, "status", "podName")
	return name
}

// livePodIP returns the address of the session's Pod: the one the session
// points at when it has an address, else any Pod with an address that is not
// being deleted.
func (s *Server) livePodIP(ctx context.Context, sessionID, preferred string) string {
	pods, err := s.k8s.CoreV1().Pods(s.sandboxNamespace()).List(ctx, metav1.ListOptions{
		LabelSelector: labelSessionID + "=" + sessionID,
	})
	if err != nil {
		return ""
	}
	for i := range pods.Items {
		if preferred != "" && pods.Items[i].Name == preferred && pods.Items[i].Status.PodIP != "" {
			return pods.Items[i].Status.PodIP
		}
	}
	for i := range pods.Items {
		p := &pods.Items[i]
		if p.Status.PodIP == "" || p.DeletionTimestamp != nil {
			continue
		}
		return p.Status.PodIP
	}
	return ""
}

// mTLSAuthInterceptor enforces mTLS for all RPCs except Login.
func (s *Server) mTLSAuthInterceptor(ctx context.Context, req any, info *grpc.UnaryServerInfo, handler grpc.UnaryHandler) (any, error) {
	if info.FullMethod == "/sandbox.v1.SandboxService/Login" {
		return handler(ctx, req)
	}
	if err := s.checkMTLSAuth(ctx); err != nil {
		return nil, err
	}
	return handler(s.withCallerTenant(ctx), req)
}

// mTLSStreamInterceptor enforces mTLS for all streaming RPCs except ExecStream.
func (s *Server) mTLSStreamInterceptor(srv any, ss grpc.ServerStream, info *grpc.StreamServerInfo, handler grpc.StreamHandler) error {
	ctx := ss.Context()
	if err := s.checkMTLSAuth(ctx); err != nil {
		return err
	}
	return handler(srv, &tenantStream{ServerStream: ss, ctx: s.withCallerTenant(ctx)})
}

// tenantStream overrides Context so stream handlers observe the authenticated
// tenant binding. grpc.ServerStream has no SetContext, so wrapping is the only
// way to thread the value through.
type tenantStream struct {
	grpc.ServerStream
	ctx context.Context
}

func (t *tenantStream) Context() context.Context { return t.ctx }

// callerTenantContextKey carries the authenticated caller's tenant binding
// from the auth interceptor to the session-scoped handlers.
type callerTenantContextKey struct{}

func contextWithCallerTenant(ctx context.Context, tenant string) context.Context {
	return context.WithValue(ctx, callerTenantContextKey{}, tenant)
}

// callerTenantFromContext reports the tenant bound to the caller, if any.
// Orchestrator session lookups use it to enforce tenant isolation. An unbound
// caller (loopback, or a key without a tenant) returns ok=false.
func callerTenantFromContext(ctx context.Context) (string, bool) {
	if ctx == nil {
		return "", false
	}
	t, _ := ctx.Value(callerTenantContextKey{}).(string)
	t = strings.TrimSpace(t)
	return t, t != ""
}

// withCallerTenant returns a context carrying the caller's tenant binding, or
// ctx unchanged when the caller has none.
func (s *Server) withCallerTenant(ctx context.Context) context.Context {
	tenant, ok := s.callerTenant(ctx)
	if !ok {
		return ctx
	}
	return contextWithCallerTenant(ctx, tenant)
}

// callerTenant returns the tenant bound to the authenticated caller's API key.
// Loopback callers (no client certificate) and keys without a tenant binding
// return ok=false, which preserves full access for single-tenant installs.
func (s *Server) callerTenant(ctx context.Context) (string, bool) {
	keyName, isLocal := peerIdentity(ctx)
	if isLocal || keyName == "" {
		return "", false
	}
	s.apiKeysMu.RLock()
	tenant := strings.TrimSpace(s.apiKeyTenants[keyName])
	s.apiKeysMu.RUnlock()
	return tenant, tenant != ""
}

func (s *Server) checkMTLSAuth(ctx context.Context) error {
	keyName, isLocal := peerIdentity(ctx)
	if isLocal && s.localAuth {
		return nil
	}
	if keyName == "" {
		return status.Error(codes.Unauthenticated, "client certificate required for mTLS")
	}
	if s.revocList != nil && s.revocList.IsRevoked(certFingerprintFromContext(ctx)) {
		return status.Error(codes.PermissionDenied, "client certificate has been revoked")
	}
	return nil
}

func certFingerprintFromContext(ctx context.Context) string {
	p, ok := peer.FromContext(ctx)
	if !ok {
		return ""
	}
	tlsInfo, ok := p.AuthInfo.(credentials.TLSInfo)
	if !ok || len(tlsInfo.State.PeerCertificates) == 0 {
		return ""
	}
	h := sha256.Sum256(tlsInfo.State.PeerCertificates[0].Raw)
	return fmt.Sprintf("%x", h[:])
}
