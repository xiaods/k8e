package grpc

import (
	"context"
	"os"
	"path/filepath"
	"testing"

	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"

	"github.com/xiaods/k8e/pkg/sandboxlayer"
	pb "github.com/xiaods/k8e/pkg/sandboxmatrix/grpc/pb/sandbox/v1"
)

// snapshotTestServer returns a Server with the server-side snapshot registry
// enabled on a temporary layer store, plus the store's root directory.
func snapshotTestServer(t *testing.T) (*Server, *sandboxlayer.Store, string) {
	t.Helper()
	dir := t.TempDir()
	ls, err := sandboxlayer.New(dir)
	if err != nil {
		t.Fatalf("layerstore: %v", err)
	}
	s := newTestServer()
	s.layerStore = ls
	return s, ls, dir
}

// TestSnapshotRPCs_CrossTenantDenied verifies the server-side snapshot registry
// is scoped by the caller's tenant (KIP-30 principle 6): a bound caller may only
// put, get, overwrite and list its own tenant's snapshots. Unbound callers
// (loopback / keys without a tenant) keep the legacy global view, so
// single-tenant installs are unchanged.
func TestSnapshotRPCs_CrossTenantDenied(t *testing.T) {
	s, _, dir := snapshotTestServer(t)
	ctx := context.Background()
	acme := contextWithCallerTenant(ctx, "acme")
	other := contextWithCallerTenant(ctx, "other")

	layer := sandboxlayer.Digest([]byte("snapshot layer"))
	if _, err := s.SnapshotPut(acme, &pb.SnapshotPutRequest{Name: "snap-acme", Layers: []string{layer}}); err != nil {
		t.Fatalf("put as acme: %v", err)
	}

	// The owner sees its snapshot; a second tenant neither reads nor lists it.
	if _, err := s.SnapshotGet(acme, &pb.SnapshotGetRequest{Name: "snap-acme"}); err != nil {
		t.Fatalf("get as acme: %v", err)
	}
	if _, err := s.SnapshotGet(other, &pb.SnapshotGetRequest{Name: "snap-acme"}); status.Code(err) != codes.NotFound {
		t.Fatalf("get as other: got %v, want NotFound", err)
	}
	if list, err := s.SnapshotList(other, &pb.SnapshotListRequest{}); err != nil || len(list.Names) != 0 {
		t.Fatalf("list as other: got %v err=%v, want empty", list.Names, err)
	}
	if list, err := s.SnapshotList(acme, &pb.SnapshotListRequest{}); err != nil || len(list.Names) != 1 || list.Names[0] != "snap-acme" {
		t.Fatalf("list as acme: got %v err=%v, want only snap-acme", list.Names, err)
	}

	// Overwriting under the same name must create the other tenant's own
	// snapshot, not clobber the owner's (a shared name is not a shared slot).
	if _, err := s.SnapshotPut(other, &pb.SnapshotPutRequest{Name: "snap-acme", Layers: []string{sandboxlayer.Digest([]byte("other layer"))}}); err != nil {
		t.Fatalf("put as other: %v", err)
	}
	got, err := s.SnapshotGet(acme, &pb.SnapshotGetRequest{Name: "snap-acme"})
	if err != nil {
		t.Fatalf("get as acme after other put: %v", err)
	}
	if len(got.Layers) != 1 || got.Layers[0] != layer {
		t.Fatalf("acme manifest must be untouched, got %v", got.Layers)
	}

	// The two tenants occupy separate server-side namespaces: the manifest
	// files live under manifests/<tenant>/, never one overwriting the other.
	for _, tenant := range []string{"acme", "other"} {
		if _, err := os.Stat(filepath.Join(dir, "manifests", tenant, "snap-acme.json")); err != nil {
			t.Fatalf("manifest for tenant %s: %v", tenant, err)
		}
	}

	// An unbound caller keeps the legacy global view: root-level manifests are
	// the single-tenant set, and they are not hidden behind a namespace.
	if _, err := s.SnapshotPut(ctx, &pb.SnapshotPutRequest{Name: "snap-global", Layers: []string{layer}}); err != nil {
		t.Fatalf("put unbound: %v", err)
	}
	if _, err := s.SnapshotGet(ctx, &pb.SnapshotGetRequest{Name: "snap-global"}); err != nil {
		t.Fatalf("get unbound: %v", err)
	}
	if list, err := s.SnapshotList(ctx, &pb.SnapshotListRequest{}); err != nil || len(list.Names) != 1 || list.Names[0] != "snap-global" {
		t.Fatalf("list unbound: got %v err=%v, want only snap-global", list.Names, err)
	}
	// ... and a tenant-bound caller cannot reach that global namespace.
	if _, err := s.SnapshotGet(acme, &pb.SnapshotGetRequest{Name: "snap-global"}); status.Code(err) != codes.NotFound {
		t.Fatalf("tenant must not reach the unbound global namespace: got %v, want NotFound", err)
	}
}

