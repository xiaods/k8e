package grpc

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/sirupsen/logrus"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/resource"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/util/intstr"
	"k8s.io/client-go/dynamic"
	"k8s.io/client-go/kubernetes"

	sandboxv1 "github.com/xiaods/k8e/pkg/sandboxmatrix/api/v1alpha1"
	"github.com/xiaods/k8e/pkg/sandboxmatrix/config"
	pb "github.com/xiaods/k8e/pkg/sandboxmatrix/grpc/pb/sandbox/v1"
)

const (
	// SandboxAPIGroup is the K8E API group for sandbox CRDs.
	SandboxAPIGroup   = "k8e.sh"
	sandboxAPIGroup   = SandboxAPIGroup
	sandboxAPIVersion = SandboxAPIGroup + "/v1alpha1"

	maxDepth = 1

	// DefaultNamespace is the default Kubernetes namespace for sandbox
	// workloads (warm pools, sessions, and their pods). It is only a fallback:
	// the effective namespace is threaded from --sandbox-namespace /
	// SandboxConfig.Namespace through NewOrchestrator and ServerConfig so no
	// component silently hardcodes it.
	DefaultNamespace = config.DefaultSandboxNamespace
	// sandboxNS aliases DefaultNamespace for in-package call sites and tests
	// that operate on the default namespace.
	sandboxNS = DefaultNamespace

	labelState        = "sandbox.k8e.io/state"
	labelSessionID    = "sandbox.k8e.io/session-id"
	labelRuntimeClass = "sandbox.k8e.io/runtime-class"
	stateWarm         = "warm"
	stateActive       = "active"

	// defaultTenantID is the bucket a session falls into when the caller sends
	// no tenant. The CLI sends this value client-side by default
	// (pkg/sandboxcli/session.go), so server-side normalization keeps the CLI
	// and MCP paths in one scope instead of two.
	defaultTenantID = "default"
	// workspaceVolumeName is the pod volume mounted at /workspace by sandboxd;
	// its backing claim is what makes a session persistent.
	workspaceVolumeName = "workspace"
	// workspacePVCPrefix names session-owned claims: "workspace-<sessionID>".
	workspacePVCPrefix = "workspace-"
	// workspacePVCStorageClass/workspacePVCSize are the storage shape of every
	// workspace claim, session-owned or pool-owned.
	workspacePVCStorageClass = "local-path"
	workspacePVCSize         = "1Gi"
	// WarmWorkspacePVCPrefix generates names for pool-owned workspace claims,
	// provisioned one-per-warm-pod by the warm-pool controller.
	WarmWorkspacePVCPrefix = "workspace-warm-"

	// LabelState is the pod label key for sandbox state (warm/active).
	LabelState = labelState
	// StateWarm marks a pod as a pre-warmed sandbox.
	StateWarm = stateWarm
	// StateActive marks a pod as an active sandbox session.
	StateActive = stateActive
	// StateResetting marks a pod that is being reset before returning to warm pool.
	StateResetting = "resetting"

	// LabelRuntimeClass records the runtime a sandbox pod was booted with, so warm
	// pods are only claimed by sessions requesting the same RuntimeClass.
	LabelRuntimeClass = labelRuntimeClass
	sandboxImage      = "ghcr.io/xiaods/k8e-sandbox:latest"
)

var (
	sessionGVR = schema.GroupVersionResource{Group: sandboxAPIGroup, Version: "v1alpha1", Resource: "sandboxsessions"}
	cnpGVR     = schema.GroupVersionResource{Group: "cilium.io", Version: "v2", Resource: "ciliumnetworkpolicies"}
	matrixGVR  = schema.GroupVersionResource{Group: sandboxAPIGroup, Version: "v1alpha1", Resource: "sandboxmatrices"}
)

type pendingApproval struct {
	action    string
	sessionID string
	approved  chan bool
	createdAt time.Time
}

// approvalTTL is how long a pending approval waits before auto-expiry.
const approvalTTL = 5 * time.Minute

// randomHex returns n cryptographically random bytes, hex-encoded.
//
// Session, sub-agent and background-run identifiers are capabilities: they are
// the only thing a caller presents to reach a session. A timestamp-derived ID
// (sess-<UnixNano>) is enumerable, so a caller that guesses one can reach a
// session it does not own. crypto/rand makes enumeration infeasible.
func randomHex(n int) string {
	b := make([]byte, n)
	if _, err := rand.Read(b); err != nil {
		// crypto/rand failing is unrecoverable for an identifier; fall back to
		// a timestamp so we never mint an empty or duplicate ID.
		return strconv.FormatInt(time.Now().UnixNano(), 16)
	}
	return hex.EncodeToString(b)
}

// Orchestrator handles session lifecycle, sub-agent creation, and confirm_action gating.
type Orchestrator struct {
	k8s     kubernetes.Interface
	dynamic dynamic.Interface
	// namespace is the Kubernetes namespace sandbox sessions, pods, PVCs and
	// CNPs live in. Threaded from SandboxConfig.Namespace (--sandbox-namespace).
	namespace   string
	mu          sync.Mutex
	approvals   map[string]*pendingApproval
	runRegistry map[string]string // run_id → session_id

	// KIP-24 service exposure registry: session_id → live tunnel entries.
	exposeMu sync.Mutex
	exposed  map[string][]*ExposedEntry
	// exposeURLBase is the public gateway base URL for restored exposures.
	exposeURLBase string

	// warmPodHealthCheck decides whether a warm pod's sandboxd is actually ready to
	// serve on :2024 before the pod is claimed for a session. Overridable in tests.
	warmPodHealthCheck func(ctx context.Context, pod *corev1.Pod) bool

	// OnWarmClaim, when non-nil, is invoked after a session successfully claims a
	// warm pod. The sandboxmatrix controller wires it to an immediate pool refill
	// instead of waiting for the next reconcile tick.
	OnWarmClaim func()

	// claim accounting for the SandboxMatrix status surface.
	claimedFromWarm     atomic.Int64
	coldStarts          atomic.Int64
	claimLatencyTotalMs atomic.Int64
	claimCount          atomic.Int64

	// maxBackgroundRuns caps concurrently-registered background runs per
	// session. Matches the KIP-16 M12 recommendation (capped, reaped
	// background execution) and KIP-15 G9 Perplexity parity.
	maxBackgroundRuns int

	// fqdnEgressEnabled enables Cilium toFQDNs egress rules for sessions with
	// allowedHosts (requires the Cilium DNS proxy; see KIP-16 M10 / #510).
	fqdnEgressEnabled bool

	// defaultImage is the image cold-started session pods run. KIP-31 P0
	// unifies it with the warm-pool path: both honor --sandbox-default-image
	// (threaded from SandboxConfig.DefaultImage), and a resolved template
	// image (M0) overrides it per session.
	defaultImage string
	// allowedRuntimes is the configured runtime-class allowlist (KIP-31);
	// nil/empty means the built-in knownRuntimeClasses default set.
	allowedRuntimes map[string]struct{}
}

func NewOrchestrator(k8s kubernetes.Interface, dyn dynamic.Interface, namespace string) *Orchestrator {
	if namespace == "" {
		namespace = DefaultNamespace
	}
	return &Orchestrator{
		k8s:                k8s,
		dynamic:            dyn,
		namespace:          namespace,
		approvals:          make(map[string]*pendingApproval),
		runRegistry:        make(map[string]string),
		exposed:            make(map[string][]*ExposedEntry),
		warmPodHealthCheck: defaultWarmPodHealthCheck,
		maxBackgroundRuns:  defaultMaxBackgroundRuns,
		defaultImage:       sandboxImage,
	}
}

// SetDefaultImage overrides the image cold-started session pods run
// (--sandbox-default-image). The warm pool reads the same setting through
// SandboxConfig.DefaultImage, so both pod paths resolve images the same way
// (KIP-31 P0).
func (o *Orchestrator) SetDefaultImage(image string) {
	if image == "" {
		return
	}
	o.mu.Lock()
	defer o.mu.Unlock()
	o.defaultImage = image
}

// SetAllowedRuntimes configures the runtime-class allowlist templates may
// pin and sessions may use (KIP-31: the gateway resolver and the build
// controller validate against it). Empty or unset keeps the built-in default
// set (gvisor, kata, firecracker) — without this a template could pin a
// runtime the operator excluded.
func (o *Orchestrator) SetAllowedRuntimes(list []string) {
	if len(list) == 0 {
		return
	}
	set := make(map[string]struct{}, len(list))
	for _, rc := range list {
		if rc = strings.TrimSpace(rc); rc != "" {
			set[rc] = struct{}{}
		}
	}
	if len(set) == 0 {
		return
	}
	o.mu.Lock()
	defer o.mu.Unlock()
	o.allowedRuntimes = set
}

// runtimeClassAllowed reports whether a template's pinned runtime class is
// usable: the configured allowlist when set, the built-in default set
// otherwise.
func (o *Orchestrator) runtimeClassAllowed(rc string) bool {
	o.mu.Lock()
	defer o.mu.Unlock()
	if len(o.allowedRuntimes) > 0 {
		_, ok := o.allowedRuntimes[rc]
		return ok
	}
	_, ok := knownRuntimeClasses[rc]
	return ok
}

// allowedRuntimesString renders the effective allowlist for error messages.
func (o *Orchestrator) allowedRuntimesString() string {
	o.mu.Lock()
	defer o.mu.Unlock()
	if len(o.allowedRuntimes) > 0 {
		names := make([]string, 0, len(o.allowedRuntimes))
		for rc := range o.allowedRuntimes {
			names = append(names, rc)
		}
		sort.Strings(names)
		return strings.Join(names, ", ")
	}
	return "gvisor, kata, firecracker"
}

// defaultWarmPodHealthCheck reports whether a warm pod's sandboxd is actually
// ready to serve on :2024 before the pod is claimed for a session. It requires
// the kubelet Ready condition (driven by the TCP readiness probe on the sandbox
// container) plus an application-layer readiness handshake: a bare TCP dial is
// not a reliable readiness signal (the socket can be open before sandboxd
// finished initialization), so we call sandboxd's /ready endpoint and require
// status=="ready". The TCP dial is kept only as a fallback for sandboxd images
// that predate the /ready endpoint.
func defaultWarmPodHealthCheck(ctx context.Context, pod *corev1.Pod) bool {
	if pod.Status.Phase != corev1.PodRunning || pod.Status.PodIP == "" {
		return false
	}
	if !PodReadyCondition(pod) {
		return false
	}
	hostPort := net.JoinHostPort(pod.Status.PodIP, strconv.Itoa(sandboxdPort))
	if readyHandshake(ctx, hostPort) {
		return true
	}
	// Fallback: older sandboxd images without /ready. Keep a short timeout.
	dialer := &net.Dialer{Timeout: 1500 * time.Millisecond}
	conn, err := dialer.DialContext(ctx, "tcp", hostPort)
	if err != nil {
		return false
	}
	_ = conn.Close()
	return true
}

