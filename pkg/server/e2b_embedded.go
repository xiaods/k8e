package server

import (
	"context"
	"fmt"
	"os"
	"strings"
	"time"

	"github.com/sirupsen/logrus"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/dynamic"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/tools/clientcmd"

	"github.com/xiaods/k8e/pkg/daemons/config"
	"github.com/xiaods/k8e/pkg/sandbox/client"
	sandboxe2b "github.com/xiaods/k8e/pkg/sandbox/e2b"
)

const (
	e2bAPIKeySecretName = "sandbox-apikeys"
	e2bAPIKeyReload     = 30 * time.Second
)

// sandboxCACandidates are the paths where the sandbox gateway's CA pair is
// written (pkg/sandboxmatrix/controller.go tlsDir, which mirrors the server
// data dir's tls/). The same list resolveSigningSecret uses for the e2b
// signing key — the CA cert/key is the gateway's trust anchor and the
// embedded client mints its own client certificate from it so the dial
// passes full mTLS even when loopback LocalAuth is disabled.
var sandboxCACandidates = [][2]string{
	{"/var/lib/k8e/server/tls/sandbox-ca.crt", "/var/lib/k8e/server/tls/sandbox-ca.key"},
	{"/etc/k8e/tls/sandbox-ca.crt", "/etc/k8e/tls/sandbox-ca.key"},
}

// e2bCAWaitTimeout bounds the wait for the gateway's CA pair. The gateway
// goroutine (sandboxmatrix.Register) creates it in Start; the embedded e2b
// client dials the same process, so the wait is normally one poll.
var e2bCAWaitTimeout = 30 * time.Second

