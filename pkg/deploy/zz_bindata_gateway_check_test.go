package deploy

import (
	"bytes"
	"testing"
)

// TestSandboxGatewayAPIManifestsStaged verifies the sandbox Gateway API
// ingress manifest bundle is complete and staged with the KIP-21 loopback-
// safe advertise-IP bridge. 2.0: the E2B HTTP surface is gone; the Gateway
// fronts the sandbox gRPC gateway (:50051 TCPRoute) and the KIP-24 expose
// reverse proxy (:3676 HTTPRoutes).
func TestSandboxGatewayAPIManifestsStaged(t *testing.T) {
	for _, name := range []string{
		"sandbox-matrix/sandbox-gateway.yaml",
		"sandbox-matrix/gateway-api-crds.yaml",
	} {
		assetNonEmpty(t, name)
	}

	cilium := assetBytes(t, "cilium.yaml")
	assertContains(t, cilium, "gatewayAPI:", "cilium.yaml")
	assertContains(t, cilium, "enabled: true", "cilium.yaml")

	// The sandbox ingress manifest must bridge BOTH host-resident services
	// (sandbox HTTP :3676 expose proxy, sandbox gRPC :50051) into the
	// cluster via headless Service + discovery.k8s.io/v1 EndpointSlice —
	// both embed in the k8e-server host process; no Deployment, no legacy
	// core v1 Endpoints.
	gw := assetBytes(t, "sandbox-matrix/sandbox-gateway.yaml")
	assertAllContain(t, gw, "sandbox-gateway.yaml", []string{
		"sandbox-grpc-gateway",
		"gateway.networking.k8s.io/v1",
		"io.cilium/gateway-controller",
		"discovery.k8s.io/v1",
		"kind: TCPRoute",
		"sectionName: grpc",
		"port: 50051",
		"port: 3676",
		"/k8e/expose",
	})
	assertNoneContain(t, gw, "sandbox-gateway.yaml", []string{
		"kind: Deployment", "kind: Endpoints", "e2b",
	})
	// Only the sandbox-http slice is staged (KIP-30 M3.1); the gateway slice
	// is controller-owned, so its service-name label lives only in the
	// controller.
	assertContains(t, gw, "kubernetes.io/service-name: sandbox-http", "sandbox-gateway.yaml")
	assertContains(t, gw, "name: sandbox-grpc-gateway", "sandbox-gateway.yaml")
	assertCount(t, gw, "kind: EndpointSlice", 1, "sandbox-gateway.yaml")
	assertCount(t, gw, "addressType: IPv4", 1, "sandbox-gateway.yaml")

	// KIP-21: the sandbox-http EndpointSlice addresses must come from the
	// %{ADVERTISE_IP}% template (resolved at stage time to a routable host
	// address), and the manifest must never contain a literal loopback —
	// Kubernetes does not allow loopback endpoint addresses (unreachable
	// from pods).
	//
	// KIP-24 one-click expose: the third %{ADVERTISE_IP}% occurrence pins the
	// Gateway's LoadBalancer address (spec.addresses, type IPAddress) to the
	// same host private IP, and a fourth scopes the CiliumLoadBalancerIPPool
	// (/32) that LB-IPAM requires before it will actually assign that IP —
	// no MetalLB, no <pending> external-IP.
	assertCount(t, gw, "%{ADVERTISE_IP}%", 4, "sandbox-gateway.yaml")
	assertContains(t, gw, "type: IPAddress", "sandbox-gateway.yaml")
	assertContains(t, gw, "kind: CiliumLoadBalancerIPPool", "sandbox-gateway.yaml")
	assertNoneContain(t, gw, "sandbox-gateway.yaml", []string{"127.0.0.1", "::1"})

	// The sandbox namespace is operator-configurable (--sandbox-namespace), so
	// the manifest must be templated rather than pinned to sandbox-matrix.
	assertContains(t, gw, "namespace: %{SANDBOX_NAMESPACE}%", "sandbox-gateway.yaml")
	assertNoneContain(t, gw, "sandbox-gateway.yaml", []string{"namespace: sandbox-matrix"})

	// The CRD bundle must include TCPRoute (L4 passthrough listener).
	crds := assetBytes(t, "sandbox-matrix/gateway-api-crds.yaml")
	assertContains(t, crds, "tcproutes.gateway.networking.k8s.io", "gateway-api-crds.yaml")
}

func assetNonEmpty(t *testing.T, name string) {
	t.Helper()
	if len(assetBytes(t, name)) == 0 {
		t.Fatalf("Asset(%s) empty", name)
	}
}

func assetBytes(t *testing.T, name string) []byte {
	t.Helper()
	b, err := Asset(name)
	if err != nil {
		t.Fatalf("Asset(%s): %v", name, err)
	}
	return b
}

func assertContains(t *testing.T, content []byte, want, name string) {
	t.Helper()
	if !bytes.Contains(content, []byte(want)) {
		t.Fatalf("%s missing %q", name, want)
	}
}

func assertAllContain(t *testing.T, content []byte, name string, wants []string) {
	t.Helper()
	for _, want := range wants {
		assertContains(t, content, want, name)
	}
}

func assertNoneContain(t *testing.T, content []byte, name string, banned []string) {
	t.Helper()
	for _, b := range banned {
		if bytes.Contains(content, []byte(b)) {
			t.Fatalf("%s must not contain %q", name, b)
		}
	}
}

func assertCount(t *testing.T, content []byte, token string, want int, name string) {
	t.Helper()
	if n := bytes.Count(content, []byte(token)); n != want {
		t.Fatalf("%s must contain %q exactly %d times, got %d", name, token, want, n)
	}
}
