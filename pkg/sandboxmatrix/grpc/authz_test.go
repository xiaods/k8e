package grpc

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"net"
	"testing"
	"time"

	pb "github.com/xiaods/k8e/pkg/sandboxmatrix/grpc/pb/sandbox/v1"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials"
	"google.golang.org/grpc/peer"
	"google.golang.org/grpc/status"
)

// certContext builds a context whose peer presents a client certificate with
// the given CommonName, as the mTLS transport would.
func certContext(cn string) context.Context {
	cert := &x509.Certificate{
		Subject:   pkix.Name{CommonName: cn},
		NotBefore: time.Now().Add(-time.Hour),
		NotAfter:  time.Now().Add(time.Hour),
	}
	ai := credentials.TLSInfo{State: tls.ConnectionState{PeerCertificates: []*x509.Certificate{cert}}}
	return peer.NewContext(context.Background(), &peer.Peer{
		Addr:     &net.TCPAddr{IP: net.ParseIP("203.0.113.7"), Port: 50051},
		AuthInfo: ai,
	})
}

func TestCallerTenantFromCertificate(t *testing.T) {
	s := &Server{}
	s.replaceAPIKeysAndTenants(
		map[string]string{"agent-a": "secret-a", "agent-b": "secret-b"},
		map[string]string{"agent-a": "acme"},
	)

	tenant, ok := s.callerTenant(certContext("agent-a"))
	if !ok || tenant != "acme" {
		t.Fatalf("bound key: got tenant %q, ok=%v; want acme,true", tenant, ok)
	}

	// A key with no tenant binding must not constrain the caller.
	if tenant, ok := s.callerTenant(certContext("agent-b")); ok {
		t.Fatalf("unbound key: got tenant %q, ok=true; want ok=false", tenant)
	}

	// A loopback peer (the embedded e2b server) has no certificate and no
	// tenant; it keeps full access.
	loopback := peer.NewContext(context.Background(), &peer.Peer{
		Addr: &net.TCPAddr{IP: net.ParseIP("127.0.0.1"), Port: 50051},
	})
	if tenant, ok := s.callerTenant(loopback); ok {
		t.Fatalf("loopback: got tenant %q, ok=true; want ok=false", tenant)
	}

	// The interceptor stashes the binding in the context for the handlers.
	ctx := s.withCallerTenant(certContext("agent-a"))
	if got, ok := callerTenantFromContext(ctx); !ok || got != "acme" {
		t.Fatalf("context tenant: got %q, ok=%v; want acme,true", got, ok)
	}
	if _, ok := callerTenantFromContext(context.Background()); ok {
		t.Fatal("no binding must report ok=false")
	}
}

func TestGetSessionTenantIsolation(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()
	if _, err := o.CreateSessionWithTTL(ctx, &pb.CreateSessionRequest{SessionId: "s-acme", TenantId: "acme"}, 0); err != nil {
		t.Fatalf("create: %v", err)
	}

	if _, err := o.getSession(contextWithCallerTenant(ctx, "acme"), "s-acme"); err != nil {
		t.Fatalf("same tenant must be allowed: %v", err)
	}
	// A different tenant gets NotFound, not PermissionDenied: it must not learn
	// that the session exists.
	if _, err := o.getSession(contextWithCallerTenant(ctx, "other"), "s-acme"); status.Code(err) != codes.NotFound {
		t.Fatalf("cross tenant: got %v, want NotFound", err)
	}
	// An unbound caller (loopback, or a key with no tenant) keeps full access.
	if _, err := o.getSession(ctx, "s-acme"); err != nil {
		t.Fatalf("unbound caller must be allowed: %v", err)
	}
}

func TestListSessionsTenantFilter(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()
	for _, s := range []struct{ id, tenant string }{
		{"s-acme", "acme"},
		{"s-other", "other"},
	} {
		if _, err := o.CreateSessionWithTTL(ctx, &pb.CreateSessionRequest{SessionId: s.id, TenantId: s.tenant}, 0); err != nil {
			t.Fatalf("create %s: %v", s.id, err)
		}
	}

	all, err := o.listSessions(ctx, sandboxNS, "all")
	if err != nil {
		t.Fatal(err)
	}
	if len(all) != 2 {
		t.Fatalf("unbound caller: got %d sessions, want 2", len(all))
	}

	scoped, err := o.listSessions(contextWithCallerTenant(ctx, "acme"), sandboxNS, "all")
	if err != nil {
		t.Fatal(err)
	}
	if len(scoped) != 1 || scoped[0].Name != "s-acme" {
		t.Fatalf("scoped caller: got %+v, want only s-acme", scoped)
	}
}

