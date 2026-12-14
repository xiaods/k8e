package e2b

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/gorilla/mux"

	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/client-go/dynamic"

	sandboxv1 "github.com/xiaods/k8e/pkg/sandboxmatrix/api/v1alpha1"
)

// KIP-31 M1 build API (§5, §6.1): the four endpoints the unmodified E2B
// SDK's Template.build flow speaks.
//
//	POST /v3/templates                        requestBuild
//	GET  /templates/{tid}/files/{hash}        upload link (present / url)
//	PUT  <url>                                the SDK's tar upload (signed)
//	POST /v2/templates/{tid}/builds/{bid}     triggerBuild
//	GET  /templates/{tid}/builds/{bid}/status status polling
//
// Same router, auth and {code, message} error dialect as the rest of the
// control plane. The build records are SandboxTemplateBuild CRDs (multi-node
// consistent, like the M0 registry); the uploaded COPY payloads are staged
// in a local content-addressed directory — the honest M1 divergence (§7 D9):
// the signed upload URL points back at this server, not at an object store.

// buildIDPattern constrains build IDs to DNS-1123-safe generated values.
var buildIDPattern = regexp.MustCompile(`^[a-z0-9-]{1,128}$`)

// templateFileHashPattern is the shared sha256-hex content address (the
// api package owns the pattern; the file endpoints and the build
// controller both reject anything else before it can reach a path).
var templateFileHashPattern = sandboxv1.TemplateFileHashPattern

// reservedTemplateNames are the KIP-18 runtime-class aliases a template name
// may not take (KIP-31 §3: the alias wins, so a template of the same name
// would be unreachable). "base" is the default-runtime alias.
var reservedTemplateNames = map[string]string{
	"gvisor":      "gvisor",
	"kata":        "kata",
	"firecracker": "firecracker",
	"base":        "default runtime",
}

// e2bNamePattern is the E2B template name pattern (§1.3): ^[a-z0-9-_]+$/,
// case-insensitive on the wire, lowercased before the check.
var e2bNamePattern = regexp.MustCompile(`^[a-zA-Z0-9-_]{1,128}$`)

// randomHex returns n random bytes hex-encoded (build IDs).
func randomTemplateBuildID() string {
	buf := make([]byte, 8)
	_, _ = rand.Read(buf)
	return hex.EncodeToString(buf)
}

// maxTemplateFileBytes caps one uploaded COPY payload (the E2B build disk
// limit is 10 GiB; K8E's workspace ceiling is 512 MiB by default, so the
// per-file cap sits at 512 MiB until --template-max-workspace-mb exists).
const maxTemplateFileBytes = 512 << 20

// templateUploadLinkTTL is how long a signed upload URL stays valid.
const templateUploadLinkTTL = time.Hour

// templateLogsAnnotation carries the build log tail on the CRD (the status
// endpoint slices it at logsOffset). Capped: it is diagnostics, not the
// full transcript (KIP-31 D8 — the full transcript cursor is a follow-up).
// The helpers live in the shared api package (build_logs.go).

// --- build store -----------------------------------------------------------

// BuildStore persists SandboxTemplateBuild records (and the template record
// a build produces). The in-memory implementation serves tests and
// single-process use; the CRD implementation is the multi-node one the
// embedded server wires (the CRD is the single source of truth, mirroring
// the M0 template registry and the E2B state store).
type BuildStore interface {
	// CreateBuild records a new build (phase Pending).
	CreateBuild(ctx context.Context, b *sandboxv1.SandboxTemplateBuild) error
	// GetBuild fetches a build by ID; not-found is apierrors.IsNotFound.
	GetBuild(ctx context.Context, buildID string) (*sandboxv1.SandboxTemplateBuild, error)
	// UpdateBuild writes spec and status changes.
	UpdateBuild(ctx context.Context, b *sandboxv1.SandboxTemplateBuild) error
	// AppendBuildLogs appends log lines (the store caps the retained tail).
	AppendBuildLogs(ctx context.Context, buildID string, lines []string) error
	// BuildLogs returns the retained log lines from offset and the total
	// count (the cursor the status endpoint reports).
	BuildLogs(ctx context.Context, buildID string, offset int) (lines []string, total int, err error)
	// CreateOrUpdateTemplate creates or updates the SandboxTemplate a build
	// addresses, writing the e2b-alias annotation (the original E2B name).
	CreateOrUpdateTemplate(ctx context.Context, tpl *sandboxv1.SandboxTemplate) error
	// GetTemplate fetches the SandboxTemplate by normalized name; not-found
	// is apierrors.IsNotFound.
	GetTemplate(ctx context.Context, name string) (*sandboxv1.SandboxTemplate, error)
}

// memBuildStore is the in-memory BuildStore (tests and single-process use).
type memBuildStore struct {
	mu     sync.Mutex
	builds map[string]*sandboxv1.SandboxTemplateBuild
	logs   map[string][]string
	// bases is the absolute log offset of logs[buildID][0] — the cursor
	// translation the status endpoint's logsOffset needs across rotation.
	bases map[string]int
	tpl   map[string]*sandboxv1.SandboxTemplate
}

func newMemBuildStore() *memBuildStore {
	return &memBuildStore{
		builds: map[string]*sandboxv1.SandboxTemplateBuild{},
		logs:   map[string][]string{},
		bases:  map[string]int{},
		tpl:    map[string]*sandboxv1.SandboxTemplate{},
	}
}

func (s *memBuildStore) CreateBuild(_ context.Context, b *sandboxv1.SandboxTemplateBuild) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, ok := s.builds[b.Name]; ok {
		return apierrors.NewAlreadyExists(schema.GroupResource{Resource: "sandboxtemplatebuilds"}, b.Name)
	}
	cp := b.DeepCopy()
	s.builds[b.Name] = cp
	return nil
}

