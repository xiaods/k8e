package e2b

import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	"encoding/hex"
	"net/http"
	"os"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/gorilla/mux"
	"github.com/sirupsen/logrus"
	"github.com/xiaods/k8e/pkg/sandbox/client"
	sandboxv1 "github.com/xiaods/k8e/pkg/sandboxmatrix/api/v1alpha1"
)

// tenantContextKey carries the authenticated E2B API key's tenant binding
// from the auth wrapper to the control handlers.
type tenantContextKey struct{}

func contextWithTenant(ctx context.Context, tenant string) context.Context {
	return context.WithValue(ctx, tenantContextKey{}, tenant)
}

// tenantFromContext returns the authenticated caller's tenant, or "" when the
// key is unbound (legacy shared-credential behaviour).
func tenantFromContext(ctx context.Context) string {
	t, _ := ctx.Value(tenantContextKey{}).(string)
	return t
}

// Server is the E2B-compatible HTTP server (KIP-18). It speaks the E2B
// protocol on three surfaces and translates to the k8e sandbox gRPC gateway.
type Server struct {
	gw Gateway

	listen        string
	nodeID        string
	signingSecret string
	apiKeysMu     sync.RWMutex
	apiKeys       []string
	// apiKeyTenants maps a normalized bare token to the tenant it is bound to.
	// Empty for tokens without a tenant (the legacy shared-credential model).
	apiKeyTenants map[string]string

	defaultCPUs     int
	defaultMemoryMB int
	defaultDiskMB   int

	runtimes map[string]struct{}

	registry  stateStore
	processes *ProcessTable

	// templates is the KIP-31 M0 template registry (read-only); nil disables
	// the registry endpoints.
	templates TemplateRegistry

	// builds is the KIP-31 M1 build store (SandboxTemplateBuild records);
	// nil disables the build endpoints (they answer 503).
	builds BuildStore
	// artifacts is the content-addressed staging area for uploaded COPY
	// payloads; nil disables the file endpoints.
	artifacts *artifactStore
	// buildNamespace is the namespace build CRDs live in (the sandbox
	// namespace, resolved like every other consumer).
	buildNamespace string

	// ptys maps the E2B-facing session-leader pid to its canonical
	// terminal_id (KIP-19). The E2B SDK addresses pty handles by pid;
	// the gateway only speaks terminal_id, so this map is the compat
	// layer's pid -> terminal_id bridge, built at pty.create and torn
	// down on exit/destroy.
	ptysMu sync.Mutex
	ptys   map[int]*ptyRow

	// sandboxd is the direct in-pod HTTP client for native operations the
	// gRPC gateway does not expose (filesystem stat/mkdir/mv/rm, process
	// stdin/signal) — KIP-18 "ability downshift".
	sandboxd *sandboxdClient

	// lastErr remembers the most recent gateway error per sandbox so 404
	// paths can distinguish gone (404) from mid-lifecycle (503+Retry-After).
	mu      sync.Mutex
	lastErr map[string]error

	logf func(string, ...any)
}

// Config holds the E2B server configuration.
type Config struct {
	// Listen is the HTTP listen address (default 127.0.0.1:3676).
	Listen string
	// Endpoint is the k8e gRPC gateway endpoint ("" = local auto-discovery).
	Endpoint string
	// APIKey is the accepted E2B API key (bare token) for control-plane
	// requests. Official e2b SDKs present it as "e2b_"+token; the prefix is
	// stripped before the constant-time comparison. Must be hex-only to be
	// usable from an unmodified SDK (see ValidateE2BAPIKey). Empty disables
	// control-plane auth (every request is rejected with 401).
	APIKey string
	// NodeID is the value reported as clientID (default "k8e").
	NodeID string
	// SigningSecret keys envd access tokens and signed file URLs.
	SigningSecret string
	// DefaultCPUs / DefaultMemoryMB / DefaultDiskMB are reported in info
	// views (k8e has no per-session spec on the proto view).
	DefaultCPUs     int
	DefaultMemoryMB int
	DefaultDiskMB   int
	// AllowedRuntimeClasses are the templateIDs accepted at create
	// (default gvisor, kata, firecracker).
	AllowedRuntimeClasses []string
	// StateStore persists the E2B bookkeeping (deadline, pause, metadata).
	// Defaults to an in-memory store; the embedded k8e-server mode injects a
	// CRD-backed store so multi-node control planes share state.
	StateStore stateStore
	// Templates is the read-only template registry behind the KIP-31 M0
	// registry endpoints (GET /v2/templates, GET /templates/aliases/{alias}).
	// Nil disables those endpoints (they answer 503) — the create path's
	// template resolution lives in the gateway and keeps working.
	Templates TemplateRegistry
	// Builds is the KIP-31 M1 build store behind the build endpoints
	// (POST /v3/templates and friends). Nil disables those endpoints (503).
	Builds BuildStore
	// TemplateArtifactsDir is the content-addressed staging dir for uploaded
	// COPY payloads. Empty resolves like every consumer of the artifact
	// store: env, then the default under the system temp dir.
	TemplateArtifactsDir string
	// Namespace is the sandbox namespace the build CRDs live in
	// (--sandbox-namespace). Empty means sandbox-matrix.
	Namespace string
}