func TestCreateSessionTenantBinding(t *testing.T) {
	o := newTestOrchestrator()
	ctx := contextWithCallerTenant(context.Background(), "acme")

	// Omitted tenant: the bound tenant is applied.
	s, err := o.CreateSessionWithTTL(ctx, &pb.CreateSessionRequest{}, 0)
	if err != nil {
		t.Fatalf("create with omitted tenant: %v", err)
	}
	if s.Spec.TenantID != "acme" {
		t.Fatalf("session tenant: got %q, want acme", s.Spec.TenantID)
	}

	// Matching tenant: allowed.
	if _, err := o.CreateSessionWithTTL(ctx, &pb.CreateSessionRequest{TenantId: "acme"}, 0); err != nil {
		t.Fatalf("create with matching tenant: %v", err)
	}

	// Different tenant: rejected, so the caller cannot file a session under a
	// tenant it cannot see.
	if _, err := o.CreateSessionWithTTL(ctx, &pb.CreateSessionRequest{TenantId: "other"}, 0); status.Code(err) != codes.PermissionDenied {
		t.Fatalf("create with mismatched tenant: got %v, want PermissionDenied", err)
	}
}

func TestExposeServiceTenantIsolation(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()
	if _, err := o.CreateSessionWithTTL(ctx, &pb.CreateSessionRequest{SessionId: "s-acme", TenantId: "acme"}, 0); err != nil {
		t.Fatalf("create: %v", err)
	}

	acme := contextWithCallerTenant(ctx, "acme")
	resp, err := o.ExposeService(acme, "s-acme", 8080, "127.0.0.1", "http://gw.example.com")
	if err != nil {
		t.Fatalf("expose: %v", err)
	}
	if resp.Url == "" {
		t.Fatal("expected a URL")
	}

	// The idempotent fast path must enforce the tenant too: without the check a
	// caller from another tenant could retrieve the existing URL by session ID
	// and port.
	other := contextWithCallerTenant(ctx, "other")
	if _, err := o.ExposeService(other, "s-acme", 8080, "127.0.0.1", "http://gw.example.com"); status.Code(err) != codes.NotFound {
		t.Fatalf("cross-tenant idempotent expose: got %v, want NotFound", err)
	}
	// And it must not be able to list or clear the exposure.
	if list, err := o.ListExposed(other, "s-acme"); err != nil || len(list.Services) != 0 {
		t.Fatalf("cross-tenant list: got %+v, %v; want empty", list, err)
	}
	if unexpose, err := o.UnexposeService(other, "s-acme", 8080); err != nil || unexpose.Ok {
		t.Fatalf("cross-tenant unexpose: got %+v, %v; want ok=false", unexpose, err)
	}
	// The owner can still see it.
	if list, err := o.ListExposed(acme, "s-acme"); err != nil || len(list.Services) != 1 {
		t.Fatalf("owner list: got %+v, %v; want 1 service", list, err)
	}
}

func TestConfirmActionApprovalIDIsRandom(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()
	if _, err := o.CreateSessionWithTTL(ctx, &pb.CreateSessionRequest{SessionId: "s-1"}, 0); err != nil {
		t.Fatalf("create: %v", err)
	}

	a, err := o.ConfirmAction(ctx, &pb.ConfirmActionRequest{SessionId: "s-1", Action: "deploy"})
	if err != nil {
		t.Fatalf("confirm 1: %v", err)
	}
	b, err := o.ConfirmAction(ctx, &pb.ConfirmActionRequest{SessionId: "s-1", Action: "deploy"})
	if err != nil {
		t.Fatalf("confirm 2: %v", err)
	}
	if a.ApprovalId == b.ApprovalId {
		t.Fatalf("approval IDs must be unique, both were %q", a.ApprovalId)
	}
	if len(a.ApprovalId) <= len("approval-") {
		t.Fatalf("approval ID %q is too short to be a capability", a.ApprovalId)
	}
}