func (s *memBuildStore) GetBuild(_ context.Context, buildID string) (*sandboxv1.SandboxTemplateBuild, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	b, ok := s.builds[buildID]
	if !ok {
		return nil, apierrors.NewNotFound(schema.GroupResource{Resource: "sandboxtemplatebuilds"}, buildID)
	}
	return b.DeepCopy(), nil
}

func (s *memBuildStore) UpdateBuild(_ context.Context, b *sandboxv1.SandboxTemplateBuild) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, ok := s.builds[b.Name]; !ok {
		return apierrors.NewNotFound(schema.GroupResource{Resource: "sandboxtemplatebuilds"}, b.Name)
	}
	s.builds[b.Name] = b.DeepCopy()
	return nil
}

func (s *memBuildStore) AppendBuildLogs(_ context.Context, buildID string, lines []string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, ok := s.builds[buildID]; !ok {
		return apierrors.NewNotFound(schema.GroupResource{Resource: "sandboxtemplatebuilds"}, buildID)
	}
	s.bases[buildID], s.logs[buildID] = sandboxv1.AppendTemplateLogTail(s.bases[buildID], s.logs[buildID], lines)
	return nil
}

func (s *memBuildStore) BuildLogs(_ context.Context, buildID string, offset int) ([]string, int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	all, base := s.logs[buildID], s.bases[buildID]
	from := translateLogOffset(offset, base, len(all))
	return append([]string{}, all[from:]...), base + len(all), nil
}

// translateLogOffset maps an absolute logsOffset cursor onto the retained
// tail: lines rotated away are gone, so a cursor below the base serves from
// the tail's start.
func translateLogOffset(offset, base, tailLen int) int {
	if offset < base {
		offset = base
	}
	if offset > base+tailLen {
		offset = base + tailLen
	}
	return offset - base
}

func (s *memBuildStore) GetTemplate(_ context.Context, name string) (*sandboxv1.SandboxTemplate, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	tpl, ok := s.tpl[name]
	if !ok {
		return nil, apierrors.NewNotFound(schema.GroupResource{Resource: "sandboxtemplates"}, name)
	}
	return tpl.DeepCopy(), nil
}

func (s *memBuildStore) CreateOrUpdateTemplate(_ context.Context, tpl *sandboxv1.SandboxTemplate) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if existing, ok := s.tpl[tpl.Name]; ok {
		if existingOwner, newOwner := tenantLabelOf(existing.Labels), tenantLabelOf(tpl.Labels); existingOwner != newOwner {
			return fmt.Errorf("template %q is owned by tenant %q; caller is tenant %q", tpl.Name, existingOwner, newOwner)
		}
	}
	s.tpl[tpl.Name] = tpl.DeepCopy()
	return nil
}

// appendTemplateLogLines moved to the shared api package
// (sandboxv1.AppendTemplateLogLines).

// crdBuildStore persists builds on the SandboxTemplateBuild CRD via the
// dynamic client. The typed record rides in spec/status; the log tail rides
// in the build-logs annotation.
type crdBuildStore struct {
	dyn       dynamic.Interface
	namespace string
}

// NewBuildStore builds a CRD-backed build store (exported for the embedded
// k8e-server and the e2b-server CLI). namespace defaults to sandbox-matrix.
func NewBuildStore(dyn dynamic.Interface, namespace string) BuildStore {
	if namespace == "" {
		namespace = "sandbox-matrix"
	}
	return &crdBuildStore{dyn: dyn, namespace: namespace}
}

var buildGVR = schema.GroupVersionResource{
	Group:    "k8e.sh",
	Version:  "v1alpha1",
	Resource: "sandboxtemplatebuilds",
}

func (s *crdBuildStore) CreateBuild(ctx context.Context, b *sandboxv1.SandboxTemplateBuild) error {
	u, err := sandboxv1.SandboxTemplateBuildToUnstructured(b)
	if err != nil {
		return err
	}
	u.SetAnnotations(map[string]string{sandboxv1.TemplateLogsAnnotation: sandboxv1.EncodeTemplateLogs(0, nil)})
	created, err := s.dyn.Resource(buildGVR).Namespace(s.namespace).Create(ctx, u, metav1.CreateOptions{})
	if err != nil {
		return err
	}
	// The status subresource: PrepareForCreate deletes .status, so the
	// initial Pending phase must be written through /status on the created
	// object (fresh RV) — a create-with-status is dropped and the build
	// would never match the controller's Pending filter.
	created.Object["status"] = u.Object["status"]
	_, err = s.dyn.Resource(buildGVR).Namespace(s.namespace).UpdateStatus(ctx, created, metav1.UpdateOptions{})
	return err
}

func (s *crdBuildStore) GetBuild(ctx context.Context, buildID string) (*sandboxv1.SandboxTemplateBuild, error) {
	u, err := s.dyn.Resource(buildGVR).Namespace(s.namespace).Get(ctx, buildID, metav1.GetOptions{})
	if err != nil {
		return nil, err
	}
	return sandboxv1.SandboxTemplateBuildFromUnstructured(u)
}

