package grpc

import (
	"context"
	"fmt"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
	"net"
	"path/filepath"
	"testing"
	"time"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	"github.com/xiaods/k8e/pkg/sandbox/client"
	pb "github.com/xiaods/k8e/pkg/sandboxmatrix/grpc/pb/sandbox/v1"
)

// freePort reserves an ephemeral port by binding :0 and closing; good enough
// for tests (Start re-checks liveness before binding).
func freePort(t *testing.T) int {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("freePort: %v", err)
	}
	port := ln.Addr().(*net.TCPAddr).Port
	ln.Close()
	return port
}

func waitForPort(t *testing.T, port int) {
	t.Helper()
	deadline := time.Now().Add(10 * time.Second)
	for time.Now().Before(deadline) {
		conn, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", port), 200*time.Millisecond)
		if err == nil {
			conn.Close()
			return
		}
		time.Sleep(50 * time.Millisecond)
	}
	t.Fatalf("gateway did not start listening on %d", port)
}

// TestTLSGatewayLoop verifies the full mTLS bootstrap + status path over a
// real gateway: server issues its sandbox CA + server cert, the client
// bootstraps via Login with a trusted CA and API key, then dials with mTLS.
// The read-only availability probe exercises the connect verification path.
func TestTLSGatewayLoop(t *testing.T) {
	certDir := t.TempDir()
	o := newTestOrchestrator()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	// Seed the sandbox-apikeys Secret so Login can authenticate (legacy flat format).
	keysJSON := []byte(`{"tls-test":"tls-test-key"}`)
	if _, err := o.k8s.CoreV1().Secrets(DefaultNamespace).Create(ctx, &corev1.Secret{
		ObjectMeta: metav1.ObjectMeta{Name: apiKeySecretName, Namespace: DefaultNamespace},
		Data:       map[string][]byte{"keys.json": keysJSON},
	}, metav1.CreateOptions{}); err != nil {
		t.Fatalf("seed api key secret: %v", err)
	}

	port := freePort(t)
	srv := NewServer(ServerConfig{
		K8s:               o.k8s,
		Dyn:               o.dynamic,
		CACertFile:        filepath.Join(certDir, "ca.crt"),
		CAKeyFile:         filepath.Join(certDir, "ca.key"),
		ServerCertFile:    filepath.Join(certDir, "server.crt"),
		ServerKeyFile:     filepath.Join(certDir, "server.key"),
		GRPCPort:          port,
		LocalAuth:         false,
		AdvertiseHostname: "localhost",
	})
	startErr := make(chan error, 1)
	go func() { startErr <- srv.Start(ctx) }()
	waitForPort(t, port)
	defer func() {
		cancel()
		select {
		case <-startErr:
		case <-time.After(5 * time.Second):
			t.Error("gateway did not stop after cancel")
		}
	}()

	// Client bootstrap into an isolated cert dir (never touch ~/.k8e/sandbox).
	t.Setenv("K8E_SANDBOX_CERT_DIR", filepath.Join(certDir, "client"))
	c, err := client.NewClientWithOptions(fmt.Sprintf("127.0.0.1:%d", port), "tls-test-key", client.ConnectOptions{CAFile: filepath.Join(certDir, "ca.crt")})
	if err != nil {
		t.Fatalf("client bootstrap: %v", err)
	}
	defer c.Close()

	probeCtx, probeCancel := context.WithTimeout(ctx, 5*time.Second)
	defer probeCancel()
	_, err = c.SandboxServiceClient.GetSession(probeCtx, &pb.GetSessionRequest{SessionId: "healthcheck-probe-noop"})
	if status.Code(err) != codes.NotFound {
		t.Fatalf("probe: expected NotFound, got %v", err)
	}
}

