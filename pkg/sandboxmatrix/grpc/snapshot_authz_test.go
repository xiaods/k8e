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
// single-tenant installs are unchanged. Each scenario runs against its own
// fixture on a fresh server and layer store.
func TestSnapshotRPCs_CrossTenantDenied(t *testing.T) {
	t.Run("tenant puts, gets and lists its own snapshot", func(t *testing.T) {
		f := newSnapshotAuthzFixture(t)
		mustSnapshotPut(t, f.s, f.acme, "snap-acme", f.layer)
		got := mustSnapshotGet(t, f.s, f.acme, "snap-acme")
		if len(got.Layers) != 1 || got.Layers[0] != f.layer {
			t.Fatalf("own snapshot layers: got %v, want [%s]", got.Layers, f.layer)
		}
		expectSnapshotList(t, f.s, f.acme, "snap-acme")
	})

	t.Run("cross-tenant get is denied", func(t *testing.T) {
		f := newSnapshotAuthzFixture(t)
		mustSnapshotPut(t, f.s, f.acme, "snap-acme", f.layer)
		// A second tenant cannot read the owner's snapshot.
		expectSnapshotGetCode(t, f.s, f.other, "snap-acme", codes.NotFound)
	})

	t.Run("cross-tenant overwrite does not clobber the owner", func(t *testing.T) {
		f := newSnapshotAuthzFixture(t)
		mustSnapshotPut(t, f.s, f.acme, "snap-acme", f.layer)
		// Overwriting under the same name must create the other tenant's own
		// snapshot, not clobber the owner's (a shared name is not a shared slot).
		mustSnapshotPut(t, f.s, f.other, "snap-acme", sandboxlayer.Digest([]byte("other layer")))
		got := mustSnapshotGet(t, f.s, f.acme, "snap-acme")
		if len(got.Layers) != 1 || got.Layers[0] != f.layer {
			t.Fatalf("acme manifest must be untouched, got %v", got.Layers)
		}
		// The two tenants occupy separate server-side namespaces: the manifest
		// files live under manifests/<tenant>/, never one overwriting the other.
		for _, tenant := range []string{"acme", "other"} {
			if _, err := os.Stat(filepath.Join(f.dir, "manifests", tenant, "snap-acme.json")); err != nil {
				t.Fatalf("manifest for tenant %s: %v", tenant, err)
			}
		}
	})

	t.Run("cross-tenant list sees only its own snapshots", func(t *testing.T) {
		f := newSnapshotAuthzFixture(t)
		mustSnapshotPut(t, f.s, f.acme, "snap-acme", f.layer)
		expectSnapshotList(t, f.s, f.other)
		expectSnapshotList(t, f.s, f.acme, "snap-acme")
	})

	t.Run("unbound caller keeps the legacy global view", func(t *testing.T) {
		f := newSnapshotAuthzFixture(t)
		ctx := context.Background()
		// An unbound caller keeps the legacy global view: root-level manifests
		// are the single-tenant set, and they are not hidden behind a namespace.
		mustSnapshotPut(t, f.s, ctx, "snap-global", f.layer)
		mustSnapshotGet(t, f.s, ctx, "snap-global")
		expectSnapshotList(t, f.s, ctx, "snap-global")
		// ... and a tenant-bound caller cannot reach that global namespace.
		expectSnapshotGetCode(t, f.s, f.acme, "snap-global", codes.NotFound)
	})
}

// snapshotAuthzFixture is the shared starting state for the cross-tenant
// snapshot scenarios: a server with the snapshot registry enabled, the acme
// and other caller contexts, and one published layer digest.
type snapshotAuthzFixture struct {
	s     *Server
	dir   string
	acme  context.Context
	other context.Context
	layer string
}

// newSnapshotAuthzFixture builds the fixture on a fresh server and layer
// store, so every scenario starts from the same state.
func newSnapshotAuthzFixture(t *testing.T) *snapshotAuthzFixture {
	t.Helper()
	s, _, dir := snapshotTestServer(t)
	return &snapshotAuthzFixture{
		s:     s,
		dir:   dir,
		acme:  contextWithCallerTenant(context.Background(), "acme"),
		other: contextWithCallerTenant(context.Background(), "other"),
		layer: sandboxlayer.Digest([]byte("snapshot layer")),
	}
}

// mustSnapshotPut publishes a snapshot, failing the test on error.
func mustSnapshotPut(t *testing.T, s *Server, ctx context.Context, name string, layers ...string) {
	t.Helper()
	if _, err := s.SnapshotPut(ctx, &pb.SnapshotPutRequest{Name: name, Layers: layers}); err != nil {
		t.Fatalf("put snapshot %q: %v", name, err)
	}
}

// mustSnapshotGet loads a snapshot, failing the test on error.
func mustSnapshotGet(t *testing.T, s *Server, ctx context.Context, name string) *pb.SnapshotGetResponse {
	t.Helper()
	got, err := s.SnapshotGet(ctx, &pb.SnapshotGetRequest{Name: name})
	if err != nil {
		t.Fatalf("get snapshot %q: %v", name, err)
	}
	return got
}

// expectSnapshotGetCode asserts SnapshotGet for name fails with the wanted code.
func expectSnapshotGetCode(t *testing.T, s *Server, ctx context.Context, name string, want codes.Code) {
	t.Helper()
	if _, err := s.SnapshotGet(ctx, &pb.SnapshotGetRequest{Name: name}); status.Code(err) != want {
		t.Fatalf("get snapshot %q: got %v, want %v", name, status.Code(err), want)
	}
}

// expectSnapshotList asserts SnapshotList returns exactly the wanted names.
func expectSnapshotList(t *testing.T, s *Server, ctx context.Context, want ...string) {
	t.Helper()
	list, err := s.SnapshotList(ctx, &pb.SnapshotListRequest{})
	if err != nil {
		t.Fatalf("list snapshots: %v", err)
	}
	if len(list.Names) != len(want) {
		t.Fatalf("list snapshots: got %v, want %v", list.Names, want)
	}
	for i := range want {
		if list.Names[i] != want[i] {
			t.Fatalf("list snapshots: got %v, want %v", list.Names, want)
		}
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