func (s *crdBuildStore) UpdateBuild(ctx context.Context, b *sandboxv1.SandboxTemplateBuild) error {
	u, err := sandboxv1.SandboxTemplateBuildToUnstructured(b)
	if err != nil {
		return err
	}
	// The status subresource is enabled: spec and metadata ride Update,
	// status rides UpdateStatus. The Update response carries the OLD status
	// (the apiserver's strategy replaces the incoming status with the stored
	// one on a main-resource Update), so the intended status is copied onto
	// the response before UpdateStatus — otherwise the old status is written
	// back and the build never leaves its previous phase. The response also
	// carries the fresh RV, so the pair does not conflict.
	updated, err := s.dyn.Resource(buildGVR).Namespace(s.namespace).Update(ctx, u, metav1.UpdateOptions{})
	if err != nil {
		return err
	}
	updated.Object["status"] = u.Object["status"]
	_, err = s.dyn.Resource(buildGVR).Namespace(s.namespace).UpdateStatus(ctx, updated, metav1.UpdateOptions{})
	return err
}

func (s *crdBuildStore) AppendBuildLogs(ctx context.Context, buildID string, lines []string) error {
	u, err := s.dyn.Resource(buildGVR).Namespace(s.namespace).Get(ctx, buildID, metav1.GetOptions{})
	if err != nil {
		return err
	}
	base, existing := sandboxv1.DecodeTemplateLogs(u.GetAnnotations()[sandboxv1.TemplateLogsAnnotation])
	base, merged := sandboxv1.AppendTemplateLogTail(base, existing, lines)
	ann := u.GetAnnotations()
	if ann == nil {
		ann = map[string]string{}
	}
	ann[sandboxv1.TemplateLogsAnnotation] = sandboxv1.EncodeTemplateLogs(base, merged)
	u.SetAnnotations(ann)
	_, err = s.dyn.Resource(buildGVR).Namespace(s.namespace).Update(ctx, u, metav1.UpdateOptions{})
	return err
}

func (s *crdBuildStore) BuildLogs(ctx context.Context, buildID string, offset int) ([]string, int, error) {
	u, err := s.dyn.Resource(buildGVR).Namespace(s.namespace).Get(ctx, buildID, metav1.GetOptions{})
	if err != nil {
		return nil, 0, err
	}
	base, all := sandboxv1.DecodeTemplateLogs(u.GetAnnotations()[sandboxv1.TemplateLogsAnnotation])
	from := translateLogOffset(offset, base, len(all))
	return append([]string{}, all[from:]...), base + len(all), nil
}

func (s *crdBuildStore) CreateOrUpdateTemplate(ctx context.Context, tpl *sandboxv1.SandboxTemplate) error {
	// The template is addressed by its normalized name; the original E2B
	// spelling rides the e2b-alias annotation (KIP-31 §3). A name that
	// normalizes to an existing template updates it rather than shadowing.
	data, err := json.Marshal(tpl)
	if err != nil {
		return fmt.Errorf("marshal template: %w", err)
	}
	u := &unstructured.Unstructured{}
	if err := json.Unmarshal(data, &u.Object); err != nil {
		return fmt.Errorf("unmarshal template: %w", err)
	}
	u.SetGroupVersionKind(schema.GroupVersionKind{Group: "k8e.sh", Version: "v1alpha1", Kind: "SandboxTemplate"})
	existing, err := s.dyn.Resource(templateGVR).Namespace(s.namespace).Get(ctx, tpl.Name, metav1.GetOptions{})
	if err != nil {
		if !apierrors.IsNotFound(err) {
			return err
		}
		// PrepareForCreate deletes .status when the subresource is enabled,
		// so the initial phase is written through /status on the created
		// object.
		created, err := s.dyn.Resource(templateGVR).Namespace(s.namespace).Create(ctx, u, metav1.CreateOptions{})
		if err != nil {
			return err
		}
		created.Object["status"] = u.Object["status"]
		_, err = s.dyn.Resource(templateGVR).Namespace(s.namespace).UpdateStatus(ctx, created, metav1.UpdateOptions{})
		return err
	}
	// Tenant ownership: an existing template belongs to its tenant label,
	// and a caller from another tenant must not be able to overwrite it by
	// rebuilding under the same normalized name. An unlabelled template
	// belongs to the default tenant; an unbound caller is the default
	// tenant (the legacy shared-credential behaviour).
	if existingOwner, newOwner := templateTenantOf(existing), tenantLabelOf(tpl.GetLabels()); existingOwner != newOwner {
		return fmt.Errorf("template %q is owned by tenant %q; caller is tenant %q", tpl.Name, existingOwner, newOwner)
	}
	// Merge onto the existing object so labels/annotations the apiserver
	// manages (or other writers set) survive.
	u.SetAnnotations(mergeStringMaps(existing.GetAnnotations(), u.GetAnnotations()))
	u.SetLabels(mergeStringMaps(existing.GetLabels(), u.GetLabels()))
	u.SetResourceVersion(existing.GetResourceVersion())
	// Status subresource: Update (spec/metadata) then UpdateStatus with the
	// intended status copied onto the Update response (which carries the
	// old status) and the fresh RV.
	updated, err := s.dyn.Resource(templateGVR).Namespace(s.namespace).Update(ctx, u, metav1.UpdateOptions{})
	if err != nil {
		return err
	}
	updated.Object["status"] = u.Object["status"]
	_, err = s.dyn.Resource(templateGVR).Namespace(s.namespace).UpdateStatus(ctx, updated, metav1.UpdateOptions{})
	return err
}

func (s *crdBuildStore) GetTemplate(ctx context.Context, name string) (*sandboxv1.SandboxTemplate, error) {
	u, err := s.dyn.Resource(templateGVR).Namespace(s.namespace).Get(ctx, name, metav1.GetOptions{})
	if err != nil {
		return nil, err
	}
	data, err := u.MarshalJSON()
	if err != nil {
		return nil, err
	}
	tpl := &sandboxv1.SandboxTemplate{}
	if err := json.Unmarshal(data, tpl); err != nil {
		return nil, err
	}
	return tpl, nil
}