// TestSnapshotPut_RejectsTraversalName verifies the gateway, the trust
// boundary, rejects a snapshot name that would escape the store's manifests
// tree (defense in depth over the store's own validation).
func TestSnapshotPut_RejectsTraversalName(t *testing.T) {
	s, _, dir := snapshotTestServer(t)
	ctx := context.Background()
	layer := sandboxlayer.Digest([]byte("layer"))

	for _, name := range []string{
		"../../tls/dynamic-cert",
		"../layers",
		"a/b",
		"..",
		".hidden",
		"",
	} {
		_, err := s.SnapshotPut(ctx, &pb.SnapshotPutRequest{Name: name, Layers: []string{layer}})
		if status.Code(err) != codes.InvalidArgument {
			t.Fatalf("put %q: got %v, want InvalidArgument", name, err)
		}
		// The name must not be usable to read a foreign snapshot either.
		if _, err := s.SnapshotGet(ctx, &pb.SnapshotGetRequest{Name: name}); status.Code(err) != codes.NotFound {
			t.Fatalf("get %q: got %v, want NotFound", name, err)
		}
	}

	// Nothing may have been published outside the manifests/ tree: the store
	// root stays layers/, staging/, manifests/ (plus tenant namespaces).
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatalf("read store root: %v", err)
	}
	for _, e := range entries {
		if e.IsDir() && (e.Name() == "tls" || e.Name() == "etc") {
			t.Fatalf("traversal escaped the store: found directory %q", e.Name())
		}
	}
}

// TestSnapshotPut_RejectsTraversalDigest verifies only published sha256
// digests may be published into a manifest: the digest becomes a file name, so
// an arbitrary path would fold an outside file into the snapshot.
func TestSnapshotPut_RejectsTraversalDigest(t *testing.T) {
	s, _, dir := snapshotTestServer(t)
	ctx := context.Background()

	// A file outside the layers/ tree the digest used to resolve to.
	target := filepath.Join(dir, "etc", "k8e", "server", "tls", "dynamic-cert.json")
	if err := os.MkdirAll(filepath.Dir(target), 0o700); err != nil {
		t.Fatalf("mkdir: %v", err)
	}
	if err := os.WriteFile(target, []byte(`{"key":"server-ca"}`), 0o600); err != nil {
		t.Fatalf("write target: %v", err)
	}

	for _, digest := range []string{
		"../../../etc/k8e/server/tls/dynamic-cert.json",
		"../../tls/dynamic-cert.json",
		"not-a-digest",
		"",
	} {
		_, err := s.SnapshotPut(ctx, &pb.SnapshotPutRequest{Name: "snap-bad", Layers: []string{digest}})
		if status.Code(err) != codes.InvalidArgument {
			t.Fatalf("put layer %q: got %v, want InvalidArgument", digest, err)
		}
	}
	if resp, err := s.SnapshotList(ctx, &pb.SnapshotListRequest{}); err != nil || len(resp.Names) != 0 {
		t.Fatalf("no snapshot must have been published, got %v err=%v", resp.Names, err)
	}
	// The file above the store tree was never read or published.
	if b, err := os.ReadFile(target); err != nil || string(b) != `{"key":"server-ca"}` {
		t.Fatalf("outside file must be untouched: %q err=%v", b, err)
	}
}
