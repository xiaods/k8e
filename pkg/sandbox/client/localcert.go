package client

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"fmt"
	"math/big"
	"os"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials"

	pb "github.com/xiaods/k8e/pkg/sandboxmatrix/grpc/pb/sandbox/v1"
)

// Local gateway client variants for callers that live on the gateway's host
// (the embedded e2b server) or in its tests. Unlike newLocalClient — which
// trusts the sandbox CA but presents NO client certificate and therefore
// depends on the gateway's LocalAuth loopback exemption — the cert variants
// here present a leaf signed by the sandbox CA, so the peer passes full mTLS
// verification and no loopback exemption is needed.

// localClientCN is the common name stamped on locally-minted client
// certificates. The gateway's peerIdentity returns it as the peer's keyName:
// a non-local, non-revoked identity with full gateway access (no tenant
// binding — the same trust level the loopback exemption granted).
const localClientCN = "k8e-local-gateway-client"

// localClientCertTTLDays bounds a locally-minted client certificate. The
// holder is the server process itself, which also holds the CA key and
// re-mints on every start, so the TTL only needs to outlive one uptime; the
// long value keeps a months-long server from losing its embedded client
// mid-flight. Rotating the CA invalidates the leaf — a restart re-mints.
const localClientCertTTLDays = 3650

// MintLocalClientCert mints a client certificate for a local gateway caller,
// signed by the sandbox CA whose cert+key live at the given paths (the same
// pair the gateway itself uses, /var/lib/k8e/server/tls/sandbox-ca.{crt,key}
// by default). The caller presents it to pass full mTLS verification —
// including when the operator has disabled the gateway's loopback LocalAuth
// exemption with --sandbox-disable-local-auth.
func MintLocalClientCert(caCertFile, caKeyFile string) (tls.Certificate, error) {
	caPEM, err := os.ReadFile(caCertFile)
	if err != nil {
		return tls.Certificate{}, fmt.Errorf("read sandbox CA cert: %w", err)
	}
	keyPEM, err := os.ReadFile(caKeyFile)
	if err != nil {
		return tls.Certificate{}, fmt.Errorf("read sandbox CA key: %w", err)
	}
	caBlock, _ := pem.Decode(caPEM)
	if caBlock == nil {
		return tls.Certificate{}, fmt.Errorf("invalid CA cert PEM")
	}
	caCert, err := x509.ParseCertificate(caBlock.Bytes)
	if err != nil {
		return tls.Certificate{}, fmt.Errorf("parse CA cert: %w", err)
	}
	keyBlock, _ := pem.Decode(keyPEM)
	if keyBlock == nil {
		return tls.Certificate{}, fmt.Errorf("invalid CA key PEM")
	}
	caKey, err := x509.ParseECPrivateKey(keyBlock.Bytes)
	if err != nil {
		return tls.Certificate{}, fmt.Errorf("parse CA key: %w", err)
	}

	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return tls.Certificate{}, fmt.Errorf("generate client key: %w", err)
	}
	// Backdate by an hour, for the same reason as the gateway-issued client
	// certs: a clock that runs slightly fast must not see its own cert as
	// not-yet-valid during the handshake.
	tmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(time.Now().UnixNano()),
		Subject:               pkix.Name{CommonName: localClientCN, Organization: []string{"k8e"}},
		NotBefore:             time.Now().Add(-1 * time.Hour),
		NotAfter:              time.Now().Add(time.Duration(localClientCertTTLDays) * 24 * time.Hour),
		KeyUsage:              x509.KeyUsageDigitalSignature,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageClientAuth},
		BasicConstraintsValid: true,
		IsCA:                  false,
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, caCert, &key.PublicKey, caKey)
	if err != nil {
		return tls.Certificate{}, fmt.Errorf("create client cert: %w", err)
	}
	return tls.Certificate{
		Certificate: [][]byte{der, caCert.Raw},
		PrivateKey:  key,
		Leaf:        nil,
	}, nil
}

// NewLocalClientWithCert dials the local gateway presenting the given client
// certificate, trusting the sandbox CA at caCertFile for the server side of
// the handshake. Works with or without the gateway's LocalAuth exemption.
func NewLocalClientWithCert(endpoint, caCertFile string, cert tls.Certificate) (*Client, error) {
	caPEM, err := os.ReadFile(caCertFile)
	if err != nil {
		return nil, fmt.Errorf("sandbox client: read CA: %w", err)
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(caPEM) {
		return nil, fmt.Errorf("sandbox client: parse CA cert")
	}
	creds := credentials.NewTLS(loopbackTLSConfig(pool, cert))
	conn, err := grpc.NewClient(endpoint, append(dialOpts(), grpc.WithTransportCredentials(creds))...)
	if err != nil {
		return nil, dialErr(endpoint, err)
	}
	return &Client{SandboxServiceClient: pb.NewSandboxServiceClient(conn), conn: conn}, nil
}

// NewLocalClientWithCA dials the local gateway with CA trust but NO client
// certificate — the shape of the pre-cert embedded client. It only works
// while the gateway's LocalAuth loopback exemption is enabled (the default).
func NewLocalClientWithCA(endpoint, caCertFile string) (*Client, error) {
	caPEM, err := os.ReadFile(caCertFile)
	if err != nil {
		return nil, fmt.Errorf("sandbox client: read CA: %w", err)
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(caPEM) {
		return nil, fmt.Errorf("sandbox client: parse CA cert")
	}
	creds := credentials.NewTLS(loopbackTLSConfig(pool))
	conn, err := grpc.NewClient(endpoint, append(dialOpts(), grpc.WithTransportCredentials(creds))...)
	if err != nil {
		return nil, dialErr(endpoint, err)
	}
	return &Client{SandboxServiceClient: pb.NewSandboxServiceClient(conn), conn: conn}, nil
}