// runEmbeddedE2B starts the KIP-18 E2B-compatible HTTP server inside the
// k8e-server process (on by default; --disable-e2b to turn off). It dials
// the in-process sandbox gRPC gateway over loopback — the gateway is started
// by sandboxmatrix.Register on 127.0.0.1:<GRPCPort> — and serves the E2B HTTP
// surface on cfg.E2BListen (0.0.0.0:3676 by default). External exposure is
// exclusively via the Cilium Gateway API (HTTPRoute :80/:443 → host e2b,
// TCPRoute :50051 → host gateway).
//
// Multi-node consistency: the E2B bookkeeping (deadline, pause, metadata,
// idempotent-create name index) is persisted on the SandboxSession CRD via a
// CRD-backed state store, so every control-plane node reads the same state —
// no per-process maps that diverge when the Gateway API routes a request to
// a different node. kubeconfig supplies the dynamic client.
//
// Blocking: intended to run in its own goroutine; returns when ctx is
// cancelled (server shutdown).
func runEmbeddedE2B(ctx context.Context, cfg config.SandboxConfig, kubeconfig string) {
	if cfg.E2BListen == "" {
		cfg.E2BListen = "0.0.0.0:3676"
	}
	gatewayAddr := fmt.Sprintf("127.0.0.1:%d", cfg.GRPCPort)

	// The in-process gateway uses mTLS. The embedded client presents a client
	// certificate minted from the sandbox CA (whose key this same process
	// already holds), so the dial passes FULL mTLS verification — this is what
	// makes --sandbox-disable-local-auth safe: with it set, the gateway's
	// loopback exemption is off and a cert-less client would be rejected.
	// When the CA pair cannot be minted from (gateway not up yet, or its files
	// unreadable), fall back to the cert-less local client, which only works
	// while LocalAuth stays enabled.
	c, err := embeddedGatewayClient(gatewayAddr, cfg.DisableLocalAuth)
	if err != nil {
		logrus.Errorf("e2b (embedded): connect to local gateway %s: %v", gatewayAddr, err)
		return
	}
	defer c.Close()

	// Resolve the sandbox namespace once and thread it through the CRD state
	// store and every Secret read so the embedded e2b surface agrees with the
	// gateway/controller (--sandbox-namespace) instead of hardcoding
	// sandbox-matrix.
	namespace := cfg.Namespace
	if namespace == "" {
		namespace = config.DefaultSandboxNamespace
	}

	// CRD-backed state store for multi-node consistency.
	//
	// There is deliberately no fallback to the in-memory registry here. The
	// embedded server is the multi-node deployment: a per-process store would
	// make the E2B bookkeeping (deadline, auto-pause, the metadata.name
	// index) depend on which node the Gateway API happened to route a
	// request to, and would lose it on every restart. A server that cannot
	// reach the CRDs therefore does not serve the E2B surface at all - a
	// visible failure is better than a silent divergence.
	store, err := newEmbeddedStateStore(kubeconfig, namespace)
	if err != nil {
		logrus.Errorf("e2b (embedded): CRD state store unavailable (%v); the E2B surface is disabled "+
			"(the SandboxSession CRDs must be reachable, or start k8e-server with --disable-e2b)", err)
		return
	}

	staticKey := resolveEmbeddedAPIKey(cfg.E2BAPIKey)
	// KIP-31 M0: the template registry endpoints read the SandboxTemplate
	// CRDs. Best-effort: a registry that cannot be built leaves the endpoints
	// answering 503 while the rest of the E2B surface (and the create path's
	// gateway-side template resolution) keeps working.
	templates, err := sandboxe2b.NewTemplateRegistryFromConfig(sandboxe2b.TemplateRegistryOptions{
		Kubeconfig: kubeconfig,
		Namespace:  namespace,
	})
	if err != nil {
		logrus.Warnf("e2b (embedded): template registry unavailable (%v); /v2/templates answers 503", err)
		templates = nil
	}
	// KIP-31 M1: the build endpoints write SandboxTemplateBuild CRDs through
	// the same dynamic client. Best-effort like the registry: without it the
	// build endpoints answer 503 and the SDK's Template.build is unavailable,
	// while the rest of the surface keeps working.
	builds, err := newEmbeddedBuildStore(kubeconfig, namespace)
	if err != nil {
		logrus.Warnf("e2b (embedded): build store unavailable (%v); the template build API answers 503", err)
		builds = nil
	}
	srv := sandboxe2b.NewServer(sandboxe2b.Config{
		Listen:          cfg.E2BListen,
		Endpoint:        gatewayAddr,
		APIKey:          staticKey,
		DefaultCPUs:     1,
		DefaultMemoryMB: 512,
		DefaultDiskMB:   10 * 1024,
		StateStore:      store,
		Templates:       templates,
		Builds:          builds,
		Namespace:       namespace,
	}, sandboxe2b.GatewayFromClient(c))

	cache := &e2bAPIKeyCache{static: staticKey}
	applyE2BAPIKeys(ctx, srv, cache, kubeconfig, namespace)
	go reloadE2BAPIKeys(ctx, srv, cache, kubeconfig, namespace)

	if err := sandboxe2b.ValidateE2BAPIKey(staticKey); err != nil {
		logrus.Warnf("e2b (embedded): %v; official e2b SDK clients will not be able to authenticate — generate a hex key with `k8e sandbox-apikey create <name>` (pass the e2b_key field to the SDK)", err)
	}

	logrus.Infof("e2b (embedded): serving on %s via gateway %s (Gateway API fronted; state=%T)", cfg.E2BListen, gatewayAddr, store)
	if err := srv.Start(ctx); err != nil && ctx.Err() == nil {
		logrus.Errorf("e2b (embedded): %v", err)
	}
}

// resolveEmbeddedAPIKey prefers --e2b-apikey / K8E_E2B_APIKEY, then the
// shared sandbox CLI env K8E_SANDBOX_APIKEY so a single exported key works
// for `k8e sandbox`, standalone e2b-server, and the embedded surface.
func resolveEmbeddedAPIKey(configured string) string {
	if key := strings.TrimSpace(configured); key != "" {
		return key
	}
	return strings.TrimSpace(os.Getenv("K8E_SANDBOX_APIKEY"))
}