// NewServer builds an E2B server against the given gateway.
func NewServer(cfg Config, gw Gateway) *Server {
	if cfg.Listen == "" {
		cfg.Listen = "127.0.0.1:3676"
	}
	if cfg.NodeID == "" {
		cfg.NodeID = "k8e"
	}
	if cfg.DefaultCPUs == 0 {
		cfg.DefaultCPUs = 1
	}
	if cfg.DefaultMemoryMB == 0 {
		cfg.DefaultMemoryMB = 512
	}
	if cfg.DefaultDiskMB == 0 {
		cfg.DefaultDiskMB = 10 * 1024
	}
	if cfg.SigningSecret == "" {
		cfg.SigningSecret = resolveSigningSecret()
	}
	runtimes := map[string]struct{}{}
	for _, r := range cfg.AllowedRuntimeClasses {
		runtimes[r] = struct{}{}
	}
	if len(runtimes) == 0 {
		for _, r := range []string{"gvisor", "kata", "firecracker"} {
			runtimes[r] = struct{}{}
		}
	}
	// The configured key is normalized to its bare token: the official e2b
	// SDK always presents the key as "e2b_<token>" (client-side format
	// validation), so accepting the key with or without that prefix keeps
	// server config and SDK usage consistent. ReplaceAPIKeys can later
	// union this with tokens from the sandbox-apikeys Secret.
	apiKeys := normalizeKeyList([]string{cfg.APIKey})
	registry := cfg.StateStore
	if registry == nil {
		// A caller that did not choose a state store gets the in-memory
		// registry, which is only correct for a single-node experiment or a
		// test. Production callers build the CRD-backed store explicitly
		// (NewStateStore), because the in-memory one loses the E2B
		// bookkeeping on restart and cannot be shared between nodes.
		registry = newSandboxRegistry()
	}
	s := &Server{
		gw:              gw,
		listen:          cfg.Listen,
		nodeID:          cfg.NodeID,
		signingSecret:   cfg.SigningSecret,
		apiKeys:         apiKeys,
		defaultCPUs:     cfg.DefaultCPUs,
		defaultMemoryMB: cfg.DefaultMemoryMB,
		defaultDiskMB:   cfg.DefaultDiskMB,
		runtimes:        runtimes,
		registry:        registry,
		processes:       NewProcessTable(),
		templates:       cfg.Templates,
		builds:          cfg.Builds,
		buildNamespace:  cfg.Namespace,
		ptys:            map[int]*ptyRow{},
		sandboxd:        newSandboxdClient(gw),
		lastErr:         map[string]error{},
		logf:            func(format string, args ...any) { logrus.Infof("e2b: "+format, args...) },
	}
	// The artifact store is created best-effort: a staging dir that cannot
	// be created disables the file endpoints (503) while the rest of the
	// build API keeps working.
	artifacts, err := newArtifactStore(sandboxv1.ResolveTemplateArtifactsDir(cfg.TemplateArtifactsDir))
	if err != nil {
		logrus.Warnf("e2b: template artifact store unavailable (%v); /templates/{{id}}/files/{{hash}} answers 503", err)
	} else {
		s.artifacts = artifacts
	}
	return s
}

