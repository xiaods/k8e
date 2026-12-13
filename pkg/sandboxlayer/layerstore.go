// Package sandboxlayer implements a content-addressed layer store for sandbox
// snapshots (KIP-16 M2 / issue #511).
//
// It mirrors the mechanism of ephemeral-sandbox's layerstack without copying
// its delivery form: SHA-256 content addressing, immutable layers, atomic
// staging+publish, manifest-based references, and lease-driven GC. The store is
// pure Go and file-backed, so it stays inside the single-binary constraint.
package sandboxlayer

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"

	"github.com/klauspost/compress/zstd"
)

// Store is a content-addressed layer store rooted at dir.
//
// Layout:
//
//	<dir>/layers/<sha256>            immutable published layers
//	<dir>/staging/                   temporary files before publish
//	<dir>/manifests/<name>.json      snapshot manifests referencing layers
//	<dir>/manifests/<tenant>/<name>  tenant-scoped manifests (KIP-30)
//
// Layers are content-addressed and therefore shared across tenants: a digest
// carries no cross-tenant information. Manifests are the reference layer, so a
// tenant-scoped Store (see Tenant) namespaces them per tenant.
type Store struct {
	dir string
	// manifestNS is the manifest namespace the store reads and writes. The
	// top-level store uses <dir>/manifests; a tenant view uses
	// <dir>/manifests/<tenant>. The layers/ and staging/ trees are always
	// shared.
	manifestNS string
}

// New opens (creating if needed) a layer store at dir.
func New(dir string) (*Store, error) {
	for _, sub := range []string{"layers", "staging", "manifests"} {
		if err := os.MkdirAll(filepath.Join(dir, sub), 0o700); err != nil {
			return nil, fmt.Errorf("layerstore mkdir %s: %w", sub, err)
		}
	}
	return &Store{dir: dir, manifestNS: filepath.Join(dir, "manifests")}, nil
}

// Tenant returns a view of s whose manifests live under manifests/<tenant>/. The
// view shares s's layers (content addressing dedups across tenants) but can only
// reach its own tenant's manifests, so one tenant can never read, overwrite or
// list another tenant's snapshots. Unbound callers (loopback, or an API key
// without a tenant) must use the store itself: its global view is the legacy
// single-tenant behavior.
func (s *Store) Tenant(tenant string) (*Store, error) {
	if err := validTenantName(tenant); err != nil {
		return nil, err
	}
	return &Store{dir: s.dir, manifestNS: filepath.Join(s.manifestRoot(), tenant)}, nil
}