// TestApproveActionCrossTenantDenied verifies Approve gates on the approval's
// session like ConfirmAction does: Approve matches by approval ID only, so
// without the gate a second tenant could settle another tenant's confirmation
// flow. Approval IDs are bearer capabilities, so a denial is NotFound (the
// caller must not learn the approval exists) and consumes the approval.
func TestApproveActionCrossTenantDenied(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()
	if _, err := o.CreateSessionWithTTL(ctx, &pb.CreateSessionRequest{SessionId: "approve-acme", TenantId: "acme"}, 0); err != nil {
		t.Fatalf("create: %v", err)
	}

	foreign, err := o.ConfirmAction(ctx, &pb.ConfirmActionRequest{SessionId: "approve-acme", Action: "deploy"})
	if err != nil {
		t.Fatalf("register: %v", err)
	}
	if _, err := o.ApproveAction(contextWithCallerTenant(ctx, "other"), &pb.ApproveActionRequest{ApprovalId: foreign.ApprovalId, Approved: true}); err == nil {
		t.Fatal("cross-tenant approve: expected error, got success")
	} else if status.Code(err) != codes.NotFound {
		t.Fatalf("cross-tenant approve: got %v, want NotFound", err)
	}
	// The denied approval must be consumed: a leaked capability a second tenant
	// could reach has already leaked, so it must not survive for its owner.
	if _, err := o.ApproveAction(ctx, &pb.ApproveActionRequest{ApprovalId: foreign.ApprovalId, Approved: true}); err == nil {
		t.Fatal("consumed approval: expected NotFound, got success")
	}

	// The owner and an unbound caller may still approve their own approvals.
	owned, err := o.ConfirmAction(contextWithCallerTenant(ctx, "acme"), &pb.ConfirmActionRequest{SessionId: "approve-acme", Action: "deploy"})
	if err != nil {
		t.Fatalf("register owner: %v", err)
	}
	if _, err := o.ApproveAction(contextWithCallerTenant(ctx, "acme"), &pb.ApproveActionRequest{ApprovalId: owned.ApprovalId, Approved: true}); err != nil {
		t.Fatalf("owner approve: %v", err)
	}
	unbound, err := o.ConfirmAction(ctx, &pb.ConfirmActionRequest{SessionId: "approve-acme", Action: "deploy"})
	if err != nil {
		t.Fatalf("register unbound: %v", err)
	}
	if _, err := o.ApproveAction(ctx, &pb.ApproveActionRequest{ApprovalId: unbound.ApprovalId, Approved: true}); err != nil {
		t.Fatalf("unbound approve: %v", err)
	}

	// An approval for a session the caller cannot see is also refused when the
	// session exists but the approval predates a tenant binding change.
	stray, err := o.ConfirmAction(ctx, &pb.ConfirmActionRequest{SessionId: "approve-acme", Action: "deploy"})
	if err != nil {
		t.Fatalf("register stray: %v", err)
	}
	if _, err := o.ApproveAction(contextWithCallerTenant(ctx, "other"), &pb.ApproveActionRequest{ApprovalId: stray.ApprovalId}); status.Code(err) != codes.NotFound {
		t.Fatalf("stray approval: got %v, want NotFound", err)
	}
}

// TestGetPodIPCacheIsTenantGated verifies a cached pod IP is only served to a
// caller that may see the session: the cache is keyed by session ID, so without
// the gate a cached entry for tenant A would hand tenant B the sandboxd address
// behind every file/exec/transcript/events/process/terminal RPC.
func TestGetPodIPCacheIsTenantGated(t *testing.T) {
	s := newTestServer()
	ctx := context.Background()
	if _, err := s.orch.CreateSessionWithTTL(ctx, &pb.CreateSessionRequest{SessionId: "podip-acme", TenantId: "acme"}, 0); err != nil {
		t.Fatalf("create: %v", err)
	}
	stubSessionPodIP(ctx, t, s.orch, "podip-acme", "127.0.0.1")

	acme := contextWithCallerTenant(ctx, "acme")
	other := contextWithCallerTenant(ctx, "other")

	// Prime the cache as the owner.
	if ip, err := s.getPodIP(acme, "podip-acme"); err != nil || ip != "127.0.0.1" {
		t.Fatalf("owner getPodIP: got %q %v, want 127.0.0.1", ip, err)
	}
	s.podIPMu.Lock()
	_, cached := s.podIPCache["podip-acme"]
	s.podIPMu.Unlock()
	if !cached {
		t.Fatal("expected the pod IP to be cached after the owner lookup")
	}

	// A cached entry must not bypass ownership for another tenant.
	if _, err := s.getPodIP(other, "podip-acme"); status.Code(err) != codes.NotFound {
		t.Fatalf("cross-tenant cached getPodIP: got %v, want NotFound", err)
	}
	// ... while the owner still gets the fast path.
	if ip, err := s.getPodIP(acme, "podip-acme"); err != nil || ip != "127.0.0.1" {
		t.Fatalf("owner cached getPodIP: got %q %v, want 127.0.0.1", ip, err)
	}
	// ... and an unbound caller (loopback / key without tenant) keeps full access.
	if ip, err := s.getPodIP(ctx, "podip-acme"); err != nil || ip != "127.0.0.1" {
		t.Fatalf("unbound cached getPodIP: got %q %v, want 127.0.0.1", ip, err)
	}
	// A session the other tenant owns itself still resolves.
	if _, err := s.orch.CreateSessionWithTTL(ctx, &pb.CreateSessionRequest{SessionId: "podip-other", TenantId: "other"}, 0); err != nil {
		t.Fatalf("create other: %v", err)
	}
	stubSessionPodIP(ctx, t, s.orch, "podip-other", "127.0.0.2")
	if ip, err := s.getPodIP(other, "podip-other"); err != nil || ip != "127.0.0.2" {
		t.Fatalf("own-session getPodIP: got %q %v, want 127.0.0.2", ip, err)
	}
}