// embeddedGatewayClient builds the loopback gateway client for the embedded
// e2b server: a client certificate minted from the sandbox CA when the CA
// pair is available (waiting bounded for the gateway goroutine to write it),
// otherwise the legacy cert-less local client. localAuthDisabled only
// sharpens the log messages — with LocalAuth off the fallback client cannot
// authenticate, and the operator must see why the e2b surface is failing.
func embeddedGatewayClient(gatewayAddr string, localAuthDisabled bool) (*client.Client, error) {
	caCertFile, caKeyFile, ok := waitForSandboxCA(e2bCAWaitTimeout)
	if ok {
		cert, merr := client.MintLocalClientCert(caCertFile, caKeyFile)
		if merr == nil {
			c, cerr := client.NewLocalClientWithCert(gatewayAddr, caCertFile, cert)
			if cerr == nil {
				logrus.Infof("e2b (embedded): gateway client authenticated with a client cert minted from %s", caCertFile)
				return c, nil
			}
			merr = cerr
		}
		if localAuthDisabled {
			logrus.Errorf("e2b (embedded): client cert mint failed (%v) and --sandbox-disable-local-auth is set: the gateway rejects cert-less loopback clients, so the e2b surface cannot serve until the mint succeeds (restart to retry)", merr)
			return nil, merr
		}
		logrus.Warnf("e2b (embedded): client cert mint failed (%v); falling back to the cert-less loopback client (works only while LocalAuth is enabled)", merr)
	} else if localAuthDisabled {
		logrus.Errorf("e2b (embedded): sandbox CA not found and --sandbox-disable-local-auth is set: the gateway rejects cert-less loopback clients, so the e2b surface cannot serve until the gateway has written its CA (restart to retry)")
		return nil, fmt.Errorf("sandbox CA pair not found under the known tls dirs")
	} else {
		logrus.Warnf("e2b (embedded): sandbox CA not found after %s; falling back to the cert-less loopback client (works only while LocalAuth is enabled)", e2bCAWaitTimeout)
	}
	return client.NewClientWithEndpoint(gatewayAddr, "")
}

// waitForSandboxCA polls the known CA locations until both files exist or
// the timeout passes. The gateway creates the pair during its Start, which
// races this goroutine on boot.
func waitForSandboxCA(wait time.Duration) (caCertFile, caKeyFile string, ok bool) {
	deadline := time.Now().Add(wait)
	for {
		for _, pair := range sandboxCACandidates {
			if fileExists(pair[0]) && fileExists(pair[1]) {
				return pair[0], pair[1], true
			}
		}
		if !time.Now().Before(deadline) {
			return "", "", false
		}
		time.Sleep(250 * time.Millisecond)
	}
}

func fileExists(path string) bool {
	fi, err := os.Stat(path)
	return err == nil && !fi.IsDir()
}

// e2bAPIKeyCache is the last authoritative sandbox-apikeys snapshot. The
// reload loop inherits the startup snapshot so the first failed refresh
// cannot skip replacement and leave boot-time Secret tokens in the keyring.
type e2bAPIKeyCache struct {
	static    string
	snapshot  sandboxe2b.SecretKeySet
	haveCache bool
}

// refresh updates the snapshot when ok. On a failed read:
//   - no snapshot yet → apply=false (leave NewServer's static keyring)
//   - snapshot present → fail-closed for Secret-backed tokens (they may have
//     been deleted). Only the static --e2b-apikey remains until a successful
//     read. Expiry is still filtered via Active on the success path.
func (c *e2bAPIKeyCache) refresh(ok bool, set sandboxe2b.SecretKeySet, now time.Time) (keys []string, apply, droppedSecret bool) {
	if ok {
		c.snapshot = set
		c.haveCache = true
		return append([]string{c.static}, set.Active(now)...), true, false
	}
	if !c.haveCache {
		return nil, false, false
	}
	droppedSecret = !c.snapshot.Empty()
	c.snapshot = sandboxe2b.SecretKeySet{}
	c.haveCache = false
	return []string{c.static}, true, droppedSecret
}