// safeNameRe bounds any caller-controlled identifier that becomes a file or
// directory name inside the store: no path separators, no traversal, no leading
// dot. Manifest names and tenant identifiers both must match it, so a caller
// cannot escape its manifests namespace with "..", "/" or an absolute path.
var safeNameRe = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$`)

// validManifestName rejects a snapshot manifest name that could escape the
// manifests directory. SaveManifest/LoadManifest/DeleteManifest used to Join the
// caller-supplied name verbatim, so "../../tls/dynamic-cert" published a file
// outside the store.
func validManifestName(name string) error {
	if !safeNameRe.MatchString(name) {
		return fmt.Errorf("invalid manifest name %q: must match %s", name, safeNameRe)
	}
	return nil
}

// validTenantName rejects a tenant identifier that could escape the manifests
// root when used as a directory name.
func validTenantName(tenant string) error {
	if !safeNameRe.MatchString(tenant) {
		return fmt.Errorf("invalid tenant %q: must match %s", tenant, safeNameRe)
	}
	return nil
}

// ValidateManifestName is the exported form of validManifestName, so the gRPC
// gateway can reject the same names at its trust boundary (defense in depth).
func ValidateManifestName(name string) error { return validManifestName(name) }

// digestRe matches the only digest form the store publishes: 64 lowercase hex
// characters (sha256, see Digest).
var digestRe = regexp.MustCompile(`^[a-f0-9]{64}$`)

// isValidDigest reports whether d is a store-published digest. Caller-supplied
// digests become file names through layerPath, so anything but the published
// form is refused: "../../../etc/k8e/server/tls/dynamic-cert.json" must never be
// read as a layer or folded into a published manifest.
func isValidDigest(d string) bool {
	return d != "" && d == filepath.Base(d) && digestRe.MatchString(d)
}

// IsValidDigest is the exported form of isValidDigest, so the gRPC gateway can
// reject the same digests at its trust boundary (defense in depth).
func IsValidDigest(d string) bool { return isValidDigest(d) }

// Digest returns the hex sha256 of b.
func Digest(b []byte) string {
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}

// Put stages content and publishes it atomically under its sha256. Idempotent:
// publishing an existing digest is a no-op. The layer is stored zstd-compressed
// (content-addressed by the UNCOMPRESSED digest, like OCI registries) so
// dedup works on content and disk usage stays compact. The file is fsync'd
// before rename so a crash never leaves a torn layer under the final name.
func (s *Store) Put(content []byte) (string, error) {
	digest := Digest(content)
	layerPath := s.layerPath(digest)
	if _, err := os.Stat(layerPath); err == nil {
		return digest, nil // already present
	}

	compressed := compress(content)
	tmp, err := os.CreateTemp(s.stagingDir(), "layer-")
	if err != nil {
		return "", fmt.Errorf("layerstore stage: %w", err)
	}
	tmpName := tmp.Name()
	defer os.Remove(tmpName) // no-op after successful rename

	if _, err := tmp.Write(compressed); err != nil {
		tmp.Close() //nolint:errcheck
		return "", fmt.Errorf("layerstore write: %w", err)
	}
	if err := tmp.Sync(); err != nil {
		tmp.Close() //nolint:errcheck
		return "", fmt.Errorf("layerstore fsync: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return "", fmt.Errorf("layerstore close: %w", err)
	}
	if err := os.Rename(tmpName, layerPath); err != nil {
		return "", fmt.Errorf("layerstore publish: %w", err)
	}
	return digest, nil
}

// Has reports whether a layer with digest exists.
func (s *Store) Has(digest string) bool {
	if !isValidDigest(digest) {
		return false
	}
	_, err := os.Stat(s.layerPath(digest))
	return err == nil
}

// PutChunks splits content into fixed-size chunks and stores each as a layer,
// returning the ordered digest list. Chunks dedup across calls, so snapshots
// sharing identical chunks reference the same layer (Delta-friendly).
func (s *Store) PutChunks(content []byte, chunkSize int) ([]string, error) {
	if chunkSize <= 0 {
		chunkSize = 4 * 1024 * 1024
	}
	var digests []string
	for start := 0; start < len(content); start += chunkSize {
		end := start + chunkSize
		if end > len(content) {
			end = len(content)
		}
		d, err := s.Put(content[start:end])
		if err != nil {
			return nil, err
		}
		digests = append(digests, d)
	}
	if len(content) == 0 {
		// Empty workspace: store one empty layer so the manifest is non-empty.
		d, err := s.Put(nil)
		if err != nil {
			return nil, err
		}
		digests = append(digests, d)
	}
	return digests, nil
}

// Assemble concatenates layer contents in digest order, reconstructing the
// original payload (each layer decompressed transparently).
func (s *Store) Assemble(digests []string) ([]byte, error) {
	var out []byte
	for _, d := range digests {
		b, err := s.Get(d)
		if err != nil {
			return nil, fmt.Errorf("layerstore assemble %s: %w", d, err)
		}
		out = append(out, b...)
	}
	return out, nil
}

// Get returns the (decompressed) layer content for digest.
func (s *Store) Get(digest string) ([]byte, error) {
	if !isValidDigest(digest) {
		return nil, fmt.Errorf("layerstore get %s: not a valid digest", digest)
	}
	b, err := os.ReadFile(s.layerPath(digest))
	if err != nil {
		return nil, fmt.Errorf("layerstore get %s: %w", digest, err)
	}
	return decompress(b)
}

// Manifest is a content-addressed snapshot: an ordered list of layer digests
// whose concatenation reconstructs the workspace.
type Manifest struct {
	SchemaVersion int      `json:"schema_version"`
	Layers        []string `json:"layers"`
}

// ManifestVersion is the current manifest schema.
const ManifestVersion = 1

// SquashThreshold is the max layers a manifest may hold before SaveManifest
// squashes it into a single consolidated layer (mirrors ephemeral-sandbox's
// squash_at_n_layers). Bounds manifest size and restore cost.
const SquashThreshold = 32

// SaveManifest writes a manifest under manifests/<name>.json (atomic: tmp +
// rename). Layers referenced by any saved manifest are protected from GC.
// When the layer count exceeds SquashThreshold, the layers are squashed into
// one consolidated layer first (KIP-16 M2 autosquash).
func (s *Store) SaveManifest(name string, layers []string) error {
	// The name and every layer digest become file names in the store, so they
	// are validated before anything is written: a traversal name or digest
	// would publish or read files outside the store tree.
	if err := validManifestName(name); err != nil {
		return err
	}
	for _, d := range layers {
		if !isValidDigest(d) {
			return fmt.Errorf("layerstore manifest %s: invalid layer digest %q", name, d)
		}
	}
	if len(layers) > SquashThreshold {
		consolidated, err := s.squash(layers)
		if err != nil {
			return err
		}
		layers = []string{consolidated}
	}
	m := Manifest{SchemaVersion: ManifestVersion, Layers: layers}
	b, err := json.Marshal(m)
	if err != nil {
		return err
	}
	// A tenant view's manifests dir may not exist yet; the root store's always
	// does (created by New), and MkdirAll is a no-op then.
	if err := os.MkdirAll(s.manifestDir(), 0o700); err != nil {
		return fmt.Errorf("layerstore manifests dir: %w", err)
	}
	tmp, err := os.CreateTemp(s.manifestDir(), "manifest-")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	defer os.Remove(tmpName)
	if _, err := tmp.Write(b); err != nil {
		tmp.Close() //nolint:errcheck
		return err
	}
	if err := tmp.Sync(); err != nil {
		tmp.Close() //nolint:errcheck
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	return os.Rename(tmpName, filepath.Join(s.manifestDir(), name+".json"))
}

// LoadManifest reads a manifest by name.
func (s *Store) LoadManifest(name string) (*Manifest, error) {
	if err := validManifestName(name); err != nil {
		return nil, err
	}
	b, err := os.ReadFile(filepath.Join(s.manifestDir(), name+".json"))
	if err != nil {
		return nil, fmt.Errorf("layerstore manifest %s: %w", name, err)
	}
	var m Manifest
	if err := json.Unmarshal(b, &m); err != nil {
		return nil, fmt.Errorf("layerstore manifest %s: %w", name, err)
	}
	return &m, nil
}

// DeleteManifest removes a manifest by name, releasing its layers for GC.
func (s *Store) DeleteManifest(name string) error {
	if err := validManifestName(name); err != nil {
		return err
	}
	return os.Remove(filepath.Join(s.manifestDir(), name+".json"))
}

// ListManifests returns manifest names (sorted) in this store's namespace. A
// tenant view whose namespace does not exist yet reports an empty list: no
// snapshots have been published for that tenant.
func (s *Store) ListManifests() ([]string, error) {
	entries, err := os.ReadDir(s.manifestDir())
	if err != nil {
		if os.IsNotExist(err) {
			return nil, nil
		}
		return nil, err
	}
	var names []string
	for _, e := range entries {
		if e.IsDir() {
			continue
		}
		names = append(names, trimExt(e.Name()))
	}
	sort.Strings(names)
	return names, nil
}

// Delta computes which layers of want are missing from have. Useful for
// incremental transfer: only the returned layers need to be sent/restored.
func Delta(have, want *Manifest) []string {
	present := make(map[string]bool, len(have.Layers))
	for _, d := range have.Layers {
		present[d] = true
	}
	var missing []string
	for _, d := range want.Layers {
		if !present[d] {
			missing = append(missing, d)
		}
	}
	return missing
}

// GC removes layers not referenced by any saved manifest (lease-driven: a
// snapshot's layers are its lease). Returns the number of bytes removed.
func (s *Store) GC() (int64, error) {
	referenced := s.referencedLayers()

	entries, err := os.ReadDir(s.layerDir())
	if err != nil {
		return 0, err
	}
	var removed int64
	for _, e := range entries {
		if e.IsDir() {
			continue
		}
		name := e.Name()
		if referenced[name] {
			continue
		}
		if removedBytes, err := s.removeLayer(e, name); err == nil {
			removed += removedBytes
		}
	}
	return removed, nil
}

// referencedLayers returns the set of layer digests leased by saved manifests,
// in EVERY namespace: the root store plus every tenant view. GC runs against
// the shared layers/ tree, so a layer referenced by any tenant's manifest must
// survive it.
func (s *Store) referencedLayers() map[string]bool {
	referenced := map[string]bool{}
	_ = filepath.WalkDir(s.manifestRoot(), func(path string, d fs.DirEntry, err error) error {
		if err != nil || d.IsDir() || !strings.HasSuffix(path, ".json") {
			return nil
		}
		b, err := os.ReadFile(path)
		if err != nil {
			return nil
		}
		var m Manifest
		if err := json.Unmarshal(b, &m); err != nil {
			return nil
		}
		for _, l := range m.Layers {
			referenced[l] = true
		}
		return nil
	})
	return referenced
}

// removeLayer deletes one unreferenced layer entry, returning its size.
func (s *Store) removeLayer(e os.DirEntry, name string) (int64, error) {
	info, err := e.Info()
	if err != nil {
		return 0, err
	}
	if err := os.Remove(filepath.Join(s.layerDir(), name)); err != nil {
		return 0, err
	}
	return info.Size(), nil
}

// SizeBytes returns total bytes of all stored layers (for status surfacing).
func (s *Store) SizeBytes() (int64, error) {
	entries, err := os.ReadDir(s.layerDir())
	if err != nil {
		return 0, err
	}
	var total int64
	for _, e := range entries {
		if info, err := e.Info(); err == nil {
			total += info.Size()
		}
	}
	return total, nil
}

func (s *Store) layerDir() string { return filepath.Join(s.dir, "layers") }
func (s *Store) stagingDir() string {
	return filepath.Join(s.dir, "staging")
}

// manifestRoot is the top-level manifests directory tree, independent of which
// namespace this store reads and writes.
func (s *Store) manifestRoot() string {
	return filepath.Join(s.dir, "manifests")
}
func (s *Store) manifestDir() string {
	return s.manifestNS
}
func (s *Store) layerPath(digest string) string {
	return filepath.Join(s.layerDir(), digest)
}

// squash consolidates layers into a single layer containing their
// concatenated (decompressed) content. Used by autosquash to bound manifest
// growth; the original layers become unreferenced and are reclaimed by GC.
func (s *Store) squash(layers []string) (string, error) {
	var out []byte
	for _, d := range layers {
		b, err := s.Get(d)
		if err != nil {
			return "", fmt.Errorf("layerstore squash get %s: %w", d, err)
		}
		out = append(out, b...)
	}
	digest, err := s.Put(out)
	if err != nil {
		return "", fmt.Errorf("layerstore squash put: %w", err)
	}
	return digest, nil
}

func trimExt(name string) string {
	for i := len(name) - 1; i >= 0; i-- {
		if name[i] == '.' {
			return name[:i]
		}
	}
	return name
}

// compress zstd-compresses layer content. The digest stays the sha256 of the
// UNCOMPRESSED bytes so dedup is content-based (OCI-style).
func compress(content []byte) []byte {
	enc, err := zstd.NewWriter(nil)
	if err != nil {
		return content // never fail a store on compression
	}
	defer enc.Close()
	return enc.EncodeAll(content, nil)
}

// decompress restores a layer stored zstd-compressed. Falls back to raw bytes
// for layers written by older (uncompressed) versions.
func decompress(b []byte) ([]byte, error) {
	dec, err := zstd.NewReader(nil)
	if err != nil {
		return b, nil
	}
	defer dec.Close()
	out, err := dec.DecodeAll(b, nil)
	if err != nil {
		// Not a valid zstd frame — treat as legacy uncompressed layer.
		return b, nil
	}
	return out, nil
}