// readyHandshake performs the application-layer readiness check against
// sandboxd's /ready endpoint. It returns true only when sandboxd answers
// 200 with status=="ready" (venv may still be initializing; a bare TCP dial
// cannot tell).
func readyHandshake(ctx context.Context, hostPort string) bool {
	reqCtx, cancel := context.WithTimeout(ctx, 1500*time.Millisecond)
	defer cancel()
	req, err := http.NewRequestWithContext(reqCtx, http.MethodPost,
		"http://"+hostPort+"/ready", http.NoBody)
	if err != nil {
		return false
	}
	client := &http.Client{Timeout: 1500 * time.Millisecond}
	resp, err := client.Do(req)
	if err != nil {
		return false
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return false
	}
	var body struct {
		Status string `json:"status"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&body); err != nil {
		return false
	}
	return body.Status == "ready"
}

// PodReadyCondition returns true when the pod's Ready condition is True.
// Exported for use by the sandboxmatrix controller (warm pod recycling).
func PodReadyCondition(pod *corev1.Pod) bool {
	for _, c := range pod.Status.Conditions {
		if c.Type == corev1.PodReady && c.Status == corev1.ConditionTrue {
			return true
		}
	}
	return false
}

// SetFQDNEGressEnabled toggles Cilium toFQDNs enforcement for allowedHosts.
// When false (default), egress stays blanket world:53/443 regardless of
// allowedHosts (KIP-16 M10 / issue #510).
func (o *Orchestrator) SetFQDNEGressEnabled(enabled bool) {
	o.mu.Lock()
	defer o.mu.Unlock()
	o.fqdnEgressEnabled = enabled
}

func (o *Orchestrator) fqdnEnabled() bool {
	o.mu.Lock()
	defer o.mu.Unlock()
	return o.fqdnEgressEnabled
}

// defaultTTL is used when the session has no explicit TTL (0 = no expiry).
const defaultTTL = 0

// Metrics returns warm-claim vs cold-start counters and the average pod
// acquisition latency in milliseconds. Used to surface pool hit rate and
// startup behavior in the SandboxMatrix status.
func (o *Orchestrator) Metrics() (claimedFromWarm, coldStarts, avgClaimLatencyMs int64) {
	claimedFromWarm = o.claimedFromWarm.Load()
	coldStarts = o.coldStarts.Load()
	total := o.claimLatencyTotalMs.Load()
	n := o.claimCount.Load()
	if n > 0 {
		avgClaimLatencyMs = total / n
	}
	return
}

// recordClaim updates claim metrics after a successful pod acquisition.
func (o *Orchestrator) recordClaim(start time.Time, warm bool) {
	o.claimLatencyTotalMs.Add(time.Since(start).Milliseconds())
	o.claimCount.Add(1)
	if warm {
		o.claimedFromWarm.Add(1)
	} else {
		o.coldStarts.Add(1)
	}
}

func (o *Orchestrator) CreateSession(ctx context.Context, req *pb.CreateSessionRequest) (*sandboxv1.SandboxSession, error) {
	matrixHosts, ttl, cpu, memory := o.getMatrixConfig(ctx)
	return o.createSessionWithTTL(ctx, req, ttl, matrixHosts, cpu, memory)
}

// CheckCapacity returns nil if there is sufficient node memory for a new sandbox pod.
// Returns ResourceExhausted with a human-readable message when the pool is full.
func (o *Orchestrator) CheckCapacity(ctx context.Context) error {
	allocatable, err := o.nodeMemoryAllocatable(ctx)
	if err != nil {
		return err
	}
	allocatableCPU, err := o.nodeCPUAllocatable(ctx)
	if err != nil {
		return err
	}

	pods, err := o.k8s.CoreV1().Pods(o.namespace).List(ctx, metav1.ListOptions{
		LabelSelector: labelState,
	})
	if err != nil {
		return fmt.Errorf("capacity check: list pods: %w", err)
	}

	// A pod that has terminated (Failed/Succeeded) holds no memory — the
	// container is gone. Counting it made the node look full when it was
	// nearly empty: the 9 dead sandbox pods left behind by the sandboxd
	// mkdir panic summed to 4.5GiB of memory limits, so CheckCapacity
	// reported "warm pool full" while the node was using 34% of its
	// memory. Dead pods are reclaimed by the controller (detectResetting),
	// but capacity must not depend on that sweep having run.
	live := liveSandboxPods(pods)
	usedMemory := sumPodMemoryLimits(live)
	available := allocatable.Value() * 9 / 10
	perPod := podMemoryLimit(live)

	if available-usedMemory < perPod {
		return status.Errorf(codes.ResourceExhausted,
			"warm pool full: %d pods, %s/%s used. Please wait and retry, or add more memory.",
			len(live.Items),
			resource.NewQuantity(usedMemory, resource.BinarySI).String(),
			resource.NewQuantity(allocatable.Value(), resource.BinarySI).String(),
		)
	}

	// CPU is the other half of the capacity check, and it is the one that
	// binds first on a small node: 13 sandbox pods x 500m = 6.5 CPU on a
	// 4-CPU node. The memory check passed (the node was at 47% memory) so
	// the request was admitted — and the pod then sat Pending forever
	// ("0/1 nodes are available: 1 Insufficient cpu"), holding a slot and
	// starving every other sandbox. The scheduler's own CPU accounting is
	// what has to be respected, so count CPU requests the same way.
	usedCPU := sumPodCPURequests(live)
	perPodCPU := podCPURequest(live)
	if perPodCPU > 0 && allocatableCPU > 0 {
		availCPU := allocatableCPU * 9 / 10
		if availCPU-usedCPU < perPodCPU {
			return status.Errorf(codes.ResourceExhausted,
				"warm pool full: %d pods, %s/%s cpu used. Please wait and retry, or add more cpu.",
				len(live.Items),
				resource.NewQuantity(usedCPU, resource.DecimalSI).String(),
				resource.NewQuantity(allocatableCPU, resource.DecimalSI).String(),
			)
		}
	}
	return nil
}

// nodeCPUAllocatable returns the allocatable CPU of the first node, or 0 when
// the node does not report one.
//
// A node that does not report CPU cannot be CPU-constrained as far as the
// scheduler is concerned either, so 0 means "skip the CPU comparison" — it
// must NOT be an error, or a session create would fail on a node that has
// memory to spare.
func (o *Orchestrator) nodeCPUAllocatable(ctx context.Context) (int64, error) {
	nodes, err := o.k8s.CoreV1().Nodes().List(ctx, metav1.ListOptions{})
	if err != nil {
		return 0, fmt.Errorf("capacity check: list nodes: %w", err)
	}
	if len(nodes.Items) == 0 {
		return 0, fmt.Errorf("capacity check: no nodes found")
	}
	cpu := nodes.Items[0].Status.Allocatable.Cpu()
	if cpu == nil || cpu.IsZero() {
		return 0, nil
	}
	return cpu.MilliValue(), nil
}

// sumPodCPURequests returns the sum of the CPU requests across the pods.
// The scheduler places pods on REQUESTS, not limits, so this is the number
// that decides whether another pod fits.
func sumPodCPURequests(pods *corev1.PodList) int64 {
	var used int64
	for i := range pods.Items {
		pod := &pods.Items[i]
		for _, container := range pod.Spec.Containers {
			if cpu, ok := container.Resources.Requests[corev1.ResourceCPU]; ok {
				used += cpu.MilliValue()
			}
		}
	}
	return used
}

// podCPURequest estimates the per-pod CPU request from the first pod, or
// falls back to 500m.
func podCPURequest(pods *corev1.PodList) int64 {
	if len(pods.Items) == 0 {
		return 500
	}
	for _, container := range pods.Items[0].Spec.Containers {
		if cpu, ok := container.Resources.Requests[corev1.ResourceCPU]; ok {
			return cpu.MilliValue()
		}
	}
	return 500
}

// liveSandboxPods returns the pods that still occupy node resources: the
// ones that have not reached a terminal phase. A pod in Pending still
// reserves its scheduling budget, so it counts.
func liveSandboxPods(pods *corev1.PodList) *corev1.PodList {
	live := &corev1.PodList{}
	for i := range pods.Items {
		pod := &pods.Items[i]
		if pod.Status.Phase == corev1.PodFailed || pod.Status.Phase == corev1.PodSucceeded {
			continue
		}
		live.Items = append(live.Items, *pod)
	}
	return live
}

// nodeMemoryAllocatable returns the allocatable memory of the first node.
func (o *Orchestrator) nodeMemoryAllocatable(ctx context.Context) (*resource.Quantity, error) {
	nodes, err := o.k8s.CoreV1().Nodes().List(ctx, metav1.ListOptions{})
	if err != nil {
		return nil, fmt.Errorf("capacity check: list nodes: %w", err)
	}
	if len(nodes.Items) == 0 {
		return nil, fmt.Errorf("capacity check: no nodes found")
	}
	allocatable := nodes.Items[0].Status.Allocatable.Memory()
	if allocatable == nil || allocatable.IsZero() {
		return nil, fmt.Errorf("capacity check: node %s has no allocatable memory", nodes.Items[0].Name)
	}
	return allocatable, nil
}

// sumPodMemoryLimits returns the sum of memory limits across all containers in the pod list.
func sumPodMemoryLimits(pods *corev1.PodList) int64 {
	var used int64
	for i := range pods.Items {
		pod := &pods.Items[i]
		for _, container := range pod.Spec.Containers {
			if mem, ok := container.Resources.Limits[corev1.ResourceMemory]; ok {
				used += mem.Value()
			}
		}
	}
	return used
}

// podMemoryLimit estimates the per-pod memory from the first pod, or falls back to 512Mi.
func podMemoryLimit(pods *corev1.PodList) int64 {
	if len(pods.Items) == 0 {
		return 512 * 1024 * 1024
	}
	for _, container := range pods.Items[0].Spec.Containers {
		if mem, ok := container.Resources.Limits[corev1.ResourceMemory]; ok {
			return mem.Value()
		}
	}
	return 512 * 1024 * 1024
}

func (o *Orchestrator) CreateSessionWithTTL(ctx context.Context, req *pb.CreateSessionRequest, ttl int) (*sandboxv1.SandboxSession, error) {
	return o.createSessionWithTTL(ctx, req, ttl, nil, "", "")
}

// getMatrixConfig reads defaultAllowedHosts, sessionTTL, and resourceLimits from the first SandboxMatrix CRD.
func (o *Orchestrator) getMatrixConfig(ctx context.Context) (allowedHosts []string, ttl int, cpu, memory string) {
	list, err := o.dynamic.Resource(matrixGVR).Namespace(o.namespace).List(ctx, metav1.ListOptions{})
	if err != nil || len(list.Items) == 0 {
		return nil, defaultTTL, "", ""
	}
	obj := list.Items[0].Object
	ttlVal, _, _ := unstructured.NestedInt64(obj, "spec", "sessionTTL")
	ttl = int(ttlVal)
	raw, _, _ := unstructured.NestedStringSlice(obj, "spec", "defaultAllowedHosts")
	cpu, _, _ = unstructured.NestedString(obj, "spec", "resourceLimits", "cpu")
	memory, _, _ = unstructured.NestedString(obj, "spec", "resourceLimits", "memory")
	return raw, ttl, cpu, memory
}

// resolveCreateTenant resolves the tenant a session create runs under: the
// request's tenant, the shared default when empty, and the caller's bound
// tenant when the API key carries one. An explicit tenant that differs from
// the bound one is rejected rather than silently rewritten, so the caller
// notices the mismatch instead of filing the session under a tenant it
// cannot see; an omitted tenant defaults to the bound one.
func resolveCreateTenant(ctx context.Context, req *pb.CreateSessionRequest) (string, error) {
	tenantID := req.TenantId
	if tenantID == "" {
		tenantID = defaultTenantID
	}
	if bound, ok := callerTenantFromContext(ctx); ok {
		if req.TenantId != "" && req.TenantId != bound {
			return "", status.Errorf(codes.PermissionDenied,
				"API key is bound to tenant %q; requested tenant %q", bound, req.TenantId)
		}
		tenantID = bound
	}
	return tenantID, nil
}

// sessionParams carries the effective create parameters
// createSessionWithTTL assembles from the request, the SandboxMatrix
// defaults and — KIP-31 M0 — a resolved template. One struct so the template
// application can be extracted behind the complexity gate without a
// seven-value return.
type sessionParams struct {
	runtimeClass string
	image        string
	cpu          string
	memory       string
	allowedHosts []string
	env          map[string]string
	templateName string
}

// applyTemplate resolves the request's template reference and pins the
// template's overrides onto the params (KIP-31 M0): runtime class, image,
// resource limits, the egress allowlist fallback (an explicit request
// allowlist wins) and the baked env (caller env wins per key). A
// runtime-class alias or an absent reference pins nothing.
func (o *Orchestrator) applyTemplate(ctx context.Context, req *pb.CreateSessionRequest, tenantID string, p *sessionParams) error {
	if req.GetTemplate() == "" && req.GetTemplateTag() == "" {
		return nil
	}
	tpl, err := o.resolveTemplate(ctx, req.GetTemplate(), req.GetTemplateTag(), tenantID)
	if err != nil {
		return err
	}
	if tpl == nil {
		return nil
	}
	p.templateName = tpl.Name
	if tpl.RuntimeClass != "" {
		p.runtimeClass = tpl.RuntimeClass
	}
	if tpl.Image != "" {
		p.image = tpl.Image
	}
	if tpl.CPU != "" {
		p.cpu = tpl.CPU
	}
	if tpl.Memory != "" {
		p.memory = tpl.Memory
	}
	if len(tpl.AllowedHosts) > 0 && len(p.allowedHosts) == 0 {
		p.allowedHosts = tpl.AllowedHosts
	}
	p.env = mergeTemplateEnv(tpl.Env, req.Env)
	// The merged map (template env baked in under the caller's overrides)
	// must pass the same session env rules as a caller-only env: the template
	// env was validated at template-create time, but the union can still
	// exceed the key-count/size limits or introduce a reserved key.
	if err := validateSessionEnv(p.env); err != nil {
		return status.Errorf(codes.InvalidArgument, "template env: %v", err)
	}
	return nil
}

func (o *Orchestrator) createSessionWithTTL(ctx context.Context, req *pb.CreateSessionRequest, ttl int, matrixDefaultHosts []string, matrixCPU, matrixMemory string) (*sandboxv1.SandboxSession, error) {
	if err := validateSessionEnv(req.Env); err != nil {
		return nil, status.Errorf(codes.InvalidArgument, "env: %v", err)
	}
	sessionID := req.SessionId
	if sessionID == "" {
		sessionID = "sess-" + randomHex(16)
	}
	runtimeClass := req.RuntimeClass
	if runtimeClass == "" {
		runtimeClass = "gvisor"
	}
	// KIP-31 P0: cold-started pods run the configured default image (the same
	// one the warm pool boots); a resolved template image overrides it (M0).
	image := o.defaultImage
	if image == "" {
		image = sandboxImage
	}

	now := time.Now()
	// Request allowed_hosts; the template's allowlist and the
	// SandboxMatrix.spec.defaultAllowedHosts fill in that order (most
	// specific first) below, once the template is resolved.
	allowedHosts := req.AllowedHosts
	if err := validateSecretRefs(req.SecretRefs); err != nil {
		return nil, status.Errorf(codes.InvalidArgument, "secret_refs: %v", err)
	}
	// A session is always tenant-scoped: an empty caller tenant means the
	// shared default bucket — the same value the CLI sends by default — so the
	// CLI and the MCP adapter land in one scope instead of two. Isolation
	// (allowed hosts, sub-agent boundaries, listing) is tenant-based; storage
	// no longer is: every session is PVC-backed now, because a warm claim
	// carries its own pre-provisioned workspace claim.
	tenantID, terr := resolveCreateTenant(ctx, req)
	if terr != nil {
		return nil, terr
	}

	// KIP-31 M0: resolve the template reference server-side, in the gateway,
	// so the e2b layer and the native gRPC surface resolve identically (the
	// SandboxTemplate CRD is the single source of truth). A resolved template
	// pins the image, runtime class and resources, bakes its env into the
	// session (caller env wins per key) and fills the egress allowlist.
	params := &sessionParams{
		runtimeClass: runtimeClass,
		image:        image,
		cpu:          matrixCPU,
		memory:       matrixMemory,
		allowedHosts: allowedHosts,
		env:          req.Env,
	}
	if err := o.applyTemplate(ctx, req, tenantID, params); err != nil {
		return nil, err
	}
	if len(params.allowedHosts) == 0 && len(matrixDefaultHosts) > 0 {
		params.allowedHosts = matrixDefaultHosts
	}

	session := &sandboxv1.SandboxSession{
		TypeMeta:   metav1.TypeMeta{APIVersion: sandboxAPIVersion, Kind: "SandboxSession"},
		ObjectMeta: metav1.ObjectMeta{Name: sessionID, Namespace: o.namespace},
		Spec: sandboxv1.SandboxSessionSpec{
			TenantID:     tenantID,
			AllowedHosts: params.allowedHosts,
			RuntimeClass: params.runtimeClass,
			Depth:        0,
			Env:          params.env,
			SecretRefs:   pbSecretRefsToAPI(req.SecretRefs),
			TemplateRef:  params.templateName,
		},
	}
	// Use the CREATED object (with its assigned resourceVersion) for the
	// status update below — UpdateStatus on the stale in-memory object (RV "")
	// is rejected by the apiserver with a conflict, and the swallowed error
	// left every session with an empty status (phase/podIP never persisted;
	// KIP-24 expose proxying 503'd with "session has no pod IP yet").
	created, err := o.createSession(ctx, session)
	if err != nil {
		return nil, err
	}
	session = created
	if session == nil {
		return nil, status.Errorf(codes.Internal, "create session %s: empty response", sessionID)
	}

	// Every session is persistent: prefer a warm pod (its workspace PVC was
	// provisioned at pod boot and comes with the claim), else cold-start with a
	// dedicated session PVC attached. A running pod's volumes are fixed at boot,
	// so persistency cannot be added after the fact — the pool exists to make it
	// cheap.
	pod, pvcName, err := o.claimOrCreatePod(ctx, sessionID, params.runtimeClass, "" /* claim-or-provision */, params.cpu, params.memory, params.image)
	if err != nil {
		// A failed claim leaves two objects behind: the session CRD created
		// above, and (on the cold path) the workspace PVC that
		// ensureWorkspacePVC just provisioned. The GC only reaps sessions
		// whose ExpiresAt has passed, and a session that never became Active
		// has no ExpiresAt at all - so without this rollback both would
		// linger for the lifetime of the cluster. Reclaim them here.
		o.rollbackFailedCreate(ctx, sessionID, pvcName)
		return nil, err
	}

	session.Status.Phase = sandboxv1.SandboxPhaseActive
	session.Status.PodName = pod.Name
	session.Status.PodIP = pod.Status.PodIP
	session.Status.WorkspacePVC = pvcName
	session.Status.CreatedAt = &metav1.Time{Time: now}
	if ttl > 0 {
		t := metav1.NewTime(now.Add(time.Duration(ttl) * time.Second))
		session.Status.ExpiresAt = &t
	}
	o.updateSessionStatus(ctx, session)

	return session, o.applySessionCNP(ctx, session)
}

// rollbackFailedCreate reclaims what a failed session create left behind: the
// SandboxSession CRD and, on the cold-start path, the workspace PVC that was
// provisioned for it.
//
// The PVC is only deleted when it carries this session's own label
// (deleteSessionWorkspacePVC checks it), so a claim that belongs to the warm
// pool — or to a session that merely shares the name — is never touched.
// The CRD deletion is guarded the same way: a session that already exists is
// not ours to remove.
//
// Every step is best-effort and logged: the caller is already returning the
// original error, and a cleanup failure must not mask it.
func (o *Orchestrator) rollbackFailedCreate(ctx context.Context, sessionID, pvcName string) {
	if pvcName != "" {
		o.deleteSessionWorkspacePVC(ctx, pvcName, sessionID)
	}
	if derr := o.dynamic.Resource(sessionGVR).Namespace(o.namespace).Delete(ctx, sessionID, metav1.DeleteOptions{}); derr != nil && !errors.IsNotFound(derr) {
		logrus.Warnf("sandbox: rollback session %s after failed create: %v", sessionID, derr)
	}
}

func (o *Orchestrator) DestroySession(ctx context.Context, sessionID string) error {
	session, err := o.getSession(ctx, sessionID)
	if err != nil {
		return err
	}
	// mark Terminating before cleanup so observers can detect in-progress deletion
	session.Status.Phase = sandboxv1.SandboxPhaseTerminating
	o.updateSessionStatus(ctx, session)

	// M11: destroy-step ledger (ephemeral-sandbox TeardownTransaction analog).
	// Completed steps are recorded on the session so a crash-resumed destroy
	// skips them; the ledger is observable on the CRD.
	done := destroyStepsDone(session)

	// 1. Delete CNP
	if !done["cnp"] {
		o.deleteCNP(ctx, session)
		o.markDestroyStep(ctx, sessionID, "cnp")
	}

	// 2. Find the pod by session-id label and reset its workspace
	podIP, podName := o.findPodBySession(ctx, sessionID)
	if podIP == "" && session.Status.PodName != "" {
		// Fallback: fake clients may not support label selectors; use pod name from session
		pod, err := o.k8s.CoreV1().Pods(o.namespace).Get(ctx, session.Status.PodName, metav1.GetOptions{})
		if err == nil {
			podIP = pod.Status.PodIP
			podName = pod.Name
		}
	}
	if podIP != "" && !done["workspace"] {
		resetOK := o.resetWorkspace(ctx, podIP)
		o.markDestroyStep(ctx, sessionID, "workspace")
		// 3. Relabel pod: active → resetting, remove session-id — or delete it
		// when it is already dead.
		if podName != "" {
			o.disposeSessionPod(ctx, sessionID, podName, resetOK)
			o.markDestroyStep(ctx, sessionID, "release")
		}
	}

	// 4. Delete the workspace claim when no pod returned to the pool. A live
	// pod keeps its PVC: sandboxd wipes it and the pod recirculates. But a
	// paused session's pod is already gone, and a crashed session's pod never
	// came back — their claims would leak bound-forever. Ownership is the
	// session label on the claim (set at claim time): a sub-agent child shares
	// its parent's claim and must never delete it.
	//
	// The pod must be GONE, not merely un-IP'd: a pod that is still Pending
	// (its claim not yet bound, the scheduler still placing it) has no IP
	// yet, and deleting its claim would leave the pod referencing a claim
	// that does not exist — it can then never be scheduled ("persistentvolumeclaim
	// ... not found") and holds a slot forever.
	if session.Status.WorkspacePVC != "" && podName == "" {
		o.deleteSessionWorkspacePVC(ctx, session.Status.WorkspacePVC, sessionID)
	}

	// 5. Delete Session CRD (pod and PVC survive, return to pool)
	return o.dynamic.Resource(sessionGVR).Namespace(o.namespace).Delete(ctx, sessionID, metav1.DeleteOptions{})
}

// destroyStepAnnotation records completed destroy steps (comma-separated) on
// the session CRD so a resumed destroy is idempotent (KIP-16 M11).
const destroyStepAnnotation = "sandbox.k8e.io/destroy-steps"

// destroyStepsDone reads the destroy-step ledger annotation.
func destroyStepsDone(session *sandboxv1.SandboxSession) map[string]bool {
	done := map[string]bool{}
	for _, s := range strings.Split(session.Annotations[destroyStepAnnotation], ",") {
		if s != "" {
			done[s] = true
		}
	}
	return done
}

// markDestroyStep appends a completed step to the session's destroy ledger.
func (o *Orchestrator) markDestroyStep(ctx context.Context, sessionID, step string) {
	session, err := o.getSession(ctx, sessionID)
	if err != nil {
		return
	}
	if session.Annotations == nil {
		session.Annotations = map[string]string{}
	}
	cur := session.Annotations[destroyStepAnnotation]
	if strings.Contains(cur, step) {
		return
	}
	if cur != "" {
		cur += ","
	}
	session.Annotations[destroyStepAnnotation] = cur + step
	o.updateSession(ctx, session)
}

// updateSession persists a session's spec+metadata (not just status).
func (o *Orchestrator) updateSession(ctx context.Context, session *sandboxv1.SandboxSession) {
	u, err := sessionToUnstructured(session)
	if err != nil {
		return
	}
	o.dynamic.Resource(sessionGVR).Namespace(session.Namespace).Update(ctx, u, metav1.UpdateOptions{}) //nolint:errcheck
}

// findPodBySession returns pod IP and name for a session by label, or empty strings.
func (o *Orchestrator) findPodBySession(ctx context.Context, sessionID string) (string, string) {
	pods, err := o.k8s.CoreV1().Pods(o.namespace).List(ctx, metav1.ListOptions{
		LabelSelector: labelSessionID + "=" + sessionID,
	})
	if err != nil || len(pods.Items) == 0 {
		return "", ""
	}
	return pods.Items[0].Status.PodIP, pods.Items[0].Name
}

// resetWorkspace calls sandboxd's /workspace/reset endpoint and waits for completion.
// It reports whether the reset actually happened: a dead sandboxd (the pod's
// PID 1 crashed) refuses the connection, and the caller must not then treat
// the pod as recyclable — its workspace was never wiped.
func (o *Orchestrator) resetWorkspace(ctx context.Context, podIP string) bool {
	url := fmt.Sprintf("http://%s:2024/workspace/reset", podIP)
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, url, http.NoBody)
	if err != nil {
		return false
	}
	httpCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	req = req.WithContext(httpCtx)

	client := &http.Client{Timeout: 10 * time.Second}
	resp, err := client.Do(req)
	if err != nil {
		return false
	}
	defer resp.Body.Close()
	if _, err := io.Copy(io.Discard, resp.Body); err != nil {
		return false
	}
	return resp.StatusCode == http.StatusOK
}

// disposeSessionPod decides what happens to a session's pod when the
// session is destroyed.
//
// A pod whose container has terminated (Failed: sandboxd exited and
// RestartPolicy Never leaves it dead) can never serve a session again, and
// the workspace reset could not have wiped it — so handing it back to the
// pool would hand a dirty workspace to the next session. Delete it, claim
// and all.
//
// A pod that is still running is recycled even when the reset failed: a
// failed reset can be transient (the daemon was briefly unreachable), and
// deleting a healthy pod would throw away a working sandbox on a network
// blip.
func (o *Orchestrator) disposeSessionPod(ctx context.Context, sessionID, podName string, resetOK bool) {
	if o.podTerminated(ctx, podName) {
		logrus.Infof("sandbox: pod %s is terminated — deleting it instead of recycling it into the pool", podName)
		o.deletePodAndClaim(ctx, podName)
		return
	}
	if !resetOK {
		logrus.Infof("sandbox: workspace reset failed for %s (pod %s) — recycling the pod anyway", sessionID, podName)
	}
	o.releasePod(ctx, podName)
}

// releasePod relabels a pod from active to resetting and removes session-id label.
func (o *Orchestrator) releasePod(ctx context.Context, podName string) {
	pod, err := o.k8s.CoreV1().Pods(o.namespace).Get(ctx, podName, metav1.GetOptions{})
	if err != nil {
		return
	}
	if pod.Labels == nil {
		pod.Labels = make(map[string]string)
	}
	pod.Labels[labelState] = StateResetting
	delete(pod.Labels, labelSessionID)
	o.k8s.CoreV1().Pods(o.namespace).Update(ctx, pod, metav1.UpdateOptions{}) //nolint:errcheck
	// The claim follows the pod back into the pool: drop the session label so a
	// later destroy of this session cannot delete a claim another session may
	// already have claimed.
	o.setWorkspacePVCSession(ctx, workspacePVCOf(pod), "")
}

// podTerminated reports whether a pod's container has already exited, i.e.
// the pod can never serve a session again. A Failed pod is the shape a
// crashed sandboxd leaves behind (RestartPolicy Never).
func (o *Orchestrator) podTerminated(ctx context.Context, podName string) bool {
	pod, err := o.k8s.CoreV1().Pods(o.namespace).Get(ctx, podName, metav1.GetOptions{})
	if err != nil {
		return false
	}
	return pod.Status.Phase == corev1.PodFailed || pod.Status.Phase == corev1.PodSucceeded
}

// deletePodAndClaim removes a pod that can no longer serve a session,
// together with the workspace claim backing it.
//
// It is the counterpart of releasePod for the case where the pod is NOT
// recyclable: its sandboxd is dead, so the workspace was never reset and the
// pod must not go back into the pool. The claim has no life apart from the
// pod (a running pod's volumes cannot be swapped), so it goes too — leaving
// it behind would strand a bound claim and block the slot a refill needs.
func (o *Orchestrator) deletePodAndClaim(ctx context.Context, podName string) {
	pod, err := o.k8s.CoreV1().Pods(o.namespace).Get(ctx, podName, metav1.GetOptions{})
	if err != nil {
		return
	}
	claim := workspacePVCOf(pod)
	if err := o.k8s.CoreV1().Pods(o.namespace).Delete(ctx, podName, metav1.DeleteOptions{}); err != nil && !errors.IsNotFound(err) {
		logrus.Warnf("sandbox: delete pod %s: %v", podName, err)
		return
	}
	if claim != "" {
		if derr := o.k8s.CoreV1().PersistentVolumeClaims(o.namespace).Delete(ctx, claim, metav1.DeleteOptions{}); derr != nil && !errors.IsNotFound(derr) {
			logrus.Warnf("sandbox: delete workspace PVC %s of pod %s: %v", claim, podName, derr)
		}
	}
}

// ListActiveSessions returns all Active SandboxSessions in the given namespace.
func (o *Orchestrator) ListActiveSessions(ctx context.Context, namespace string) ([]*sandboxv1.SandboxSession, error) {
	return o.listSessions(ctx, namespace, string(sandboxv1.SandboxPhaseActive))
}

// ListAllSessions returns every session in the namespace regardless of phase.
// The GC needs it: a paused session still owns its workspace PVC, and its
// expiry timer keeps running while paused.
func (o *Orchestrator) ListAllSessions(ctx context.Context, namespace string) ([]*sandboxv1.SandboxSession, error) {
	return o.listSessions(ctx, namespace, "all")
}

// listSessions returns sessions in namespace filtered by phase.
// phase empty or "Active" → Active only; "all" → every phase.
func (o *Orchestrator) listSessions(ctx context.Context, namespace, phase string) ([]*sandboxv1.SandboxSession, error) {
	list, err := o.dynamic.Resource(sessionGVR).Namespace(namespace).List(ctx, metav1.ListOptions{})
	if err != nil {
		return nil, err
	}
	wantAll := phase == "all"
	if phase == "" {
		phase = string(sandboxv1.SandboxPhaseActive)
	}
	var result []*sandboxv1.SandboxSession
	callerTenant, scoped := callerTenantFromContext(ctx)
	for i := range list.Items {
		s, err := unstructuredToSession(&list.Items[i])
		if err != nil {
			continue
		}
		// A tenant-bound caller only sees its own sessions.
		if scoped && s.Spec.TenantID != callerTenant {
			continue
		}
		if wantAll || string(s.Status.Phase) == phase {
			result = append(result, s)
		}
	}
	return result, nil
}

// defaultMaxBackgroundRuns is the default cap on concurrently registered
// background runs per session.
const defaultMaxBackgroundRuns = 5

// countBackgroundRuns returns how many run_registry entries point at sessionID.
func (o *Orchestrator) countBackgroundRuns(sessionID string) int32 {
	o.mu.Lock()
	defer o.mu.Unlock()
	var n int32
	for _, sid := range o.runRegistry {
		if sid == sessionID {
			n++
		}
	}
	return n
}

// countAllBackgroundRuns returns the total number of registered background runs
// across all sessions (used by the Prometheus gauge).
func (o *Orchestrator) countAllBackgroundRuns() int32 {
	o.mu.Lock()
	defer o.mu.Unlock()
	return int32(len(o.runRegistry))
}

func (o *Orchestrator) RunSubAgent(ctx context.Context, req *pb.RunSubAgentRequest) (*pb.RunSubAgentResponse, error) {
	parent, err := o.getSession(ctx, req.ParentSessionId)
	if err != nil {
		return nil, status.Errorf(codes.NotFound, "parent session not found: %v", err)
	}
	if parent.Spec.Depth >= maxDepth {
		return nil, status.Errorf(codes.PermissionDenied, "max depth %d reached", maxDepth)
	}

	// Sub-agents share the parent's workspace for file-based IPC, which requires
	// the parent to own a real PVC. Every session since the PVC-backed warm pool
	// owns one, so this only fires for a legacy parent booted on EmptyDir.
	parentPVC := parent.Status.WorkspacePVC
	if parentPVC == "" {
		return nil, status.Errorf(codes.FailedPrecondition,
			"parent session %s has no shared workspace (legacy EmptyDir pod)", req.ParentSessionId)
	}

	childID := fmt.Sprintf("%s-sub-%s", req.ParentSessionId, randomHex(8))
	child := &sandboxv1.SandboxSession{
		TypeMeta:   metav1.TypeMeta{APIVersion: sandboxAPIVersion, Kind: "SandboxSession"},
		ObjectMeta: metav1.ObjectMeta{Name: childID, Namespace: o.namespace},
		Spec: sandboxv1.SandboxSessionSpec{
			TenantID:        parent.Spec.TenantID,
			AllowedHosts:    parent.Spec.AllowedHosts,
			RuntimeClass:    parent.Spec.RuntimeClass,
			ParentSessionID: req.ParentSessionId,
			Depth:           parent.Spec.Depth + 1,
			Env:             parent.Spec.Env,
			SecretRefs:      append([]sandboxv1.SecretRef(nil), parent.Spec.SecretRefs...),
		},
	}
	created, cerr := o.createSession(ctx, child)
	if cerr != nil {
		return nil, status.Errorf(codes.Internal, "create sub-agent: %v", cerr)
	}
	child = created

	// M1 workspace-session reuse (KIP-16 L1 / issue #514): the sub-agent shares
	// the parent's pod + sandboxd instead of provisioning a new pod. The child
	// inherits the parent's PodIP for exec routing but deliberately has NO own
	// PodName and NO own CNP — so DestroySession/GC only delete the child CRD
	// and never reset the shared pod's workspace or release it back to the pool.
	child.Status.Phase = sandboxv1.SandboxPhaseActive
	child.Status.PodIP = parent.Status.PodIP
	child.Status.WorkspacePVC = parentPVC
	child.Status.CreatedAt = &metav1.Time{Time: time.Now()}
	o.updateSessionStatus(ctx, child)

	return &pb.RunSubAgentResponse{SessionId: childID}, nil
}

// authorizeApproval returns the pending approval the caller may act on, or an
// error when the approval does not exist or belongs to a session the caller
// cannot see. Approval IDs are bearer capabilities, so a denial is reported as
// NotFound (a cross-tenant caller must not learn the approval exists) and the
// pending approval is dropped: an approval a second tenant could reach has
// already leaked. Unbound callers (loopback / keys without a tenant) keep full
// access.
func (o *Orchestrator) authorizeApproval(ctx context.Context, approvalID string) (*pendingApproval, error) {
	o.mu.Lock()
	pa, ok := o.approvals[approvalID]
	o.mu.Unlock()
	if !ok {
		return nil, status.Errorf(codes.NotFound, "approval %s not found", approvalID)
	}
	// The approval is bound to a session, so a tenant-bound caller may only
	// reach approvals for sessions it can see. A session that no longer exists
	// is left alone: nothing is left to isolate and the approval is inert.
	if pa.sessionID != "" {
		if _, rawErr := o.getSessionRaw(ctx, pa.sessionID); rawErr == nil {
			if _, err := o.getSession(ctx, pa.sessionID); err != nil {
				o.mu.Lock()
				delete(o.approvals, approvalID)
				o.mu.Unlock()
				return nil, status.Errorf(codes.NotFound, "approval %s not found", approvalID)
			}
		}
	}
	return pa, nil
}

func (o *Orchestrator) ConfirmAction(ctx context.Context, req *pb.ConfirmActionRequest) (*pb.ConfirmActionResponse, error) {
	if req.ApprovalId != "" {
		pa, err := o.authorizeApproval(ctx, req.ApprovalId)
		if err != nil {
			return nil, err
		}
		select {
		case approved := <-pa.approved:
			o.mu.Lock()
			delete(o.approvals, req.ApprovalId)
			o.mu.Unlock()
			return &pb.ConfirmActionResponse{ApprovalId: req.ApprovalId, Approved: approved}, nil
		case <-ctx.Done():
			o.mu.Lock()
			delete(o.approvals, req.ApprovalId)
			o.mu.Unlock()
			return nil, status.Errorf(codes.Canceled, "cancelled")
		case <-time.After(approvalTTL):
			o.mu.Lock()
			delete(o.approvals, req.ApprovalId)
			o.mu.Unlock()
			return nil, status.Errorf(codes.DeadlineExceeded, "approval timed out after %v", approvalTTL)
		}
	}

	// A caller may only open an approval for a session it can see. A session
	// that does not exist yet is left alone: there is nothing to isolate and
	// the approval is inert until an action consumes it.
	if req.SessionId != "" {
		if _, rawErr := o.getSessionRaw(ctx, req.SessionId); rawErr == nil {
			if _, err := o.getSession(ctx, req.SessionId); err != nil {
				return nil, status.Errorf(codes.NotFound, "session %s not found", req.SessionId)
			}
		}
	}

	// Approval IDs are bearer capabilities consumed by ApproveAction, so they
	// must be unpredictable (they used to be approval-<sessionID>-<UnixNano>).
	approvalID := "approval-" + randomHex(16)
	o.mu.Lock()
	o.approvals[approvalID] = &pendingApproval{action: req.Action, sessionID: req.SessionId, approved: make(chan bool, 1), createdAt: time.Now()}
	o.mu.Unlock()
	return &pb.ConfirmActionResponse{ApprovalId: approvalID, Approved: false}, nil
}

func (o *Orchestrator) Approve(approvalID string, approved bool) error {
	o.mu.Lock()
	pa, ok := o.approvals[approvalID]
	o.mu.Unlock()
	if !ok {
		return fmt.Errorf("approval %s not found", approvalID)
	}
	pa.approved <- approved
	return nil
}

// ApproveAction resolves a pending approval (external approval via gRPC).
func (o *Orchestrator) ApproveAction(ctx context.Context, req *pb.ApproveActionRequest) (*pb.ApproveActionResponse, error) {
	// Approve() takes no context, so the tenant gate lives here: it mirrors
	// ConfirmAction exactly — an approval is bound to a session, and a
	// tenant-bound caller may only approve approvals for sessions it can see.
	// Approving by ID alone let a second tenant settle another tenant's
	// confirmation flow.
	if _, err := o.authorizeApproval(ctx, req.ApprovalId); err != nil {
		return nil, err
	}
	if err := o.Approve(req.ApprovalId, req.Approved); err != nil {
		return nil, status.Errorf(codes.NotFound, "approval %s: %v", req.ApprovalId, err)
	}
	return &pb.ApproveActionResponse{Ok: true}, nil
}

// StartApprovalGC periodically cleans expired pending approvals from disconnected clients.
func (o *Orchestrator) StartApprovalGC(ctx context.Context) {
	ticker := time.NewTicker(60 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			o.mu.Lock()
			cutoff := time.Now().Add(-approvalTTL)
			for id, pa := range o.approvals {
				if pa.createdAt.Before(cutoff) {
					close(pa.approved)
					delete(o.approvals, id)
				}
			}
			o.mu.Unlock()
		}
	}
}

// ExecBackground submits a background command to the sandboxd and registers the run_id.
// env is the session's non-sensitive environment map (applied at exec time).
func (o *Orchestrator) ExecBackground(ctx context.Context, sessionID, command string, timeout int32, workdir string, env map[string]string) (string, error) {
	if o.countBackgroundRuns(sessionID) >= int32(o.maxBackgroundRuns) {
		return "", status.Errorf(codes.ResourceExhausted,
			"background run limit reached (%d active runs); poll or wait for completion before submitting more",
			o.maxBackgroundRuns)
	}
	podIP, err := o.getPodIPBySession(ctx, sessionID)
	if err != nil {
		return "", err
	}

	runID := sessionID + "-bg-" + randomHex(8)
	body, _ := json.Marshal(sandboxdBackgroundBody(sessionID, command, runID, timeout, workdir, env))

	url := fmt.Sprintf("http://%s:%d/exec/background", podIP, 2024)
	req, _ := http.NewRequestWithContext(ctx, http.MethodPost, url, bytes.NewReader(body))
	req.Header.Set("Content-Type", "application/json")
	resp, err := bgSandboxdClient.Do(req)
	if err != nil {
		return "", fmt.Errorf("sandboxd background submit: %w", err)
	}
	defer resp.Body.Close()

	var result struct {
		Status string `json:"status"`
	}
	if derr := decodeSandboxdResponse(resp.Body, &result); derr != nil {
		return "", fmt.Errorf("sandboxd background submit: %w", derr)
	}

	o.mu.Lock()
	o.runRegistry[runID] = sessionID
	o.mu.Unlock()

	// M6: persist the run_id on the session CRD so a gateway restart can
	// rebuild the registry (ephemeral-sandbox recover_sandboxes analog).
	o.recordRunOnSession(ctx, sessionID, runID)

	return runID, nil
}

// PollRun checks the status of a background task and returns results when complete.
func (o *Orchestrator) PollRun(ctx context.Context, runID string) (*pb.PollRunResponse, error) {
	o.mu.Lock()
	sessionID, ok := o.runRegistry[runID]
	o.mu.Unlock()
	if !ok {
		return nil, fmt.Errorf("run %s not found", runID)
	}
	// Explicit ownership check: a run belongs to a session, so resolve the
	// session through the tenant-gated path BEFORE contacting sandboxd. Without
	// this the runRegistry lookup turned a run_id (itself a bearer capability)
	// into a sandboxd address while the tenant gate was only an implicit side
	// effect of the pod-IP lookup. A denial is reported as NotFound: a caller
	// from another tenant must not learn the run exists. Unbound callers
	// (loopback / keys without a tenant) keep full access.
	if _, err := o.getSession(ctx, sessionID); err != nil {
		return nil, status.Errorf(codes.NotFound, "run %s not found", runID)
	}

	podIP, err := o.getPodIPBySession(ctx, sessionID)
	if err != nil {
		return nil, err
	}

	url := fmt.Sprintf("http://%s:%d/exec/background/%s", podIP, 2024, runID)
	req, _ := http.NewRequestWithContext(ctx, http.MethodGet, url, http.NoBody)
	resp, err := bgSandboxdClient.Do(req)
	if err != nil {
		return nil, fmt.Errorf("sandboxd poll: %w", err)
	}
	defer resp.Body.Close()

	var result pb.PollRunResponse
	// A malformed body must surface as an error. Returning the zero value
	// made a background run that produced output look like a run that
	// produced nothing at all — the caller had no way to tell the two
	// apart, and the real bytes were silently dropped.
	if derr := decodeSandboxdResponse(resp.Body, &result); derr != nil {
		return nil, fmt.Errorf("sandboxd poll: %w", derr)
	}
	return &result, nil
}

// backgroundRunAnnotation lists run_ids registered on a session (comma-
// separated); used to rebuild the in-memory run registry after a gateway
// restart (KIP-16 M6 / ephemeral-sandbox recover_sandboxes analog).
const backgroundRunAnnotation = "sandbox.k8e.io/background-runs"

// recordRunOnSession appends a run_id to the session CRD annotation so the
// registry survives gateway restarts.
func (o *Orchestrator) recordRunOnSession(ctx context.Context, sessionID, runID string) {
	session, err := o.getSession(ctx, sessionID)
	if err != nil {
		return
	}
	if session.Annotations == nil {
		session.Annotations = map[string]string{}
	}
	cur := session.Annotations[backgroundRunAnnotation]
	if cur != "" {
		cur += ","
	}
	session.Annotations[backgroundRunAnnotation] = cur + runID
	o.updateSession(ctx, session)
}

// RebuildRunRegistry scans Session CRDs and rebuilds the run_registry on startup
// from the persisted run_id annotations (KIP-16 M6).
func (o *Orchestrator) RebuildRunRegistry(ctx context.Context, namespace string) {
	sessions, err := o.dynamic.Resource(sessionGVR).Namespace(namespace).List(ctx, metav1.ListOptions{})
	if err != nil {
		return
	}
	o.mu.Lock()
	defer o.mu.Unlock()
	for _, s := range sessions.Items {
		sessionID := s.GetName()
		annos := s.GetAnnotations()
		for _, runID := range strings.Split(annos[backgroundRunAnnotation], ",") {
			if runID == "" {
				continue
			}
			if _, exists := o.runRegistry[runID]; !exists {
				o.runRegistry[runID] = sessionID
			}
		}
	}
}

// getPodIPBySession returns the pod IP for a session, polling if needed.
func (o *Orchestrator) getPodIPBySession(ctx context.Context, sessionID string) (string, error) {
	session, err := o.getSession(ctx, sessionID)
	if err != nil {
		return "", err
	}
	if session.Status.PodIP != "" {
		return session.Status.PodIP, nil
	}
	// Poll for pod IP
	pods, err := o.k8s.CoreV1().Pods(o.namespace).List(ctx, metav1.ListOptions{
		LabelSelector: labelSessionID + "=" + sessionID,
	})
	if err != nil || len(pods.Items) == 0 || pods.Items[0].Status.PodIP == "" {
		return "", fmt.Errorf("session %s has no pod IP", sessionID)
	}
	return pods.Items[0].Status.PodIP, nil
}

var bgSandboxdClient = &http.Client{Timeout: 10 * time.Second}

// --- internal helpers ---

func (o *Orchestrator) getSession(ctx context.Context, sessionID string) (*sandboxv1.SandboxSession, error) {
	sess, err := o.getSessionRaw(ctx, sessionID)
	if err != nil {
		return nil, err
	}
	// Tenant isolation (KIP-30 principle 6): a caller whose API key is bound to
	// a tenant may only reach sessions in that tenant. A caller without a
	// binding (loopback, or a key with no tenant) keeps full access, so
	// single-tenant installs are unaffected.
	if tenant, bound := callerTenantFromContext(ctx); bound && sess.Spec.TenantID != tenant {
		// Report NotFound rather than PermissionDenied: a caller from another
		// tenant must not learn that the session exists.
		return nil, status.Errorf(codes.NotFound, "session %s not found", sessionID)
	}
	return sess, nil
}

// getSessionRaw fetches a session without tenant enforcement. Internal callers
// that need the object regardless of the caller's tenant (cleanup, pruning)
// use this; request-scoped code must use getSession.
func (o *Orchestrator) getSessionRaw(ctx context.Context, sessionID string) (*sandboxv1.SandboxSession, error) {
	u, err := o.dynamic.Resource(sessionGVR).Namespace(o.namespace).Get(ctx, sessionID, metav1.GetOptions{})
	if err != nil {
		return nil, err
	}
	return unstructuredToSession(u)
}

func (o *Orchestrator) createSession(ctx context.Context, session *sandboxv1.SandboxSession) (*sandboxv1.SandboxSession, error) {
	u, err := sessionToUnstructured(session)
	if err != nil {
		return nil, err
	}
	created, err := o.dynamic.Resource(sessionGVR).Namespace(o.namespace).Create(ctx, u, metav1.CreateOptions{})
	if err != nil {
		return nil, err
	}
	// Return the created object so callers keep its resourceVersion for
	// follow-up status updates.
	return unstructuredToSession(created)
}

func (o *Orchestrator) updateSessionStatus(ctx context.Context, session *sandboxv1.SandboxSession) {
	u, err := sessionToUnstructured(session)
	if err != nil {
		logrus.Errorf("sandbox: session %s to unstructured: %v", session.Name, err)
		return
	}
	if _, err := o.dynamic.Resource(sessionGVR).Namespace(o.namespace).UpdateStatus(ctx, u, metav1.UpdateOptions{}); err != nil {
		// Never swallow: a failed status write leaves phase/podIP empty, which
		// breaks expose proxying ("session has no pod IP yet") and pause/resume.
		logrus.Errorf("sandbox: update session %s status: %v", session.Name, err)
	}
}

func (o *Orchestrator) claimOrCreatePod(ctx context.Context, sessionID, runtimeClass, pvcName, cpu, memory, image string) (*corev1.Pod, string, error) {
	start := time.Now()
	// A caller that already owns a PVC (resume) must cold-start with it
	// attached: warm pods boot with their own pre-provisioned claim and a
	// running pod's volumes cannot be swapped, so a warm claim and its PVC are
	// inseparable. A caller without one claims a warm pod — the claim comes
	// with it.
	if pvcName == "" {
		warm, err := o.k8s.CoreV1().Pods(o.namespace).List(ctx, metav1.ListOptions{
			LabelSelector: labelState + "=" + stateWarm,
		})
		if err == nil {
			for i := range warm.Items {
				pod := &warm.Items[i]
				// Only claim warm pods whose sandboxd is actually serving on :2024.
				// A Running pod may still be booting sandboxd, or sandboxd may have
				// died silently; claiming either one makes the first Exec fail.
				if !o.warmPodHealthCheck(ctx, pod) {
					continue
				}
				// A warm pod booted with a different RuntimeClass must not be adopted:
				// gVisor vs Kata have different isolation/network semantics. Pods
				// created before the runtime label existed (no label) stay claimable
				// by any runtime for backward compatibility.
				if rc := pod.Labels[labelRuntimeClass]; rc != "" && rc != runtimeClass {
					continue
				}
				// A warm pod without a workspace claim predates the PVC-backed pool
				// (EmptyDir era); claiming it would hand the session no persistent
				// workspace. Left unclaimed, the idle reaper retires it and the
				// pool refills with PVC-backed pods.
				if workspacePVCOf(pod) == "" {
					continue
				}
				// atomic claim: use resourceVersion for optimistic locking
				pod.Labels[labelState] = stateActive
				pod.Labels[labelSessionID] = sessionID
				updated, uerr := o.k8s.CoreV1().Pods(o.namespace).Update(ctx, pod, metav1.UpdateOptions{})
				if uerr == nil {
					o.recordClaim(start, true)
					// Pool just shrank by one: ask the controller to refill now.
					if o.OnWarmClaim != nil {
						o.OnWarmClaim()
					}
					claim := workspacePVCOf(updated)
					// Ownership: destroy only reclaims a claim that carries this
					// session's label; an unlabeled claim belongs to the pool.
					o.setWorkspacePVCSession(ctx, claim, sessionID)
					return updated, claim, nil
				}
				// conflict means another request claimed it first — try next warm pod
			}
		}
		// Nothing claimable: provision the session's own claim and cold-start
		// with it attached.
		p, pvcErr := o.ensureWorkspacePVC(ctx, sessionID)
		if pvcErr != nil {
			return nil, "", pvcErr
		}
		pvcName = p
	}
	pod := &corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{
			Name:      fmt.Sprintf("sandbox-%s", sessionID),
			Namespace: o.namespace,
			Labels: map[string]string{
				labelState:        stateActive,
				labelSessionID:    sessionID,
				labelRuntimeClass: runtimeClass,
			},
			Annotations: GvisorAnnotations(runtimeClass),
		},
		Spec: sandboxPodSpec(runtimeClass, pvcName, cpu, memory, image),
	}
	created, cerr := o.k8s.CoreV1().Pods(o.namespace).Create(ctx, pod, metav1.CreateOptions{})
	if cerr == nil {
		o.recordClaim(start, false)
	}
	return created, pvcName, cerr
}

func sandboxPodSpec(runtimeClass, pvcName, cpu, memory, image string) corev1.PodSpec {
	if image == "" {
		image = sandboxImage
	}
	return SandboxPodSpec(runtimeClass, pvcName, cpu, memory, image)
}

// SandboxPodSpec builds a PodSpec for a sandbox session. Exported for use by the controller.
// Set pvcName to empty string to use an EmptyDir volume instead of a PVC.
func SandboxPodSpec(runtimeClass, pvcName, cpu, memory, image string) corev1.PodSpec {
	if cpu == "" {
		cpu = "500m"
	}
	if memory == "" {
		memory = "512Mi"
	}
	vol := corev1.Volume{Name: "workspace"}
	if pvcName != "" {
		vol.VolumeSource = corev1.VolumeSource{
			PersistentVolumeClaim: &corev1.PersistentVolumeClaimVolumeSource{ClaimName: pvcName},
		}
	} else {
		vol.VolumeSource = corev1.VolumeSource{EmptyDir: &corev1.EmptyDirVolumeSource{}}
	}
	// TCP health probes on :2024: kubelet reflects sandboxd readiness in the pod's
	// Ready condition, which the warm-pool claim path and the recycling controller
	// both rely on. StartupProbe gives a slow image pull / sandboxd boot a budget
	// before readiness starts counting failures.
	probe := &corev1.Probe{
		ProbeHandler: corev1.ProbeHandler{
			TCPSocket: &corev1.TCPSocketAction{Port: intstr.FromInt(sandboxdPort)},
		},
	}
	spec := corev1.PodSpec{
		Containers: []corev1.Container{{
			Name:  "sandbox",
			Image: image,
			// Pull only when the image is not already on the node. The
			// default (Always for a :latest tag) made every sandbox pod
			// re-pull the image from the registry, which defeats any
			// air-gapped or locally-patched deployment and adds seconds of
			// latency to every cold start. A digest-pinned image is
			// immutable, so re-pulling it can only ever fetch the same
			// bytes.
			ImagePullPolicy: corev1.PullIfNotPresent,
			Ports:           []corev1.ContainerPort{{ContainerPort: sandboxdPort}},
			Resources: corev1.ResourceRequirements{
				Limits: corev1.ResourceList{
					corev1.ResourceCPU:    resource.MustParse(cpu),
					corev1.ResourceMemory: resource.MustParse(memory),
				},
			},
			SecurityContext: &corev1.SecurityContext{ReadOnlyRootFilesystem: boolPtr(true)},
			VolumeMounts:    []corev1.VolumeMount{{Name: "workspace", MountPath: "/workspace"}},
			StartupProbe: &corev1.Probe{
				ProbeHandler:     probe.ProbeHandler,
				PeriodSeconds:    2,
				FailureThreshold: 30, // up to ~60s budget for sandboxd boot
			},
			ReadinessProbe: &corev1.Probe{
				ProbeHandler:     probe.ProbeHandler,
				PeriodSeconds:    5,
				TimeoutSeconds:   2,
				FailureThreshold: 3,
			},
		}},
		Volumes:       []corev1.Volume{vol},
		DNSPolicy:     corev1.DNSDefault,
		RestartPolicy: corev1.RestartPolicyNever,
		// sandboxd is a static Zig binary that never talks to the Kubernetes API,
		// so the default ServiceAccount token is an unnecessary credential
		// inside an untrusted, agent-controlled workload. Do not mount it.
		AutomountServiceAccountToken: boolPtr(false),
	}
	if runtimeClass != "" {
		spec.RuntimeClassName = &runtimeClass
	}
	return spec
}

func boolPtr(b bool) *bool { return &b }

// GvisorAnnotations returns pod annotations required for gVisor to work with
// Cilium eBPF. The default netstack mode processes network in userspace,
// bypassing Cilium's eBPF programs attached to veth pairs. Host network mode
// forwards syscalls to the pod's kernel network namespace instead.
func GvisorAnnotations(runtimeClass string) map[string]string {
	if runtimeClass == "gvisor" {
		return map[string]string{"gvisor.dev/network": "host"}
	}
	return nil
}

// PauseSession releases a sandbox's pod (CPU/memory) while keeping the
// workspace PVC and the Session CRD, so a later ResumeSession comes back
// with the filesystem intact — E2B pause semantics (KIP-18). Every session
// since the PVC-backed warm pool is pauseable; the one refusal left is a
// legacy session whose workspace is still an EmptyDir (pod booted before
// the pool carried claims): pausing it would silently lose the workspace.
// The honest refusal matches Dormice's pause memory:false (filesystem
// only) semantics — pause without a persistent filesystem is not pause.
func (o *Orchestrator) PauseSession(ctx context.Context, sessionID string) error {
	session, err := o.getSession(ctx, sessionID)
	if err != nil {
		return err
	}
	if session.Status.Phase != sandboxv1.SandboxPhaseActive {
		return status.Errorf(codes.FailedPrecondition,
			"session %s is not active (phase=%s)", sessionID, session.Status.Phase)
	}
	// The live pod is the authority on the workspace's backing volume: a
	// session whose status lost the claim but still runs on a claimed pod can
	// self-heal here instead of being refused.
	var pod *corev1.Pod
	if _, name := o.findPodBySession(ctx, sessionID); name != "" {
		if p, gerr := o.k8s.CoreV1().Pods(o.namespace).Get(ctx, name, metav1.GetOptions{}); gerr == nil {
			pod = p
		}
	} else if session.Status.PodName != "" {
		// label selector failed (apiserver hiccup, missing label): fall back to
		// the pod name recorded on the session, mirroring DestroySession, so an
		// active session's pod is not silently left running as an orphan.
		if p, gerr := o.k8s.CoreV1().Pods(o.namespace).Get(ctx, session.Status.PodName, metav1.GetOptions{}); gerr == nil {
			pod = p
		}
	}
	if session.Status.WorkspacePVC == "" && pod != nil {
		session.Status.WorkspacePVC = workspacePVCOf(pod)
	}
	if session.Status.WorkspacePVC == "" {
		return status.Errorf(codes.FailedPrecondition,
			"session %s has an EmptyDir workspace (legacy pod); pause requires a PVC-backed session", sessionID)
	}
	// An active session with no discoverable pod is an inconsistent state:
	// marking it Paused would orphan the (possibly still running) pod. Refuse
	// instead of silently succeeding, so callers (auto-pause, HTTP handler)
	// can retry or destroy.
	if pod == nil && session.Status.PodName != "" {
		return status.Errorf(codes.Internal,
			"pause: pod %s not found for active session %s", session.Status.PodName, sessionID)
	}

	// Delete the pod (CPU/memory released); the PVC and CRD survive.
	// A best-effort workspace flush would belong here (none exists yet);
	// the PVC persists regardless.
	if pod != nil {
		// A warm-pool claim carries a controller ownerReference to its pod so
		// the apiserver GCs the claim when the pod is deleted out-of-band.
		// That GC is *cascade* deletion: it fires on this deliberate pause
		// delete too, destroying the claim the paused session still owns —
		// ResumeSession would then recreate a pod whose PVC no longer exists
		// ("persistentvolumeclaim ... not found") and the pod would sit
		// Pending forever. The session CRD owns the claim from here on;
		// DestroySession's deleteSessionWorkspacePVC is the cleanup path.
		o.detachPVCOwner(ctx, session.Status.WorkspacePVC, pod.Name)
		if derr := o.k8s.CoreV1().Pods(o.namespace).Delete(ctx, pod.Name, metav1.DeleteOptions{}); derr != nil && !errors.IsNotFound(derr) {
			return status.Errorf(codes.Internal, "pause: delete pod %s: %v", pod.Name, derr)
		}
	}

	session.Status.Phase = sandboxv1.SandboxPhasePaused
	session.Status.PodName = ""
	session.Status.PodIP = ""
	o.updateSessionStatus(ctx, session)
	// Delete the session CNP so the paused sandbox exposes no ports.
	o.deleteCNP(ctx, session)
	return nil
}

// ResumeSession re-creates a paused sandbox's pod with its workspace PVC
// attached (cold boot on resume — Dormice's pause memory:false semantics:
// filesystem only). Files survive; in-memory state does not.
func (o *Orchestrator) ResumeSession(ctx context.Context, sessionID string) (*corev1.Pod, error) {
	session, err := o.getSession(ctx, sessionID)
	if err != nil {
		return nil, err
	}
	if session.Status.Phase != sandboxv1.SandboxPhasePaused {
		return nil, status.Errorf(codes.FailedPrecondition,
			"session %s is not paused (phase=%s)", sessionID, session.Status.Phase)
	}
	if session.Status.WorkspacePVC == "" {
		return nil, status.Errorf(codes.FailedPrecondition,
			"session %s has no workspace PVC; cannot resume", sessionID)
	}

	// Re-create the pod with the same PVC attached: a running pod's volumes are
	// fixed at boot, so resume always cold-starts (Dormice's pause memory:false:
	// filesystem survives, in-memory state does not).
	matrixCPU, matrixMemory := o.matrixResourceDefaults(ctx)
	pod, _, perr := o.claimOrCreatePod(ctx, sessionID, session.Spec.RuntimeClass,
		session.Status.WorkspacePVC, matrixCPU, matrixMemory, o.defaultImage)
	if perr != nil {
		return nil, status.Errorf(codes.Internal, "resume: create pod: %v", perr)
	}

	session.Status.Phase = sandboxv1.SandboxPhaseActive
	session.Status.PodName = pod.Name
	session.Status.PodIP = pod.Status.PodIP
	o.updateSessionStatus(ctx, session)
	if err := o.applySessionCNP(ctx, session); err != nil {
		return nil, status.Errorf(codes.Internal, "resume: apply network policy: %v", err)
	}
	return pod, nil
}

// matrixResourceDefaults reads CPU/memory defaults from the SandboxMatrix CRD.
func (o *Orchestrator) matrixResourceDefaults(ctx context.Context) (cpu, memory string) {
	list, err := o.dynamic.Resource(matrixGVR).Namespace(o.namespace).List(ctx, metav1.ListOptions{})
	if err != nil || len(list.Items) == 0 {
		return "", ""
	}
	cpu, _, _ = unstructured.NestedString(list.Items[0].Object, "spec", "resourceLimits", "cpu")
	memory, _, _ = unstructured.NestedString(list.Items[0].Object, "spec", "resourceLimits", "memory")
	return cpu, memory
}

// workspacePVCOf returns the claim backing the pod's workspace volume, or ""
// when the workspace is not PVC-backed (EmptyDir-era pods kept the old shape).
func workspacePVCOf(pod *corev1.Pod) string {
	if pod == nil {
		return ""
	}
	for i := range pod.Spec.Volumes {
		v := &pod.Spec.Volumes[i]
		if v.Name == workspaceVolumeName && v.PersistentVolumeClaim != nil {
			return v.PersistentVolumeClaim.ClaimName
		}
	}
	return ""
}

// WorkspacePVCOf returns the claim backing the pod's workspace volume, or "".
// Exported for the warm-pool controller, which owns the lifecycle of pool claims.
func WorkspacePVCOf(pod *corev1.Pod) string { return workspacePVCOf(pod) }

// WorkspacePVCSpec is the storage shape of every workspace claim —
// session-owned or pool-owned: 1Gi local-path, ReadWriteOnce. Exported for the
// warm-pool controller, which provisions one claim per warm pod.
func WorkspacePVCSpec() corev1.PersistentVolumeClaimSpec {
	storageClass := workspacePVCStorageClass
	return corev1.PersistentVolumeClaimSpec{
		AccessModes:      []corev1.PersistentVolumeAccessMode{corev1.ReadWriteOnce},
		StorageClassName: &storageClass,
		Resources: corev1.VolumeResourceRequirements{
			Requests: corev1.ResourceList{
				corev1.ResourceStorage: resource.MustParse(workspacePVCSize),
			},
		},
	}
}

// setWorkspacePVCSession labels a workspace claim as owned by a session, or —
// with an empty sessionID — clears that label when the pod returns to the pool.
// The label is the ownership boundary destroy relies on: only a claim that
// still carries the session's label may be deleted on destroy.
func (o *Orchestrator) setWorkspacePVCSession(ctx context.Context, pvcName, sessionID string) {
	if pvcName == "" {
		return
	}
	pvc, err := o.k8s.CoreV1().PersistentVolumeClaims(o.namespace).Get(ctx, pvcName, metav1.GetOptions{})
	if err != nil {
		return
	}
	if pvc.Labels == nil {
		pvc.Labels = map[string]string{}
	}
	if sessionID == "" {
		if _, has := pvc.Labels[labelSessionID]; !has {
			return
		}
		delete(pvc.Labels, labelSessionID)
	} else {
		if pvc.Labels[labelSessionID] == sessionID {
			return
		}
		pvc.Labels[labelSessionID] = sessionID
	}
	if _, err := o.k8s.CoreV1().PersistentVolumeClaims(o.namespace).Update(ctx, pvc, metav1.UpdateOptions{}); err != nil {
		logrus.Warnf("sandbox: relabel workspace PVC %s: %v", pvcName, err)
	}
}

// deleteSessionWorkspacePVC deletes a session's workspace claim, but only when
// the claim still carries that session's label — a shared (sub-agent parent)
// or already-recirculated claim is never deleted here.
func (o *Orchestrator) deleteSessionWorkspacePVC(ctx context.Context, pvcName, sessionID string) {
	pvc, err := o.k8s.CoreV1().PersistentVolumeClaims(o.namespace).Get(ctx, pvcName, metav1.GetOptions{})
	if err != nil {
		return // gone already — destroy is idempotent
	}
	if pvc.Labels[labelSessionID] != sessionID {
		return
	}
	if derr := o.k8s.CoreV1().PersistentVolumeClaims(o.namespace).Delete(ctx, pvcName, metav1.DeleteOptions{}); derr != nil && !errors.IsNotFound(derr) {
		logrus.Warnf("sandbox: delete workspace PVC %s of session %s: %v", pvcName, sessionID, derr)
	}
}

// detachPVCOwner drops the controller ownerReference linking a workspace
// claim to the given pod, so deleting that pod does not cascade-delete the
// claim. Warm-pool claims get such a reference at creation (to GC claims of
// pods deleted out-of-band); without this detach, PauseSession's deliberate
// pod delete would destroy the claim the paused session still needs and
// ResumeSession would never schedule. Best-effort: a failure only leaves the
// old GC behavior in place, logged.
func (o *Orchestrator) detachPVCOwner(ctx context.Context, pvcName, podName string) {
	if pvcName == "" || podName == "" {
		return
	}
	pvc, err := o.k8s.CoreV1().PersistentVolumeClaims(o.namespace).Get(ctx, pvcName, metav1.GetOptions{})
	if err != nil {
		return // claim gone: nothing to detach from
	}
	refs := make([]metav1.OwnerReference, 0, len(pvc.OwnerReferences))
	detached := false
	for _, ref := range pvc.OwnerReferences {
		if ref.Kind == "Pod" && ref.Name == podName {
			detached = true
			continue
		}
		refs = append(refs, ref)
	}
	if !detached {
		return
	}
	pvc.OwnerReferences = refs
	if _, uerr := o.k8s.CoreV1().PersistentVolumeClaims(o.namespace).Update(ctx, pvc, metav1.UpdateOptions{}); uerr != nil {
		logrus.Warnf("sandbox: detach PVC %s owner %s: %v", pvcName, podName, uerr)
	}
}

// ensureWorkspacePVC creates a PVC for the session workspace if it doesn't exist.
func (o *Orchestrator) ensureWorkspacePVC(ctx context.Context, sessionID string) (string, error) {
	pvcName := workspacePVCPrefix + sessionID
	_, err := o.k8s.CoreV1().PersistentVolumeClaims(o.namespace).Get(ctx, pvcName, metav1.GetOptions{})
	if err == nil {
		return pvcName, nil
	}
	pvc := &corev1.PersistentVolumeClaim{
		ObjectMeta: metav1.ObjectMeta{
			Name:      pvcName,
			Namespace: o.namespace,
			Labels:    map[string]string{labelSessionID: sessionID},
		},
		Spec: WorkspacePVCSpec(),
	}
	if _, err := o.k8s.CoreV1().PersistentVolumeClaims(o.namespace).Create(ctx, pvc, metav1.CreateOptions{}); err != nil {
		return "", fmt.Errorf("create workspace PVC: %w", err)
	}
	return pvcName, nil
}

// buildSessionCNP returns the per-session CiliumNetworkPolicy with no
// additionally exposed service ports (see buildSessionCNPExposed).
func buildSessionCNP(session *sandboxv1.SandboxSession, fqdnEnabled bool) *unstructured.Unstructured {
	return buildSessionCNPExposed(session, fqdnEnabled, nil)
}

// buildSessionCNPExposed returns the per-session CiliumNetworkPolicy, with
// gateway/e2b-server ingress additionally allowed for each exposed service
// port (KIP-24 gateway proxy). Egress is kept as toEntities:world limited to
// DNS (53) + HTTPS (443) — NOT narrowed via toFQDNs by default: FQDN rules
// require the Cilium DNS proxy (L7), which was enabled in 9f5b7f41 and
// reverted in 2b3bfb0a because it broke DNS in gVisor pods. Operators who
// re-enable the DNS proxy (see manifests/cilium.yaml dnsProxy.enabled) can
// tighten egress further; see KIP-16 M10 / issue #510.
func buildSessionCNPExposed(session *sandboxv1.SandboxSession, fqdnEnabled bool, exposedPorts []int32) *unstructured.Unstructured {
	// Egress: DNS (53) always to world. HTTPS (443) is either blanket world
	// (default) or scoped toFQDNs when FQDN egress is enabled AND the session
	// declares allowedHosts (KIP-16 M10 / issue #510).
	egress := []interface{}{
		map[string]interface{}{
			"toEntities": []interface{}{"world"},
			"toPorts": []interface{}{
				map[string]interface{}{
					"ports": []interface{}{map[string]interface{}{"port": "53", "protocol": "ANY"}},
				},
			},
		},
	}
	if fqdnEnabled && len(session.Spec.AllowedHosts) > 0 {
		// Scoped egress: only the declared hosts, via Cilium FQDN rules.
		fqdns := make([]interface{}, 0, len(session.Spec.AllowedHosts))
		for _, h := range session.Spec.AllowedHosts {
			fqdns = append(fqdns, map[string]interface{}{"matchName": h})
		}
		egress = append(egress, map[string]interface{}{
			"toFQDNs": fqdns,
			"toPorts": []interface{}{
				map[string]interface{}{
					"ports": []interface{}{map[string]interface{}{"port": "443", "protocol": "TCP"}},
				},
			},
		})
	} else {
		egress = append(egress, map[string]interface{}{
			"toEntities": []interface{}{"world"},
			"toPorts": []interface{}{
				map[string]interface{}{
					"ports": []interface{}{map[string]interface{}{"port": "443", "protocol": "TCP"}},
				},
			},
		})
	}
	ingress := []interface{}{
		map[string]interface{}{
			"fromEntities": []interface{}{"host"},
			"toPorts": []interface{}{
				map[string]interface{}{
					"ports": []interface{}{map[string]interface{}{"port": "2024", "protocol": "TCP"}},
				},
			},
		},
		map[string]interface{}{
			"fromEndpoints": []interface{}{
				map[string]interface{}{
					"matchLabels": map[string]interface{}{
						"app": "sandbox-grpc-gateway",
					},
				},
			},
			"toPorts": []interface{}{
				map[string]interface{}{
					"ports": []interface{}{map[string]interface{}{"port": "2024", "protocol": "TCP"}},
				},
			},
		},
		// In-cluster HTTP path (Cilium Gateway API front door) dials
		// sandboxd directly for the native fs/process-control ops
		// (former KIP-18 ability downshift), same as the gateway.
		map[string]interface{}{
			"fromEndpoints": []interface{}{
				map[string]interface{}{
					"matchLabels": map[string]interface{}{
						"app": "sandbox-http",
					},
				},
			},
			"toPorts": []interface{}{
				map[string]interface{}{
					"ports": []interface{}{map[string]interface{}{"port": "2024", "protocol": "TCP"}},
				},
			},
		},
	}
	// KIP-24 exposed service ports: gateway + sandbox-http (Cilium Gateway
	// API front door) reverse-proxy into the pod for these ports.
	for _, exposedPort := range exposedPorts {
		ingress = append(ingress,
			map[string]interface{}{
				"fromEndpoints": []interface{}{
					map[string]interface{}{
						"matchLabels": map[string]interface{}{"app": "sandbox-grpc-gateway"},
					},
				},
				"toPorts": []interface{}{
					map[string]interface{}{
						"ports": []interface{}{map[string]interface{}{"port": fmt.Sprintf("%d", exposedPort), "protocol": "TCP"}},
					},
				},
			},
			map[string]interface{}{
				"fromEndpoints": []interface{}{
					map[string]interface{}{
						"matchLabels": map[string]interface{}{"app": "sandbox-http"},
					},
				},
				"toPorts": []interface{}{
					map[string]interface{}{
						"ports": []interface{}{map[string]interface{}{"port": fmt.Sprintf("%d", exposedPort), "protocol": "TCP"}},
					},
				},
			},
		)
	}
	return &unstructured.Unstructured{Object: map[string]interface{}{
		"apiVersion": "cilium.io/v2",
		"kind":       "CiliumNetworkPolicy",
		"metadata": map[string]interface{}{
			"name":      fmt.Sprintf("sandbox-session-%s", session.Name),
			"namespace": session.Namespace,
		},
		"spec": map[string]interface{}{
			"endpointSelector": map[string]interface{}{
				"matchLabels": map[string]interface{}{labelSessionID: session.Name},
			},
			"ingress": ingress,
			"egress":  egress,
		},
	}}
}

func (o *Orchestrator) deleteCNP(ctx context.Context, session *sandboxv1.SandboxSession) {
	name := fmt.Sprintf("sandbox-session-%s", session.Name)
	o.dynamic.Resource(cnpGVR).Namespace(session.Namespace).Delete(ctx, name, metav1.DeleteOptions{})
}

func sessionToUnstructured(s *sandboxv1.SandboxSession) (*unstructured.Unstructured, error) {
	s.SetGroupVersionKind(schema.GroupVersionKind{Group: sandboxAPIGroup, Version: "v1alpha1", Kind: "SandboxSession"})
	u, err := runtime.DefaultUnstructuredConverter.ToUnstructured(s)
	if err != nil {
		return nil, err
	}
	return &unstructured.Unstructured{Object: u}, nil
}

func unstructuredToSession(u *unstructured.Unstructured) (*sandboxv1.SandboxSession, error) {
	var s sandboxv1.SandboxSession
	err := runtime.DefaultUnstructuredConverter.FromUnstructured(u.Object, &s)
	return &s, err
}
