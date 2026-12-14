package v1alpha1

import (
	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/resource"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

// +genclient
// +k8s:deepcopy-gen:interfaces=k8s.io/apimachinery/pkg/runtime.Object

// SandboxMatrix configures the Agentic AI Sandbox Matrix for a namespace.
type SandboxMatrix struct {
	metav1.TypeMeta   `json:",inline"`
	metav1.ObjectMeta `json:"metadata,omitempty"`

	Spec   SandboxMatrixSpec   `json:"spec,omitempty"`
	Status SandboxMatrixStatus `json:"status,omitempty"`
}

type SandboxMatrixSpec struct {
	WarmPoolSize        int                 `json:"warmPoolSize,omitempty"`
	RuntimeClass        string              `json:"runtimeClass,omitempty"`
	SessionTTL          int                 `json:"sessionTTL,omitempty"`
	DefaultAllowedHosts []string            `json:"defaultAllowedHosts,omitempty"`
	ResourceLimits      corev1.ResourceList `json:"resourceLimits,omitempty"`
	RateLimits          *RateLimitSpec      `json:"rateLimits,omitempty"`
}

// RateLimitSpec configures per-tenant rate limiting.
type RateLimitSpec struct {
	// WriteBurst is the max burst size for mutating RPCs (CreateSession, Exec, etc.).
	WriteBurst int `json:"writeBurst,omitempty"`
	// WriteRate is the sustained rate per second for mutating RPCs.
	WriteRate float64 `json:"writeRate,omitempty"`
	// ReadBurst is the max burst size for read-only RPCs (ReadFile, ListFiles, etc.).
	ReadBurst int `json:"readBurst,omitempty"`
	// ReadRate is the sustained rate per second for read-only RPCs.
	ReadRate float64 `json:"readRate,omitempty"`
}

type SandboxMatrixStatus struct {
	ReadyWarmCount    int   `json:"readyWarmCount,omitempty"`
	ActiveSessions    int   `json:"activeSessions,omitempty"`
	ClaimedFromWarm   int64 `json:"claimedFromWarm,omitempty"`
	ColdStarts        int64 `json:"coldStarts,omitempty"`
	AvgClaimLatencyMs int64 `json:"avgClaimLatencyMs,omitempty"`
}

// +genclient
// +k8s:deepcopy-gen:interfaces=k8s.io/apimachinery/pkg/runtime.Object

// SandboxSession represents an active or warm sandbox session.
type SandboxSession struct {
	metav1.TypeMeta   `json:",inline"`
	metav1.ObjectMeta `json:"metadata,omitempty"`

	Spec   SandboxSessionSpec   `json:"spec,omitempty"`
	Status SandboxSessionStatus `json:"status,omitempty"`
}

// SecretRef references a key in a same-namespace K8s Secret. Only the reference
// is stored on the CRD; values are resolved at exec time (#505 / KIP-12 B).
type SecretRef struct {
	SecretName string `json:"secretName,omitempty"`
	Key        string `json:"key,omitempty"`
	EnvVar     string `json:"envVar,omitempty"`
}

type SandboxSessionSpec struct {
	TenantID        string   `json:"tenantID,omitempty"`
	AllowedHosts    []string `json:"allowedHosts,omitempty"`
	RuntimeClass    string   `json:"runtimeClass,omitempty"`
	ParentSessionID string   `json:"parentSessionID,omitempty"`
	Depth           int      `json:"depth,omitempty"`
	// Env is a non-sensitive map of environment variables applied at exec time
	// (not baked into the pod spec) so warm-pool pods remain reusable.
	Env map[string]string `json:"env,omitempty"`
	// SecretRefs are resolved from K8s Secrets at exec time; values are never stored here.
	SecretRefs []SecretRef `json:"secretRefs,omitempty"`
	// TemplateRef is the resolved SandboxTemplate the session was created
	// from (the CRD object name; empty for runtime-class aliases and
	// template-less sessions). Reporting only — the template was resolved
	// at create time (KIP-31); get/show report where a session came from.
	TemplateRef string `json:"templateRef,omitempty"`
}

type SandboxSessionStatus struct {
	Phase        SandboxPhase `json:"phase,omitempty"`
	PodName      string       `json:"podName,omitempty"`
	PodIP        string       `json:"podIP,omitempty"`
	WorkspacePVC string       `json:"workspacePVC,omitempty"`
	CreatedAt    *metav1.Time `json:"createdAt,omitempty"`
	ExpiresAt    *metav1.Time `json:"expiresAt,omitempty"`
}

type SandboxPhase string

const (
	SandboxPhaseWarm                SandboxPhase = "Warm"
	SandboxPhaseActive              SandboxPhase = "Active"
	SandboxPhasePaused              SandboxPhase = "Paused"
	SandboxPhaseResetting           SandboxPhase = "Resetting"
	SandboxPhaseTerminating         SandboxPhase = "Terminating"
	SandboxPhaseBackgroundRunning   SandboxPhase = "BackgroundRunning"
	SandboxPhaseBackgroundCompleted SandboxPhase = "BackgroundCompleted"
)

// +genclient
// +k8s:deepcopy-gen:interfaces=k8s.io/apimachinery/pkg/runtime.Object

// SandboxWarmPool manages a pool of pre-provisioned sandbox pods.
type SandboxWarmPool struct {
	metav1.TypeMeta   `json:",inline"`
	metav1.ObjectMeta `json:"metadata,omitempty"`

	Spec   SandboxWarmPoolSpec   `json:"spec,omitempty"`
	Status SandboxWarmPoolStatus `json:"status,omitempty"`
}

type SandboxWarmPoolSpec struct {
	TemplateRef  corev1.LocalObjectReference `json:"templateRef,omitempty"`
	Size         int                         `json:"size,omitempty"`
	RuntimeClass string                      `json:"runtimeClass,omitempty"`
	// MinSize is the adaptive lower bound for the pool target. Defaults to Size.
	// Only meaningful when MaxSize > Size (adaptive mode).
	MinSize int `json:"minSize,omitempty"`
	// MaxSize is the adaptive upper bound for the pool target. When set above
	// Size, the pool grows toward MaxSize on cold-start bursts (recent demand)
	// and decays back toward MinSize once demand subsides.
	MaxSize int `json:"maxSize,omitempty"`
	// IdleTTLSeconds overrides the warm-pod idle reaping TTL for pods created
	// from this pool. Defaults to SandboxMatrix.sessionTTL * 2 when unset.
	IdleTTLSeconds int `json:"idleTTLSeconds,omitempty"`
	// NodeSelector constrains which nodes pool pods may land on (KIP-30 M3.3).
	// Merged into the warm pod spec's nodeSelector; the controller additionally
	// adds a required affinity on nodes whose sandbox.k8e.io/runtime-classes
	// annotation covers the pool's RuntimeClass (mirrored to node labels).
	NodeSelector map[string]string `json:"nodeSelector,omitempty"`
}

type SandboxWarmPoolStatus struct {
	ReadyCount   int `json:"readyCount,omitempty"`
	PendingCount int `json:"pendingCount,omitempty"`
}

// +genclient
// +k8s:deepcopy-gen:interfaces=k8s.io/apimachinery/pkg/runtime.Object

// SandboxTemplate defines the pod template used for sandbox sessions.
// KIP-31 M0 makes it the authoritative template record: a session created
// from the template inherits its image, runtime class, resources and env.
type SandboxTemplate struct {
	metav1.TypeMeta   `json:",inline"`
	metav1.ObjectMeta `json:"metadata,omitempty"`

	Spec   SandboxTemplateSpec   `json:"spec,omitempty"`
	Status SandboxTemplateStatus `json:"status,omitempty"`
}

// SandboxTemplateSpec is the reusable, named environment a session is created
// from. Every field is optional; an empty spec means "the default template"
// (the cluster's default image + default runtime class).
type SandboxTemplateSpec struct {
	RuntimeClass   string              `json:"runtimeClass,omitempty"`
	AllowedHosts   []string            `json:"allowedHosts,omitempty"`
	ResourceLimits corev1.ResourceList `json:"resourceLimits,omitempty"`
	Image          string              `json:"image,omitempty"`
	// Env is baked into every session created from the template. It must pass
	// the create-time env validation rules (KIP-31 §8).
	Env map[string]string `json:"env,omitempty"`
	// Workdir is the default exec workdir (used from M3 on).
	Workdir string `json:"workdir,omitempty"`
	// User is the default exec user (used from M3 on).
	User string `json:"user,omitempty"`
	// StartCmd runs at session start (M3, KIP-31 §4.4).
	StartCmd string `json:"startCmd,omitempty"`
	// ReadyCmd is the readiness gate for StartCmd (M3).
	ReadyCmd string `json:"readyCmd,omitempty"`
	// Parent is the base template (E2B fromTemplate).
	Parent string `json:"parent,omitempty"`
	// Tags are version labels; "name:tag" references match against them.
	Tags []string `json:"tags,omitempty"`
	// Steps are the recorded build steps (M1 records them; M0 is declarative).
	Steps []TemplateStep `json:"steps,omitempty"`
}

// Ensure resource package is used
var _ = resource.Quantity{}

// Template metadata keys shared by the gateway resolver (KIP-31 §3) and the
// E2B registry endpoints: the alias annotation keeps the original E2B
// spelling of a template name (E2B allows `_`, K8s object names do not), and
// the tenant label scopes a template to one tenant.
const (
	// TemplateAliasAnnotation records the original E2B template name a
	// SandboxTemplate was created under, so "my_template" resolves to the
	// same template as its normalized DNS-1123 name.
	TemplateAliasAnnotation = "sandbox.k8e.io/e2b-alias"
	// TemplateTenantLabel scopes a SandboxTemplate to a tenant. An unlabelled
	// template belongs to the default tenant, mirroring the Secret tenant
	// label convention.
	TemplateTenantLabel = "sandbox.k8e.io/tenant"
)

// TemplateStep is one recorded build layer (E2B's instruction set, KIP-31 §1.4).
type TemplateStep struct {
	// Type is the step kind: COPY | RUN | ENV | WORKDIR | USER.
	Type string `json:"type"`
	// Args are the type-specific arguments (§1.4).
	Args []string `json:"args,omitempty"`
	// FilesHash is the sha256 of the COPY payload.
	FilesHash string `json:"filesHash,omitempty"`
	// Force bypasses the cache for this layer.
	Force bool `json:"force,omitempty"`
}

// TemplateWorkspace is the golden workspace artifact a built template's
// sessions are seeded from (KIP-31 §2.2).
type TemplateWorkspace struct {
	// ArtifactPVC holds the exported golden workspace tar.
	ArtifactPVC string `json:"artifactPVC,omitempty"`
	// Digest is the sha256 of the exported tar (content addressing).
	Digest string `json:"digest,omitempty"`
	// SizeBytes is the tar size (seed cost).
	SizeBytes int64 `json:"sizeBytes,omitempty"`
	// BuiltFrom is the build that produced this workspace.
	BuiltFrom string `json:"builtFrom,omitempty"`
}

// SandboxTemplateStatus is what the build controller resolves the template
// into: the artifact a session is seeded from, and the last build
// (KIP-31 §2.1). M0 records the phase; the workspace is populated from M2 on.
type SandboxTemplateStatus struct {
	// Phase is Ready | Building | Error.
	Phase string `json:"phase,omitempty"`
	// Workspace is the golden workspace artifact (M2).
	Workspace *TemplateWorkspace `json:"workspace,omitempty"`
	// LastBuild is the last build ID.
	LastBuild string `json:"lastBuild,omitempty"`
	// BuiltAt is when the last build finished.
	BuiltAt *metav1.Time `json:"builtAt,omitempty"`
}

// +genclient
// +k8s:deepcopy-gen:interfaces=k8s.io/apimachinery/pkg/runtime.Object

// SandboxTemplateBuild is one build attempt on a SandboxTemplate (KIP-31
// §2.1: templates are declarations, builds are runs — a Deployment and its
// ReplicaSets). The spec carries the E2B build request verbatim; the status
// mirrors the E2B build status vocabulary so the SDK's polling loop works
// unmodified.
type SandboxTemplateBuild struct {
	metav1.TypeMeta   `json:",inline"`
	metav1.ObjectMeta `json:"metadata,omitempty"`

	Spec   SandboxTemplateBuildSpec   `json:"spec,omitempty"`
	Status SandboxTemplateBuildStatus `json:"status,omitempty"`
}

// SandboxTemplateBuildSpec is the E2B build request recorded verbatim
// (POST /v2/templates/{id}/builds/{bid} body, KIP-31 §1.4).
type SandboxTemplateBuildSpec struct {
	// TemplateRef is the SandboxTemplate name this build produces.
	TemplateRef string `json:"templateRef"`
	// FromImage is the E2B base image the build session runs.
	FromImage string `json:"fromImage,omitempty"`
	// FromTemplate is the E2B parent template reference.
	FromTemplate string `json:"fromTemplate,omitempty"`
	// Steps are the build layers, in order.
	Steps []TemplateStep `json:"steps,omitempty"`
	// StartCmd runs at the end of the build (E2B semantics); K8E records it
	// and re-runs it per session (KIP-31 D1).
	StartCmd string `json:"startCmd,omitempty"`
	// ReadyCmd is the readiness gate for StartCmd.
	ReadyCmd string `json:"readyCmd,omitempty"`
	// Force bypasses the per-build cache (E2B force / skipCache).
	Force bool `json:"force,omitempty"`
	// CPUCount / MemoryMB / MinFreeDiskMB are the build-session limits.
	CPUCount      int32 `json:"cpuCount,omitempty"`
	MemoryMB      int32 `json:"memoryMB,omitempty"`
	MinFreeDiskMB int32 `json:"minFreeDiskMb,omitempty"`
	// Tags are assigned to the resulting template version.
	Tags []string `json:"tags,omitempty"`
	// Files are the uploaded COPY payloads staged for this build.
	Files []TemplateFile `json:"files,omitempty"`
}

// SandboxTemplateBuildStatus is the build's progress. Phase uses the K8E
// vocabulary (Pending | Building | Ready | Error | Expired); the E2B status
// endpoint maps it onto the SDK's building|waiting|ready|error vocabulary.
type SandboxTemplateBuildStatus struct {
	// Phase is Pending | Building | Ready | Error | Expired.
	Phase string `json:"phase,omitempty"`
	// BuildID echoes the build ID (metadata.name).
	BuildID string `json:"buildID,omitempty"`
	// SessionID is the build sandbox executing the steps.
	SessionID string `json:"sessionID,omitempty"`
	// Digest is the sha256 of the produced workspace artifact (M2 records it;
	// M1 leaves it empty and reports readiness from the step execution).
	Digest string `json:"digest,omitempty"`
	// Error is the build failure reason (terminal Error phase).
	Error string `json:"error,omitempty"`
	// StartedAt / EndedAt bound the build.
	StartedAt *metav1.Time `json:"startedAt,omitempty"`
	EndedAt   *metav1.Time `json:"endedAt,omitempty"`
	// LogLines is the log cursor the status endpoint slices at (KIP-31 D8).
	LogLines int `json:"logLines,omitempty"`
}

// Build phases (K8E vocabulary). The E2B status endpoint maps them onto the
// SDK's building|waiting|ready|error vocabulary (waiting = Pending, building
// = Building, ready = Ready, error = Error/Expired).
const (
	BuildPhasePending  string = "Pending"
	BuildPhaseBuilding string = "Building"
	BuildPhaseReady    string = "Ready"
	BuildPhaseError    string = "Error"
	BuildPhaseExpired  string = "Expired"
)

// +k8s:deepcopy-gen:interfaces=k8s.io/apimachinery/pkg/runtime.Object

// SandboxTemplateBuildList is the list kind for SandboxTemplateBuild.
type SandboxTemplateBuildList struct {
	metav1.TypeMeta `json:",inline"`
	metav1.ListMeta `json:"metadata"`
	Items           []SandboxTemplateBuild `json:"items"`
}

// TemplateFile is one uploaded COPY payload staged in the artifact store
// (KIP-31 §2.1).
type TemplateFile struct {
	// Hash is the sha256 the SDK addresses the payload by (the E2B filesHash).
	Hash string `json:"hash"`
	// Source is the original relative path (diagnostics only).
	Source string `json:"source,omitempty"`
	// SizeBytes is the payload size (seed cost).
	SizeBytes int64 `json:"sizeBytes,omitempty"`
	// Staged reports the payload is present in the staging area.
	Staged bool `json:"staged,omitempty"`
}

// TemplateBuildCacheAnnotation records the per-build cache key (KIP-31 §5.3)
// on a finished build, so an identical rebuild can short-circuit.
const TemplateBuildCacheAnnotation = "sandbox.k8e.io/build-cache-key"