// startTestGateway boots a real gateway on an ephemeral port with the given
// config and returns the port plus a cancel func. The CA pair is created by
// the gateway's own Start, in certDir.
func startTestGateway(t *testing.T, certDir string, localAuth bool) (int, context.CancelFunc) {
	t.Helper()
	o := newTestOrchestrator()
	ctx, cancel := context.WithCancel(context.Background())
	port := freePort(t)
	srv := NewServer(ServerConfig{
		K8s:               o.k8s,
		Dyn:               o.dynamic,
		CACertFile:        filepath.Join(certDir, "ca.crt"),
		CAKeyFile:         filepath.Join(certDir, "ca.key"),
		ServerCertFile:    filepath.Join(certDir, "server.crt"),
		ServerKeyFile:     filepath.Join(certDir, "server.key"),
		GRPCPort:          port,
		LocalAuth:         localAuth,
		AdvertiseHostname: "localhost",
	})
	startErr := make(chan error, 1)
	go func() { startErr <- srv.Start(ctx) }()
	waitForPort(t, port)
	return port, func() {
		cancel()
		select {
		case <-startErr:
		case <-time.After(5 * time.Second):
			t.Error("gateway did not stop after cancel")
		}
	}
}

// probeSession dials the gateway with an already-built client and reports the
// status code of a read-only availability probe.
func probeSession(t *testing.T, c *client.Client) codes.Code {
	t.Helper()
	defer c.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_, err := c.SandboxServiceClient.GetSession(ctx, &pb.GetSessionRequest{SessionId: "healthcheck-probe-noop"})
	return status.Code(err)
}

// TestLocalAuthLoopbackWithoutCert pins the LocalAuth contract at the gateway
// level: with LocalAuth enabled (the default) a loopback client that trusts
// the sandbox CA but presents NO client certificate is accepted; with
// LocalAuth disabled (--sandbox-disable-local-auth) the same client is
// rejected with Unauthenticated before any handler runs.
func TestLocalAuthLoopbackWithoutCert(t *testing.T) {
	certDir := t.TempDir()

	// (a) LocalAuth=true: compat — the cert-less loopback client connects.
	port, stop := startTestGateway(t, certDir, true)
	c, err := client.NewLocalClientWithCA(fmt.Sprintf("127.0.0.1:%d", port), filepath.Join(certDir, "ca.crt"))
	if err != nil {
		t.Fatalf("local CA client: %v", err)
	}
	if code := probeSession(t, c); code != codes.NotFound {
		t.Fatalf("LocalAuth=true loopback without cert: want NotFound, got %v", code)
	}
	stop()

	// (b) LocalAuth=false: the same client is refused.
	certDir2 := t.TempDir()
	port2, stop2 := startTestGateway(t, certDir2, false)
	c2, err := client.NewLocalClientWithCA(fmt.Sprintf("127.0.0.1:%d", port2), filepath.Join(certDir2, "ca.crt"))
	if err != nil {
		t.Fatalf("local CA client: %v", err)
	}
	if code := probeSession(t, c2); code != codes.Unauthenticated {
		t.Fatalf("LocalAuth=false loopback without cert: want Unauthenticated, got %v", code)
	}
	stop2()
}

// TestLocalAuthDisabledAcceptsMintedClientCert is the preferred end state for
// issue #6: the embedded e2b client path. A client that mints its certificate
// from the sandbox CA (the pair the gateway itself just wrote) passes FULL
// mTLS verification — so the gateway can run with LocalAuth disabled without
// breaking local in-process callers.
func TestLocalAuthDisabledAcceptsMintedClientCert(t *testing.T) {
	certDir := t.TempDir()
	port, stop := startTestGateway(t, certDir, false)

	cert, err := client.MintLocalClientCert(
		filepath.Join(certDir, "ca.crt"), filepath.Join(certDir, "ca.key"))
	if err != nil {
		t.Fatalf("mint local client cert: %v", err)
	}
	c, err := client.NewLocalClientWithCert(fmt.Sprintf("127.0.0.1:%d", port), filepath.Join(certDir, "ca.crt"), cert)
	if err != nil {
		t.Fatalf("local cert client: %v", err)
	}
	if code := probeSession(t, c); code != codes.NotFound {
		t.Fatalf("LocalAuth=false with minted client cert: want NotFound, got %v", code)
	}
	stop()
}