// tenantLabelOf reads the tenant a label map scopes to; an unlabelled
// record belongs to the default tenant (mirrors the registry's
// templateTenantOf for typed objects).
func tenantLabelOf(labels map[string]string) string {
	if labels == nil {
		return "default"
	}
	if t := strings.TrimSpace(labels[sandboxv1.TemplateTenantLabel]); t != "" {
		return t
	}
	return "default"
}

// mergeStringMaps merges overrides over existing; existing keys not named
// by overrides survive. One place for the annotation/label merge the
// template writes need.
func mergeStringMaps(existing, overrides map[string]string) map[string]string {
	if len(overrides) == 0 {
		return existing
	}
	merged := make(map[string]string, len(existing)+len(overrides))
	for k, v := range existing {
		merged[k] = v
	}
	for k, v := range overrides {
		merged[k] = v
	}
	return merged
}

// artifactStore is the content-addressed staging area for uploaded COPY
// payloads: one file per sha256 under the staging dir. The E2B file cache
// semantics come for free — a hash already staged reports present=true and
// the SDK skips the PUT (§1.1 cache control).
type artifactStore struct {
	dir string
}

func newArtifactStore(dir string) (*artifactStore, error) {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, fmt.Errorf("template artifact dir: %w", err)
	}
	info, err := os.Stat(dir)
	if err != nil {
		return nil, fmt.Errorf("template artifact dir: %w", err)
	}
	// The staging dir holds build payloads every tenant's build sandbox
	// will read; a world- or group-writable directory lets any local user
	// swap a payload under a content address (the PUT verifies the hash,
	// but a swap after verification poisons the build). Only the server's
	// own owner may write it.
	if info.Mode().Perm()&(0o022) != 0 {
		return nil, fmt.Errorf("template artifact dir %s is group- or world-writable (%s); tighten its permissions", dir, info.Mode().Perm())
	}
	if st, ok := info.Sys().(*syscall.Stat_t); ok && st.Uid != uint32(os.Getuid()) {
		return nil, fmt.Errorf("template artifact dir %s is not owned by the server user", dir)
	}
	return &artifactStore{dir: dir}, nil
}

func (a *artifactStore) path(hash string) string {
	return filepath.Join(a.dir, hash)
}

func (a *artifactStore) has(hash string) bool {
	if !templateFileHashPattern.MatchString(hash) {
		return false
	}
	_, err := os.Stat(a.path(hash))
	return err == nil
}

// put stores the payload under its hash, verifying the content address.
// The payload streams from r to a temp file through the SHA-256 hasher —
// a 512 MiB upload never sits whole in memory — and is published by
// atomic rename, so a crash never leaves a half-written file at the
// content address and the hash is judged on the bytes that landed.
func (a *artifactStore) put(hash string, r io.Reader) error {
	if !templateFileHashPattern.MatchString(hash) {
		return fmt.Errorf("file hash %q is not a sha256 hex string", hash)
	}
	tmp, err := os.CreateTemp(a.dir, ".upload-*")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	defer os.Remove(tmpName) // no-op after the successful rename
	hasher := sha256.New()
	if _, err := io.Copy(io.MultiWriter(tmp, hasher), r); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if !strings.EqualFold(hex.EncodeToString(hasher.Sum(nil)), hash) {
		return fmt.Errorf("content hash mismatch: got sha256 %s, want %s", hex.EncodeToString(hasher.Sum(nil)), hash)
	}
	if err := os.Chmod(tmpName, 0o644); err != nil {
		return err
	}
	return os.Rename(tmpName, a.path(hash))
}

// --- wire shapes ------------------------------------------------------------

// createTemplateRequest is the serialized E2B template JSON the SDK's
// Template.build sends to POST /v3/templates (KIP-31 §1.4, §5.1).
type createTemplateRequest struct {
	Name          string                   `json:"name"`
	Tags          []string                 `json:"tags"`
	CPUCount      int32                    `json:"cpuCount"`
	MemoryMB      int32                    `json:"memoryMB"`
	MinFreeDiskMb int32                    `json:"minFreeDiskMb"`
	FromImage     string                   `json:"fromImage"`
	FromTemplate  string                   `json:"fromTemplate"`
	StartCmd      string                   `json:"startCmd"`
	ReadyCmd      string                   `json:"readyCmd"`
	Force         bool                     `json:"force"`
	Steps         []sandboxv1.TemplateStep `json:"steps"`
	Env           map[string]string        `json:"env"`
	AllowedHosts  []string                 `json:"allowedHosts"`
	RuntimeClass  string                   `json:"runtimeClass"`
	// Files are the pre-staged COPY payloads (hash + original path).
	Files []templateFileRef `json:"files"`
}

// templateFileRef names one staged COPY payload.
type templateFileRef struct {
	Hash      string `json:"hash"`
	Source    string `json:"source"`
	SizeBytes int64  `json:"sizeBytes"`
}

// createTemplateResponse is the 202 body (E2B's openapi shape).
type createTemplateResponse struct {
	TemplateID string   `json:"templateID"`
	BuildID    string   `json:"buildID"`
	Public     bool     `json:"public"`
	Aliases    []string `json:"aliases"`
	Names      []string `json:"names"`
	Tags       []string `json:"tags"`
}

// uploadLinkResponse is the GET /templates/{tid}/files/{hash} body.
type uploadLinkResponse struct {
	Present bool              `json:"present"`
	URL     string            `json:"url,omitempty"`
	Headers map[string]string `json:"headers,omitempty"`
}