func applyE2BAPIKeys(ctx context.Context, srv *sandboxe2b.Server, cache *e2bAPIKeyCache, kubeconfig, namespace string) {
	set, ok := loadSandboxAPIKeys(ctx, kubeconfig, namespace)
	keys, apply, _ := cache.refresh(ok, set, time.Now())
	if !apply {
		if cache.static == "" {
			logrus.Warnf("e2b (embedded): no --e2b-apikey / K8E_SANDBOX_APIKEY and sandbox-apikeys Secret not readable; official e2b SDK control-plane requests will be rejected (401) — run `k8e sandbox-apikey create <name>` and pass the e2b_key field to the SDK")
		}
		return
	}
	srv.ReplaceAPIKeysWithTenants(keys, cache.snapshot.Tenants(time.Now()))
	active := cache.snapshot.Active(time.Now())
	switch {
	case len(active) == 0 && cache.static == "":
		logrus.Warnf("e2b (embedded): no API keys configured; official e2b SDK control-plane requests will be rejected (401) — run `k8e sandbox-apikey create <name>` and pass the e2b_key field to the SDK")
	case len(active) > 0:
		logrus.Infof("e2b (embedded): accepting %d key(s) from sandbox-apikeys Secret (plus static=%t)", len(active), cache.static != "")
	}
}

func reloadE2BAPIKeys(ctx context.Context, srv *sandboxe2b.Server, cache *e2bAPIKeyCache, kubeconfig, namespace string) {
	ticker := time.NewTicker(e2bAPIKeyReload)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			set, ok := loadSandboxAPIKeys(ctx, kubeconfig, namespace)
			keys, apply, droppedSecret := cache.refresh(ok, set, time.Now())
			if !apply {
				continue
			}
			if droppedSecret {
				logrus.Warnf("e2b (embedded): sandbox-apikeys Secret unreadable; dropped cached Secret keys so a revoked token cannot stay authorized (static=%t)", cache.static != "")
			}
			srv.ReplaceAPIKeysWithTenants(keys, cache.snapshot.Tenants(time.Now()))
		}
	}
}

// loadSandboxAPIKeys reads the sandbox-apikeys Secret snapshot.
// ok=false means the snapshot is not authoritative (transient API error or
// corrupt payload); the caller fail-closes Secret-backed tokens. ok=true with
// an empty set is a real empty/missing Secret and may replace the keyring.
func loadSandboxAPIKeys(ctx context.Context, kubeconfig, namespace string) (sandboxe2b.SecretKeySet, bool) {
	restConfig, err := clientcmd.BuildConfigFromFlags("", kubeconfig)
	if err != nil {
		return sandboxe2b.SecretKeySet{}, false
	}
	k8s, err := kubernetes.NewForConfig(restConfig)
	if err != nil {
		return sandboxe2b.SecretKeySet{}, false
	}
	secret, err := k8s.CoreV1().Secrets(namespace).Get(ctx, e2bAPIKeySecretName, metav1.GetOptions{})
	if apierrors.IsNotFound(err) {
		return sandboxe2b.SecretKeySet{}, true
	}
	if err != nil {
		logrus.Debugf("e2b (embedded): sandbox-apikeys Secret: %v", err)
		return sandboxe2b.SecretKeySet{}, false
	}
	data, exists := secret.Data["keys.json"]
	if !exists {
		return sandboxe2b.SecretKeySet{}, true
	}
	parsed, err := sandboxe2b.ParseSecretKeys(data)
	if err != nil {
		logrus.Warnf("e2b (embedded): sandbox-apikeys keys.json corrupted: %v", err)
		return sandboxe2b.SecretKeySet{}, false
	}
	return parsed, true
}

// newEmbeddedStateStore builds the CRD-backed E2B state store for the
// embedded architecture. A nil return with a non-nil error means the store
// could not be constructed; the caller then does not serve the E2B surface.
func newEmbeddedStateStore(kubeconfig, namespace string) (sandboxe2b.StateStore, error) {
	return sandboxe2b.NewStateStore(sandboxe2b.StateStoreOptions{
		Kubeconfig: kubeconfig,
		Namespace:  namespace,
	})
}

// newEmbeddedBuildStore builds the CRD-backed KIP-31 M1 build store (the
// SandboxTemplateBuild CRDs the build endpoints write and the leader-gated
// build controller reconciles).
func newEmbeddedBuildStore(kubeconfig, namespace string) (sandboxe2b.BuildStore, error) {
	restConfig, err := clientcmd.BuildConfigFromFlags("", kubeconfig)
	if err != nil {
		return nil, err
	}
	dyn, err := dynamic.NewForConfig(restConfig)
	if err != nil {
		return nil, err
	}
	return sandboxe2b.NewBuildStore(dyn, namespace), nil
}