// GatewayFromClient adapts a k8e sandbox client to the Gateway contract.
func GatewayFromClient(c *client.Client) Gateway {
	return &grpcGateway{client: c}
}

// Handle returns the HTTP handler (used by tests and by Start).
func (s *Server) Handle() http.Handler {
	r := mux.NewRouter()

	// Control plane. Mounted BOTH at the root (CubeSandbox style — the
	// official SDK points apiUrl at the bare origin, so /sandboxes etc. are
	// what it hits) and under the /e2b/api prefix (Dormice-style, kept for
	// clients already wired to it). Same handlers, same auth.
	registerControlRoutes(r, s)
	// /e2b/api keeps the Dormice-style prefix for clients already wired to
	// it; Subrouter() strips the prefix before the inner routes match.
	prefixed := r.PathPrefix("/e2b/api").Subrouter()
	registerControlRoutes(prefixed, s)

	// envd surface (E2b-Sandbox-Id + X-Access-Token auth, string error codes).
	envd := r.PathPrefix("/e2b/envd").Subrouter()
	envd.Use(s.envdKeyAuth)
	envd.HandleFunc("/health", s.handleEnvdHealth).Methods(http.MethodGet)
	envd.HandleFunc("/process.Process/Start", s.handleProcessStart)
	envd.HandleFunc("/process.Process/Connect", s.handleProcessConnect)
	envd.HandleFunc("/process.Process/List", s.handleProcessList)
	envd.HandleFunc("/process.Process/SendInput", s.handleProcessSendInput)
	envd.HandleFunc("/process.Process/CloseStdin", s.handleProcessCloseStdin)
	envd.HandleFunc("/process.Process/SendSignal", s.handleProcessSendSignal)
	envd.HandleFunc("/process.Process/Update", s.handleProcessUpdate)
	envd.HandleFunc("/process.Process/Update", s.handleUnimplementedProcess("Update"))
	envd.HandleFunc("/process.Process/StreamInput", s.handleStreamInputUnimplemented)
	envd.HandleFunc("/process.Process/UpdatePTY", s.handleUnimplementedProcess("UpdatePTY"))
	envd.HandleFunc("/filesystem.Filesystem/Stat", s.handleFSStat)
	envd.HandleFunc("/filesystem.Filesystem/ListDir", s.handleFSListDir)
	envd.HandleFunc("/filesystem.Filesystem/MakeDir", s.handleFSMakeDir)
	envd.HandleFunc("/filesystem.Filesystem/Move", s.handleFSMove)
	envd.HandleFunc("/filesystem.Filesystem/Remove", s.handleFSRemove)
	// The streaming WatchDir stays unimplemented (the SDK uses the polling
	// trio below — CreateWatcher/GetWatcherEvents/RemoveWatcher — via
	// WatchHandle; the streaming RPC is a low-level path).
	envd.HandleFunc("/filesystem.Filesystem/WatchDir", s.handleFSWatchDir)
	envd.HandleFunc("/filesystem.Filesystem/CreateWatcher", s.handleFSCreateWatcher)
	envd.HandleFunc("/filesystem.Filesystem/GetWatcherEvents", s.handleFSGetWatcherEvents)
	envd.HandleFunc("/filesystem.Filesystem/RemoveWatcher", s.handleFSRemoveWatcher)
	envd.HandleFunc("/files", s.handleFiles).Methods(http.MethodGet, http.MethodPost, http.MethodOptions)
	envd.NotFoundHandler = http.HandlerFunc(s.envdNotFound)

	// Signed file URLs at the daemon root (the SDK builds
	// new URL('/files', sandboxUrl) which strips the /e2b/envd prefix).
	r.HandleFunc("/files", s.handleSignedFiles).Methods(http.MethodGet, http.MethodPost, http.MethodOptions)

	// KIP-24 service exposure: reverse proxy into sandbox pods for ports
	// registered via `k8e sandbox expose` (authorized against the gateway's
	// expose registry). This HTTP surface is fronted by the Cilium Gateway
	// API (:80/:443), making exposed services reachable at
	// http(s)://<gateway>/k8e/expose/<session>/<port>/.
	r.PathPrefix("/k8e/expose/").HandlerFunc(s.handleExposeProxy)

	// Root health probe (CubeSandbox-style) for orchestrators and load
	// balancers; the envd health probe stays under /e2b/envd/health.
	r.HandleFunc("/health", func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{"status":"ok"}`))
	}).Methods(http.MethodGet)

	return s.timeoutLayers(r)
}

// registerControlRoutes wires the control-plane routes onto a router (used
// for both the root mount and the /e2b/api prefix mount). Auth is applied
// per-handler, NOT via router.Use(): the root router also hosts the envd
// and /files routes, and a router-level Use would leak control-plane auth
// onto them.
func registerControlRoutes(r *mux.Router, s *Server) {
	auth := func(h http.HandlerFunc) http.HandlerFunc {
		return func(w http.ResponseWriter, req *http.Request) {
			tenant, ok := s.acceptKey(credentialFromHeaders(req))
			if !ok {
				jsonWriter(w, http.StatusUnauthorized, errorBody(apiError(401, "invalid API key")))
				return
			}
			if tenant != "" {
				req = req.WithContext(contextWithTenant(req.Context(), tenant))
			}
			h(w, req)
		}
	}
	r.HandleFunc("/sandboxes", auth(s.handleCreate)).Methods(http.MethodPost)
	r.HandleFunc("/v2/sandboxes", auth(s.handleCreate)).Methods(http.MethodPost)
	r.HandleFunc("/sandboxes/{id}/connect", auth(s.handleConnect)).Methods(http.MethodPost)
	// SDK 2.x Sandbox.connect()/AsyncSandbox.connect() post to
	// /v2/sandboxes/{id}/connect (post_v_2_sandboxes_sandbox_id_connect);
	// without this alias every connect on a live sandbox 404s and the SDK
	// surfaces it as "Paused sandbox <id> not found". Same handler/auth.
	r.HandleFunc("/v2/sandboxes/{id}/connect", auth(s.handleConnect)).Methods(http.MethodPost)
	r.HandleFunc("/sandboxes/{id}", auth(s.handleGet)).Methods(http.MethodGet)
	r.HandleFunc("/sandboxes/{id}", auth(s.handleKill)).Methods(http.MethodDelete)
	r.HandleFunc("/sandboxes/{id}/timeout", auth(s.handleTimeout)).Methods(http.MethodPost)
	r.HandleFunc("/sandboxes/{id}/pause", auth(s.handlePause)).Methods(http.MethodPost)
	r.HandleFunc("/sandboxes/{id}/resume", auth(s.handleResume)).Methods(http.MethodPost)
	r.HandleFunc("/sandboxes/{id}/metrics", auth(s.handleMetrics)).Methods(http.MethodGet)
	r.HandleFunc("/v2/sandboxes", auth(s.handleList)).Methods(http.MethodGet)
	// KIP-31 M0 template registry endpoints: read-only, same auth and error
	// dialect as the rest of the control plane.
	r.HandleFunc("/v2/templates", auth(s.handleListTemplates)).Methods(http.MethodGet)
	r.HandleFunc("/templates/aliases/{alias}", auth(s.handleTemplateAlias)).Methods(http.MethodGet)
	// KIP-31 M4 lifecycle slice: tenant-scoped template delete (the CLI's
	// `template rm` drives it).
	r.HandleFunc("/v2/templates/{templateID}", auth(s.handleDeleteTemplate)).Methods(http.MethodDelete)
	// KIP-31 M1 build API. The file route carries both the GET (upload link,
	// API-key auth) and the PUT (the SDK's tar upload, signature auth — the
	// signed URL is the capability), so it is registered unwrapped and
	// dispatches itself.
	r.HandleFunc("/v3/templates", auth(s.handleCreateTemplate)).Methods(http.MethodPost)
	r.HandleFunc("/templates/{templateID}/files/{hash}", s.templateFileRoute).Methods(http.MethodGet, http.MethodPut)
	r.HandleFunc("/v2/templates/{templateID}/builds/{buildID}", auth(s.handleTriggerBuild)).Methods(http.MethodPost)
	r.HandleFunc("/templates/{templateID}/builds/{buildID}/status", auth(s.handleBuildStatus)).Methods(http.MethodGet)
	r.NotFoundHandler = http.HandlerFunc(s.controlNotFound)
}

// --- time-layered timeouts (CubeSandbox design) ---------------------------

// Timeouts for the e2b HTTP surface, layered like CubeSandbox's router
// budgets. The gateway RPCs they front are synchronous and can legitimately
// exceed the default; streaming paths (process Start/Connect, file
// download) must never be cut — they are excluded here.
const (
	// defaultRouteTimeout bounds ordinary control-plane RPCs: create (which
	// waits for a pod IP), get, list, kill, metrics.
	defaultRouteTimeout = 60 * time.Second
	// lifecycleRouteTimeout bounds pause/resume/connect — lifecycle
	// transitions can take seconds (snapshot restore / pod re-claim).
	lifecycleRouteTimeout = 120 * time.Second
	// longRouteTimeout is reserved for snapshot/rollback style operations
	// (CubeSandbox uses 240s); no such route exists yet.
	longRouteTimeout = 240 * time.Second
)

// timeoutLayers applies a per-route timeout budget based on the path,
// mirroring CubeSandbox's 30s/120s/240s router split (adapted: create is
// slow on K8s so the standard lane is 60s). Streaming paths are untouched.
func (s *Server) timeoutLayers(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		path := r.URL.Path
		// Streaming / long-lived paths: no artificial deadline.
		if strings.Contains(path, "/process.Process/") || strings.HasSuffix(path, "/files") && r.Method == http.MethodGet {
			next.ServeHTTP(w, r)
			return
		}
		budget := defaultRouteTimeout
		switch {
		case strings.HasSuffix(path, "/connect"), strings.HasSuffix(path, "/pause"), strings.HasSuffix(path, "/resume"):
			budget = lifecycleRouteTimeout
		case strings.Contains(path, "/snapshots"), strings.Contains(path, "/rollback"):
			budget = longRouteTimeout
		}
		ctx, cancel := context.WithTimeout(r.Context(), budget)
		defer cancel()
		next.ServeHTTP(w, r.WithContext(ctx))
	})
}

// Start serves HTTP until ctx is canceled.
func (s *Server) Start(ctx context.Context) error {
	srv := &http.Server{
		Addr:              s.Listen(),
		Handler:           s.Handle(),
		ReadHeaderTimeout: 30 * time.Second,
	}
	if s.gw == nil {
		return os.ErrInvalid
	}
	go s.gcLoop(ctx)
	errCh := make(chan error, 1)
	go func() {
		s.log("listening on %s (e2b api=/e2b/api envd=/e2b/envd files=/files)", s.Listen())
		errCh <- srv.ListenAndServe()
	}()
	select {
	case <-ctx.Done():
		shutdownCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		return srv.Shutdown(shutdownCtx)
	case err := <-errCh:
		return err
	}
}

// Listen returns the configured listen address.
func (s *Server) Listen() string { return s.listen }

// --- auth -----------------------------------------------------------------

// credentialFromHeaders extracts the control-plane credential, mirroring
// CubeSandbox's priority: Authorization: Bearer wins over X-API-Key.
func credentialFromHeaders(r *http.Request) string {
	if auth := r.Header.Get("Authorization"); strings.HasPrefix(auth, "Bearer ") {
		return stripE2BPrefix(strings.TrimPrefix(auth, "Bearer "))
	}
	if key := r.Header.Get("X-API-Key"); key != "" {
		return stripE2BPrefix(key)
	}
	if key := r.Header.Get("X-API-KEY"); key != "" {
		return stripE2BPrefix(key)
	}
	return ""
}

func (s *Server) acceptKey(bare string) (string, bool) {
	if bare == "" {
		return "", false
	}
	s.apiKeysMu.RLock()
	defer s.apiKeysMu.RUnlock()
	for _, k := range s.apiKeys {
		if constantTimeEqual(k, bare) {
			return s.apiKeyTenants[k], true
		}
	}
	return "", false
}

// ReplaceAPIKeys atomically replaces the accepted control-plane tokens.
// Each entry is normalized (trim + strip "e2b_"). Empty input means every
// control-plane request is rejected with 401 — same as an empty Config.APIKey.
func (s *Server) ReplaceAPIKeys(keys []string) {
	s.replaceAPIKeys(keys, nil)
}

// ReplaceAPIKeysWithTenants replaces the accepted tokens and their tenant
// bindings. The tenant map is keyed by the same normalized bare token; a token
// absent from the map is unbound (legacy shared-credential behaviour).
func (s *Server) ReplaceAPIKeysWithTenants(keys []string, tenants map[string]string) {
	s.replaceAPIKeys(keys, tenants)
}

func (s *Server) replaceAPIKeys(keys []string, tenants map[string]string) {
	normalized := normalizeKeyList(keys)
	s.apiKeysMu.Lock()
	s.apiKeys = normalized
	s.apiKeyTenants = tenants
	s.apiKeysMu.Unlock()
}

// constantTimeEqual compares two secrets without leaking their contents
// through timing.
//
// Both sides are hashed first, so the comparison always runs over two
// equal-length digests: a length mismatch between the presented and the
// expected secret is not observable. This is the same approach the envd
// token check uses (protocol.go, verifyEnvdToken), so both credential paths
// behave identically.
func constantTimeEqual(a, b string) bool {
	return hmac.Equal([]byte(sha256Hex(a)), []byte(sha256Hex(b)))
}

// envdKeyAuth guards the envd surface. /health stays open like real envd's —
// it is how isRunning() probes. Signed file requests may present the signed
// query instead of the header token (judged in the file handler itself).
func (s *Server) envdKeyAuth(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.HasSuffix(r.URL.Path, "/health") {
			next.ServeHTTP(w, r)
			return
		}
		if r.URL.Path == "/files" && r.URL.Query().Get("signature") != "" {
			// Signed-URL requests carry no token; the signature is verified
			// in the file handler after the sandbox is identified.
			next.ServeHTTP(w, r)
			return
		}
		sandboxID := r.Header.Get("E2b-Sandbox-Id")
		token := r.Header.Get("X-Access-Token")
		if sandboxID == "" || token == "" {
			jsonWriter(w, http.StatusUnauthorized, errorBody(connectError("unauthenticated", "invalid envd access token")))
			return
		}
		// Caller identity when the request presents one: the envd protocol
		// itself authenticates only with the access token, but a client that
		// also sends its control-plane API key lets the gate enforce the
		// issuance binding (token issued to caller X vs caller Y presenting
		// it). SDKs that omit the key skip this check — the binding is then
		// still enforced at mint time, where every issuer is authenticated.
		caller := ""
		if bare := credentialFromHeaders(r); bare != "" {
			if tenant, ok := s.acceptKey(bare); ok {
				caller = tenant
			}
		}
		if e := s.verifyEnvdAccess(sandboxID, token, caller); e != nil {
			jsonWriter(w, http.StatusUnauthorized, errorBody(e))
			return
		}
		ctx := withSandboxID(r.Context(), sandboxID)
		next.ServeHTTP(w, r.WithContext(ctx))
	})
}

// mintEnvdAccess issues the envd access token for a live session and records
// the issuance (issued-at + TTL + issuing caller) in the state store. Every
// control-plane path that returns a session view (create / connect / resume /
// idempotent reacquire) goes through here, so an SDK that reconnects always
// gets a fresh 24h window. The token value is the versioned v2 HMAC
// (protocol.go) — opaque to the SDK, gated server-side by the record.
func (s *Server) mintEnvdAccess(sandboxID, caller string) string {
	now := time.Now()
	s.registry.putEnvdToken(sandboxID, envdTokenRecord{
		IssuedAt:  now,
		ExpiresAt: now.Add(envdTokenTTL),
		Caller:    caller,
	})
	return envdTokenV2Value(s.signingSecret, sandboxID)
}

// verifyEnvdAccess gates one envd request. v2 tokens must match the HMAC AND
// a live, unexpired issuance record for exactly this sandbox id (and the
// issuing caller, when the request identifies itself). Legacy v1 tokens are
// dual-verified until envdV1GraceEnd: HMAC plus the sandbox id naming a live
// session — the stateless "works for any sandbox id, forever" replay is
// closed as far as possible without invalidating tokens already held by
// in-flight SDK clients.
func (s *Server) verifyEnvdAccess(sandboxID, token, caller string) *E2bError {
	if strings.HasPrefix(token, envdTokenPrefixV2) {
		if !verifyEnvdTokenV2(s.signingSecret, sandboxID, token) {
			return connectError("unauthenticated", "invalid envd access token")
		}
		rec, ok := s.registry.envdToken(sandboxID)
		if !ok {
			// No issuance record: the sandbox was destroyed (the record dies
			// with it), the record was never written, or the token predates
			// the gate. All are refusals — the token no longer stands alone.
			return connectError("unauthenticated", "envd access token is not valid for this sandbox")
		}
		if time.Now().After(rec.ExpiresAt) {
			return connectError("unauthenticated", "envd access token is expired; reconnect to obtain a new one")
		}
		if caller != "" && rec.Caller != "" && rec.Caller != caller {
			return connectError("unauthenticated", "envd access token was issued to a different caller")
		}
		return nil
	}

	// Legacy v1: HMAC first (cheap, no store hit for garbage).
	if !verifyEnvdToken(s.signingSecret, sandboxID, token) {
		return connectError("unauthenticated", "invalid envd access token")
	}
	if time.Now().After(envdV1GraceEnd) {
		return connectError("unauthenticated", "legacy envd access tokens are no longer accepted; reconnect to obtain a v2 token")
	}
	// The v1 binding: the sandbox id must name a session this layer knows
	// (an E2B-created sandbox here; any live session CRD in the embedded
	// CRD-backed store). A v1 token presented for an unknown sandbox id —
	// the old replay-anywhere flaw — is refused.
	if _, ok := s.registry.get(sandboxID); !ok {
		return connectError("unauthenticated", "envd access token is not valid for this sandbox")
	}
	return nil
}

// sandboxIDKey is the context key for the authenticated E2b-Sandbox-Id.
type sandboxIDKey struct{}

func withSandboxID(ctx context.Context, id string) context.Context {
	return context.WithValue(ctx, sandboxIDKey{}, id)
}

func sandboxIDOf(r *http.Request) string {
	if id, ok := r.Context().Value(sandboxIDKey{}).(string); ok {
		return id
	}
	return r.Header.Get("E2b-Sandbox-Id")
}

// resolveSigningSecret picks a stable signing secret: explicit env wins,
// then the server's sandbox CA key on the node, then a random per-process
// key (tokens die on restart, warned).
func resolveSigningSecret() string {
	if v := os.Getenv("K8E_E2B_SIGNING_SECRET"); v != "" {
		return v
	}
	for _, p := range []string{
		"/var/lib/k8e/server/tls/sandbox-ca.key",
		"/etc/k8e/tls/sandbox-ca.key",
	} {
		if b, err := os.ReadFile(p); err == nil && len(b) > 0 {
			return string(b)
		}
	}
	buf := make([]byte, 32)
	_, _ = rand.Read(buf)
	logrus.Warn("e2b: no signing secret configured (K8E_E2B_SIGNING_SECRET); using a random per-process key — envd tokens will not survive a restart")
	return hex.EncodeToString(buf)
}

// helpers ------------------------------------------------------------------

func (s *Server) controlNotFound(w http.ResponseWriter, r *http.Request) {
	jsonWriter(w, http.StatusNotFound, errorBody(apiError(404, "route "+r.Method+" "+r.URL.Path+" not found")))
}

func (s *Server) envdNotFound(w http.ResponseWriter, r *http.Request) {
	jsonWriter(w, http.StatusNotFound, errorBody(connectError("not_found", "route "+r.Method+" "+r.URL.Path+" not found")))
}

func (s *Server) writeControlError(w http.ResponseWriter, e *E2bError) {
	jsonWriter(w, e.StatusCode, errorBody(e))
}

func (s *Server) writeEnvdError(w http.ResponseWriter, e *E2bError) {
	jsonWriter(w, e.StatusCode, errorBody(e))
}

func normalizeEnvVars(raw map[string]string) map[string]string {
	if len(raw) == 0 {
		return nil
	}
	out := make(map[string]string, len(raw))
	for k, v := range raw {
		out[k] = v
	}
	return out
}

func sanitizeMetadata(meta map[string]string) map[string]string {
	out := map[string]string{}
	for k, v := range meta {
		if k == "name" {
			if !namePattern.MatchString(v) {
				continue
			}
		}
		out[k] = v
	}
	return out
}

var namePattern = regexp.MustCompile(`^[a-zA-Z0-9._-]{1,64}$`)