// triggerBuildRequest is the POST /v2/templates/{tid}/builds/{bid} body.
type triggerBuildRequest struct {
	FromImage         string                   `json:"fromImage"`
	FromTemplate      string                   `json:"fromTemplate"`
	FromImageRegistry string                   `json:"fromImageRegistry"` // accepted, never persisted (KIP-31 §8)
	Force             bool                     `json:"force"`
	Steps             []sandboxv1.TemplateStep `json:"steps"`
	StartCmd          string                   `json:"startCmd"`
	ReadyCmd          string                   `json:"readyCmd"`
}

// buildStatusResponse is the GET .../status body (E2B vocabulary).
type buildStatusResponse struct {
	BuildID    string   `json:"buildID"`
	TemplateID string   `json:"templateID"`
	Status     string   `json:"status"`
	LogEntries []string `json:"logEntries"`
	Logs       string   `json:"logs,omitempty"`
	Reason     string   `json:"reason,omitempty"`
}

// e2bBuildStatus maps the K8E build phase vocabulary onto the SDK's
// polling vocabulary (KIP-31 §2.1): waiting = Pending, building = Building,
// ready = Ready, error = Error/Expired.
func e2bBuildStatus(phase string) string {
	switch phase {
	case sandboxv1.BuildPhaseBuilding:
		return "building"
	case sandboxv1.BuildPhaseReady:
		return "ready"
	case sandboxv1.BuildPhaseError, sandboxv1.BuildPhaseExpired:
		return "error"
	default:
		return "waiting"
	}
}

// --- handlers ---------------------------------------------------------------

// handleCreateTemplate implements POST /v3/templates (requestBuild): create
// or update the SandboxTemplate record (with the e2b-alias annotation),
// record a Pending SandboxTemplateBuild, return {templateID, buildID}.
func (s *Server) handleCreateTemplate(w http.ResponseWriter, r *http.Request) {
	if s.builds == nil {
		s.writeControlError(w, apiError(http.StatusServiceUnavailable, "template build API unavailable"))
		return
	}
	tenant := tenantFromContext(r.Context())
	var req createTemplateRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4<<20)).Decode(&req); err != nil {
		s.writeControlError(w, apiError(http.StatusBadRequest, "invalid request body: "+err.Error()))
		return
	}
	name, err := normalizeTemplateName(req.Name)
	if err != nil {
		s.writeControlError(w, apiError(http.StatusUnprocessableEntity, err.Error()))
		return
	}
	if rc, reserved := reservedTemplateNames[name]; reserved {
		s.writeControlError(w, apiError(http.StatusUnprocessableEntity,
			fmt.Sprintf("template name %q is a reserved runtime alias (%s); choose another name", req.Name, aliasList(reservedTemplateNames, rc))))
		return
	}
	if e := validateBuildStepList(req.Steps); e != nil {
		s.writeControlError(w, e)
		return
	}
	buildID := "bld-" + randomTemplateBuildID()
	now := metav1.NewTime(time.Now())

	// The previous template record, so a failed build registration can
	// restore the spec it replaced (a spec landed with no build to back it
	// is a template promising content no build produced).
	prev, err := s.builds.GetTemplate(r.Context(), name)
	if err != nil && !apierrors.IsNotFound(err) {
		s.writeControlError(w, apiError(http.StatusInternalServerError, "read template: "+err.Error()))
		return
	}
	tpl := templateRecordFromRequest(&req, name, tenant, s.buildNamespace, now)
	if err := s.builds.CreateOrUpdateTemplate(r.Context(), tpl); err != nil {
		s.writeControlError(w, apiError(http.StatusForbidden, "create template: "+err.Error()))
		return
	}

	build := &sandboxv1.SandboxTemplateBuild{
		ObjectMeta: metav1.ObjectMeta{
			Name:              buildID,
			Namespace:         s.buildNamespace,
			Labels:            templateLabels(tenant),
			CreationTimestamp: now,
		},
		Spec: sandboxv1.SandboxTemplateBuildSpec{
			TemplateRef:   name,
			FromImage:     req.FromImage,
			FromTemplate:  req.FromTemplate,
			Steps:         req.Steps,
			StartCmd:      req.StartCmd,
			ReadyCmd:      req.ReadyCmd,
			Force:         req.Force,
			CPUCount:      req.CPUCount,
			MemoryMB:      req.MemoryMB,
			MinFreeDiskMB: req.MinFreeDiskMb,
			Tags:          req.Tags,
			Files:         filesFromRequest(req.Files),
		},
		Status: sandboxv1.SandboxTemplateBuildStatus{
			Phase:     sandboxv1.BuildPhasePending,
			BuildID:   buildID,
			StartedAt: &now,
		},
	}
	if err := s.builds.CreateBuild(r.Context(), build); err != nil {
		if prev != nil {
			if rerr := s.builds.CreateOrUpdateTemplate(r.Context(), prev); rerr != nil {
				s.logf("template %s spec restore after failed build registration: %v", name, rerr)
			}
		}
		s.writeControlError(w, apiError(http.StatusInternalServerError, "create build: "+err.Error()))
		return
	}
	s.logf("template build %s requested for template %s (tenant %s)", buildID, name, tenant)
	jsonWriter(w, http.StatusAccepted, createTemplateResponse{
		TemplateID: name,
		BuildID:    buildID,
		Public:     false,
		Aliases:    []string{},
		Names:      []string{req.Name},
		Tags:       req.Tags,
	})
}

// templateRecordFromRequest builds the SandboxTemplate record a request
// creates: normalized name, e2b-alias annotation with the original spelling,
// tenant label, and the declarative spec fields the request carries. The
// fromImage is recorded for provenance only — the build session runs the
// standard sandbox image, because K8E captures the workspace, not the root
// filesystem (§7 D2/D4).
func templateRecordFromRequest(req *createTemplateRequest, normalizedName, tenant, namespace string, now metav1.Time) *sandboxv1.SandboxTemplate {
	tpl := &sandboxv1.SandboxTemplate{
		ObjectMeta: metav1.ObjectMeta{
			Name:              normalizedName,
			Namespace:         namespace,
			Labels:            templateLabels(tenant),
			CreationTimestamp: now,
			Annotations: map[string]string{
				sandboxv1.TemplateAliasAnnotation: req.Name,
			},
		},
		Spec: sandboxv1.SandboxTemplateSpec{
			RuntimeClass: req.RuntimeClass,
			AllowedHosts: req.AllowedHosts,
			Env:          req.Env,
			StartCmd:     req.StartCmd,
			ReadyCmd:     req.ReadyCmd,
			Parent:       req.FromTemplate,
			Tags:         req.Tags,
			Steps:        req.Steps,
		},
		Status: sandboxv1.SandboxTemplateStatus{
			Phase: sandboxv1.BuildPhasePending,
		},
	}
	return tpl
}

// templateLabels returns the tenant label set (empty for the default tenant,
// which is what an unlabelled template means).
func templateLabels(tenant string) map[string]string {
	if tenant == "" || tenant == "default" {
		return nil
	}
	return map[string]string{sandboxv1.TemplateTenantLabel: tenant}
}

// filesFromRequest converts the request's staged-file references.
func filesFromRequest(refs []templateFileRef) []sandboxv1.TemplateFile {
	if len(refs) == 0 {
		return nil
	}
	out := make([]sandboxv1.TemplateFile, 0, len(refs))
	for _, r := range refs {
		out = append(out, sandboxv1.TemplateFile{Hash: r.Hash, Source: r.Source, SizeBytes: r.SizeBytes, Staged: true})
	}
	return out
}

// dns1123NamePattern is the K8s object-name shape: start and end
// alphanumeric, hyphens in the middle.
var dns1123NamePattern = regexp.MustCompile(`^[a-z0-9]([-a-z0-9]*[a-z0-9])?$`)

// normalizeTemplateName validates and normalizes an E2B template name
// (trimmed, lowercased, ^[a-z0-9-_]+$ per §1.3; `_` → `-` for the K8s
// object name, the original spelling rides the alias annotation). The
// normalized result must ALSO be a valid K8s object name — "example-"
// passes the E2B pattern but the apiserver rejects a trailing hyphen.
func normalizeTemplateName(name string) (string, error) {
	name = strings.TrimSpace(name)
	if name == "" {
		return "", fmt.Errorf("template name is required")
	}
	if !e2bNamePattern.MatchString(name) {
		return "", fmt.Errorf("template name %q must match ^[a-z0-9-_]+$ (1-128 characters)", name)
	}
	normalized := strings.ReplaceAll(strings.ToLower(name), "_", "-")
	if !dns1123NamePattern.MatchString(normalized) {
		return "", fmt.Errorf("template name %q normalizes to %q, which is not a valid Kubernetes object name (must start and end with a letter or digit)", name, normalized)
	}
	return normalized, nil
}

func aliasList(m map[string]string, exclude string) string {
	var out []string
	for k := range m {
		if k != exclude {
			out = append(out, k)
		}
	}
	sort.Strings(out)
	return strings.Join(out, ", ")
}

// templateFileRoute dispatches GET (upload link, API-key auth) and PUT
// (the SDK's tar upload, signature auth — the URL is the capability).
func (s *Server) templateFileRoute(w http.ResponseWriter, r *http.Request) {
	if r.Method == http.MethodPut {
		s.handleTemplateFilePut(w, r)
		return
	}
	tenant, ok := s.acceptKey(credentialFromHeaders(r))
	if !ok {
		jsonWriter(w, http.StatusUnauthorized, errorBody(apiError(401, "invalid API key")))
		return
	}
	if tenant != "" {
		r = r.WithContext(contextWithTenant(r.Context(), tenant))
	}
	s.handleTemplateFileGet(w, r)
}

// handleTemplateFileGet implements GET /templates/{tid}/files/{hash}:
// present=true (the payload is staged, skip the PUT) or a signed upload URL.
func (s *Server) handleTemplateFileGet(w http.ResponseWriter, r *http.Request) {
	vars := mux.Vars(r)
	templateID, hash := vars["templateID"], vars["hash"]
	if s.artifacts == nil || s.builds == nil || s.templates == nil {
		// A signed link is an ownership grant: without the stores there is
		// nothing to check it against, so the endpoint is unavailable
		// rather than minting capability URLs unchecked.
		s.writeControlError(w, apiError(http.StatusServiceUnavailable, "template build API unavailable"))
		return
	}
	if !templateFileHashPattern.MatchString(hash) {
		s.writeControlError(w, apiError(http.StatusBadRequest, "file hash must be a sha256 hex string"))
		return
	}
	// Tenant scoping: the template must belong to the caller (an unbound
	// caller is the default tenant, the legacy shared-credential
	// behaviour).
	if _, taken, err := s.templates.TemplateByAlias(r.Context(), templateID, tenantFromContext(r.Context())); err != nil || !taken {
		s.writeControlError(w, apiError(http.StatusNotFound, "template '"+templateID+"' not found"))
		return
	}
	if s.artifacts.has(hash) {
		jsonWriter(w, http.StatusOK, uploadLinkResponse{Present: true})
		return
	}
	link, err := s.templateUploadLink(r, templateID, hash)
	if err != nil {
		s.writeControlError(w, apiError(http.StatusInternalServerError, "upload link: "+err.Error()))
		return
	}
	jsonWriter(w, http.StatusOK, uploadLinkResponse{
		Present: false,
		URL:     link,
		Headers: map[string]string{"Content-Type": "application/gzip"},
	})
}

// templateRecord fetches the template a build address points at —
// unused placeholder removed; the file GET path resolves through the M0
// registry inline.

// templateUploadLink mints the signed PUT URL for one staged payload. The
// URL points back at this server (the M1 local artifact store, §7 D9); the
// signature binds template + hash + operation + expiry, like the signed
// sandbox file URLs.
func (s *Server) templateUploadLink(r *http.Request, templateID, hash string) (string, error) {
	path := "/templates/" + templateID + "/files/" + hash
	exp := strconv.FormatInt(time.Now().Add(templateUploadLinkTTL).Unix(), 10)
	expInt, _ := strconv.ParseInt(exp, 10, 64)
	material := signatureMaterial{path: path, operation: "write", username: "template", expirationUnix: &expInt}
	sig := fileSignature(mintEnvdToken(s.signingSecret, templateID), material)
	// The upload URL is a capability sent over the wire: a remote caller
	// must get an https origin (the signature in the query would leak over
	// a plaintext hop). Plain http is only minted for loopback hosts, where
	// the hop never leaves the machine.
	scheme := uploadScheme(r.Host, r.TLS != nil, r.Header.Get("X-Forwarded-Proto"))
	return scheme + "://" + r.Host + path + "?signature=" + url.QueryEscape(sig) + "&signature_expiration=" + exp + "&username=template", nil
}

// uploadScheme picks the origin scheme for a minted upload URL: https when
// the request arrived over TLS or a proxy says it was forwarded as https;
// http only for loopback hosts (or an explicit http X-Forwarded-Proto from
// a trusted local proxy).
func uploadScheme(host string, isTLS bool, forwardedProto string) string {
	if isTLS {
		return "https"
	}
	if forwardedProto != "" {
		if forwardedProto == "https" {
			return "https"
		}
		if isLoopbackHost(host) {
			return "http"
		}
		// A non-https forward from a non-loopback proxy stays https: the
		// signature must not traverse a plaintext hop we do not control.
		return "https"
	}
	if isLoopbackHost(host) {
		return "http"
	}
	return "https"
}

// isLoopbackHost reports whether the request Host is a loopback address or
// the localhost name.
func isLoopbackHost(host string) bool {
	h := host
	if i := strings.LastIndex(h, ":"); i > strings.LastIndex(h, "]") {
		h = h[:i] // strip the port, keep IPv6 brackets intact
	}
	h = strings.Trim(h, "[]")
	if h == "localhost" {
		return true
	}
	ip := net.ParseIP(h)
	return ip != nil && ip.IsLoopback()
}

// handleTemplateFilePut receives the SDK's gzipped tar PUT. Auth is the URL
// signature (the capability), not the API key: the SDK PUTs without
// presenting credentials. The payload is verified against its content hash
// before it lands in the staging dir.
func (s *Server) handleTemplateFilePut(w http.ResponseWriter, r *http.Request) {
	vars := mux.Vars(r)
	templateID, hash := vars["templateID"], vars["hash"]
	if s.artifacts == nil {
		s.writeControlError(w, apiError(http.StatusServiceUnavailable, "template build API unavailable"))
		return
	}
	if !templateFileHashPattern.MatchString(hash) {
		s.writeControlError(w, apiError(http.StatusBadRequest, "file hash must be a sha256 hex string"))
		return
	}
	path := "/templates/" + templateID + "/files/" + hash
	query := r.URL.Query()
	expInt, _ := strconv.ParseInt(query.Get("signature_expiration"), 10, 64)
	material := signatureMaterial{path: path, operation: "write", username: query.Get("username"), expirationUnix: &expInt}
	if !signatureMatches(query.Get("signature"), templateID, s.signingSecret, material) {
		jsonWriter(w, http.StatusUnauthorized, errorBody(apiError(401, "invalid signature")))
		return
	}
	if e := checkSignatureExpiration(material); e != nil {
		jsonWriter(w, http.StatusUnauthorized, errorBody(e))
		return
	}
	if err := s.artifacts.put(hash, http.MaxBytesReader(w, r.Body, maxTemplateFileBytes)); err != nil {
		var maxErr *http.MaxBytesError
		if errors.As(err, &maxErr) {
			s.writeControlError(w, apiError(http.StatusRequestEntityTooLarge, fmt.Sprintf("upload exceeds the %d-byte cap", maxTemplateFileBytes)))
			return
		}
		s.writeControlError(w, apiError(http.StatusBadRequest, "stage upload: "+err.Error()))
		return
	}
	s.logf("staged template file %s for template %s", hash, templateID)
	jsonWriter(w, http.StatusOK, map[string]any{})
}

// validateBuildStepList is the step validation both build-creating
// endpoints share: known types and argument shapes, then the system-level
// refusal (KIP-31 §5.2).
func validateBuildStepList(steps []sandboxv1.TemplateStep) *E2bError {
	for i := range steps {
		if err := sandboxv1.ValidateStep(steps[i]); err != nil {
			return apiError(http.StatusBadRequest, fmt.Sprintf("step %d: %v", i, err))
		}
		if sandboxv1.IsSystemLevelStep(steps[i]) {
			return apiError(http.StatusBadRequest, sandboxv1.SystemLevelStepMessage(steps[i]))
		}
	}
	return nil
}

// triggerPhaseConflict returns the conflict error for a build that cannot
// be triggered again (one-shot, E2B semantics); nil when runnable.
func triggerPhaseConflict(phase, buildID string) *E2bError {
	switch phase {
	case sandboxv1.BuildPhaseBuilding:
		return apiError(http.StatusConflict, "build "+buildID+" is already running")
	case sandboxv1.BuildPhaseReady, sandboxv1.BuildPhaseExpired:
		return apiError(http.StatusConflict, "build "+buildID+" is already finished ("+phase+"); request a new build")
	}
	return nil
}

// applyTriggerToBuild records the authoritative build spec on the build
// record; empty request fields leave the recorded values.
func applyTriggerToBuild(build *sandboxv1.SandboxTemplateBuild, req *triggerBuildRequest) {
	if req.FromImage != "" {
		build.Spec.FromImage = req.FromImage
	}
	if req.FromTemplate != "" {
		build.Spec.FromTemplate = req.FromTemplate
	}
	if len(req.Steps) > 0 {
		build.Spec.Steps = req.Steps
	}
	if req.StartCmd != "" {
		build.Spec.StartCmd = req.StartCmd
	}
	if req.ReadyCmd != "" {
		build.Spec.ReadyCmd = req.ReadyCmd
	}
	if req.Force {
		build.Spec.Force = true
	}
}

// handleTriggerBuild implements POST /v2/templates/{tid}/builds/{bid}: the
// authoritative build spec (steps, from, start/ready commands), recorded on
// the build; the leader-gated controller picks it up.
func (s *Server) handleTriggerBuild(w http.ResponseWriter, r *http.Request) {
	vars := mux.Vars(r)
	templateID, buildID := vars["templateID"], vars["buildID"]
	if s.builds == nil {
		s.writeControlError(w, apiError(http.StatusServiceUnavailable, "template build API unavailable"))
		return
	}
	tenant := tenantFromContext(r.Context())
	build, err := s.builds.GetBuild(r.Context(), buildID)
	if err != nil || !buildIDPattern.MatchString(buildID) {
		s.writeControlError(w, apiError(http.StatusNotFound, "build '"+buildID+"' not found"))
		return
	}
	if err := s.buildTenantAllowed(build, templateID, tenant); err != nil {
		s.writeControlError(w, err)
		return
	}
	var req triggerBuildRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4<<20)).Decode(&req); err != nil {
		s.writeControlError(w, apiError(http.StatusBadRequest, "invalid request body: "+err.Error()))
		return
	}
	if e := validateBuildStepList(req.Steps); e != nil {
		s.writeControlError(w, e)
		return
	}
	if e := triggerPhaseConflict(build.Status.Phase, buildID); e != nil {
		s.writeControlError(w, e)
		return
	}
	applyTriggerToBuild(build, &req)
	// fromImageRegistry credentials are used for the build only and are
	// never persisted (KIP-31 §8).
	build.Status.Phase = sandboxv1.BuildPhasePending
	build.Status.Error = ""
	if err := s.builds.UpdateBuild(r.Context(), build); err != nil {
		s.writeControlError(w, apiError(http.StatusInternalServerError, "update build: "+err.Error()))
		return
	}
	jsonWriter(w, http.StatusAccepted, map[string]any{"buildID": buildID, "templateID": templateID})
}

// buildTenantAllowed verifies the build addresses the named template and
// belongs to the caller's tenant. The owner normalizes to "default" when
// unlabelled and the caller to "default" when unbound (the legacy
// shared-credential behaviour), so every bound caller is compared — a
// default-bound caller cannot read another tenant's build, and a
// tenant-bound caller cannot read the default tenant's.
func (s *Server) buildTenantAllowed(build *sandboxv1.SandboxTemplateBuild, templateID, tenant string) *E2bError {
	if normalizeAlias(build.Spec.TemplateRef) != normalizeAlias(templateID) {
		return apiError(http.StatusNotFound, "build '"+build.Name+"' does not belong to template '"+templateID+"'")
	}
	owner := tenantLabelOf(build.Labels)
	if tenant == "" {
		tenant = "default"
	}
	if owner != tenant {
		return apiError(http.StatusNotFound, "build '"+build.Name+"' not found")
	}
	return nil
}

// handleBuildStatus implements GET /templates/{tid}/builds/{bid}/status:
// the E2B status vocabulary plus the log tail sliced at logsOffset.
func (s *Server) handleBuildStatus(w http.ResponseWriter, r *http.Request) {
	vars := mux.Vars(r)
	templateID, buildID := vars["templateID"], vars["buildID"]
	if s.builds == nil {
		s.writeControlError(w, apiError(http.StatusServiceUnavailable, "template build API unavailable"))
		return
	}
	build, err := s.builds.GetBuild(r.Context(), buildID)
	if err != nil || !buildIDPattern.MatchString(buildID) {
		s.writeControlError(w, apiError(http.StatusNotFound, "build '"+buildID+"' not found"))
		return
	}
	if err := s.buildTenantAllowed(build, templateID, tenantFromContext(r.Context())); err != nil {
		s.writeControlError(w, err)
		return
	}
	offset, _ := strconv.Atoi(r.URL.Query().Get("logsOffset"))
	lines, _, err := s.builds.BuildLogs(r.Context(), buildID, offset)
	if err != nil {
		s.writeControlError(w, apiError(http.StatusInternalServerError, "build logs: "+err.Error()))
		return
	}
	if lines == nil {
		lines = []string{}
	}
	resp := buildStatusResponse{
		BuildID:    buildID,
		TemplateID: templateID,
		Status:     e2bBuildStatus(build.Status.Phase),
		LogEntries: lines,
	}
	if build.Status.Phase == sandboxv1.BuildPhaseError || build.Status.Phase == sandboxv1.BuildPhaseExpired {
		resp.Reason = build.Status.Error
	}
	jsonWriter(w, http.StatusOK, resp)
}
