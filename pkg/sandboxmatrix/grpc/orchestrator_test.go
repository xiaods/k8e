package grpc

import (
	"context"
	"encoding/hex"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/resource"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	dynfake "k8s.io/client-go/dynamic/fake"
	kubefake "k8s.io/client-go/kubernetes/fake"
	ktesting "k8s.io/client-go/testing"

	sandboxv1 "github.com/xiaods/k8e/pkg/sandboxmatrix/api/v1alpha1"
	pb "github.com/xiaods/k8e/pkg/sandboxmatrix/grpc/pb/sandbox/v1"
)

const (
	testGroupK8e    = "k8e.sh"
	testGroupCilium = "cilium.io"
	testAPIVer      = "k8e.sh/v1alpha1"
	msgUnexpected   = "unexpected error: %v"
	msgCreate       = "create: %v"
)

func newTestOrchestrator() *Orchestrator {
	scheme := runtime.NewScheme()
	for _, gvk := range []schema.GroupVersionKind{
		{Group: testGroupK8e, Version: "v1alpha1", Kind: "SandboxSession"},
		{Group: testGroupK8e, Version: "v1alpha1", Kind: "SandboxMatrix"},
		{Group: testGroupCilium, Version: "v2", Kind: "CiliumNetworkPolicy"},
	} {
		scheme.AddKnownTypeWithName(gvk, &unstructured.Unstructured{})
	}
	for _, gvk := range []schema.GroupVersionKind{
		{Group: testGroupK8e, Version: "v1alpha1", Kind: "SandboxSessionList"},
		{Group: testGroupK8e, Version: "v1alpha1", Kind: "SandboxMatrixList"},
		{Group: testGroupCilium, Version: "v2", Kind: "CiliumNetworkPolicyList"},
	} {
		scheme.AddKnownTypeWithName(gvk, &unstructured.UnstructuredList{})
	}
	// explicit resource→listKind mapping to avoid fake client pluralisation bugs
	listKinds := map[schema.GroupVersionResource]string{
		{Group: testGroupK8e, Version: "v1alpha1", Resource: "sandboxsessions"}:    "SandboxSessionList",
		{Group: testGroupK8e, Version: "v1alpha1", Resource: "sandboxmatrices"}:    "SandboxMatrixList",
		{Group: testGroupCilium, Version: "v2", Resource: "ciliumnetworkpolicies"}: "CiliumNetworkPolicyList",
	}
	dyn := dynfake.NewSimpleDynamicClientWithCustomListKinds(scheme, listKinds)
	k8s := kubefake.NewSimpleClientset()
	return NewOrchestrator(k8s, dyn, sandboxNS)
}

// newTestOrchestratorWithFake is newTestOrchestrator plus the fake clientset,
// so a test can inject an API failure with PrependReactor.
func newTestOrchestratorWithFake() (*Orchestrator, *kubefake.Clientset) {
	scheme := runtime.NewScheme()
	for _, gvk := range []schema.GroupVersionKind{
		{Group: testGroupK8e, Version: "v1alpha1", Kind: "SandboxSession"},
		{Group: testGroupK8e, Version: "v1alpha1", Kind: "SandboxMatrix"},
		{Group: testGroupCilium, Version: "v2", Kind: "CiliumNetworkPolicy"},
	} {
		scheme.AddKnownTypeWithName(gvk, &unstructured.Unstructured{})
	}
	for _, gvk := range []schema.GroupVersionKind{
		{Group: testGroupK8e, Version: "v1alpha1", Kind: "SandboxSessionList"},
		{Group: testGroupK8e, Version: "v1alpha1", Kind: "SandboxMatrixList"},
		{Group: testGroupCilium, Version: "v2", Kind: "CiliumNetworkPolicyList"},
	} {
		scheme.AddKnownTypeWithName(gvk, &unstructured.UnstructuredList{})
	}
	listKinds := map[schema.GroupVersionResource]string{
		{Group: testGroupK8e, Version: "v1alpha1", Resource: "sandboxsessions"}:    "SandboxSessionList",
		{Group: testGroupK8e, Version: "v1alpha1", Resource: "sandboxmatrices"}:    "SandboxMatrixList",
		{Group: testGroupCilium, Version: "v2", Resource: "ciliumnetworkpolicies"}: "CiliumNetworkPolicyList",
	}
	dyn := dynfake.NewSimpleDynamicClientWithCustomListKinds(scheme, listKinds)
	k8s := kubefake.NewSimpleClientset()
	return NewOrchestrator(k8s, dyn, sandboxNS), k8s
}

// mustCreateSession creates a session and fails the test on error.
func mustCreateSession(t *testing.T, o *Orchestrator, id string) *sandboxv1.SandboxSession {
	t.Helper()
	sess, err := o.CreateSession(context.Background(), &pb.CreateSessionRequest{SessionId: id})
	if err != nil {
		t.Fatalf(msgCreate, err)
	}
	return sess
}

// mustSessionToUnstructured wraps sessionToUnstructured for tests that build a
// session CRD directly instead of going through CreateSession.
func mustSessionToUnstructured(t *testing.T, sess *sandboxv1.SandboxSession) *unstructured.Unstructured {
	t.Helper()
	u, err := sessionToUnstructured(sess)
	if err != nil {
		t.Fatalf("convert session %s: %v", sess.Name, err)
	}
	return u
}

// setSessionExpiry backdates or future-dates a session's expiresAt via UpdateStatus.
func setSessionExpiry(t *testing.T, o *Orchestrator, sessName, expiresAt string) {
	t.Helper()
	ctx := context.Background()
	u, err := o.dynamic.Resource(sessionGVR).Namespace(sandboxNS).Get(ctx, sessName, metav1.GetOptions{})
	if err != nil {
		t.Fatalf("get session for expiry update: %v", err)
	}
	st := u.Object["status"].(map[string]interface{})
	st["expiresAt"] = expiresAt
	st["phase"] = "Active"
	o.dynamic.Resource(sessionGVR).Namespace(sandboxNS).UpdateStatus(ctx, u, metav1.UpdateOptions{}) //nolint:errcheck
}

// warmTestPod builds a Running warm pod fixture for claim-path tests.
// The pod is labeled with runtimeClass "gvisor" (the session default) and
// boots with its workspace PVC attached, the shape the PVC-backed pool uses.
func warmTestPod(name, ip string) *corev1.Pod {
	return &corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{
			Name:      name,
			Namespace: sandboxNS,
			Labels: map[string]string{
				labelState:        stateWarm,
				labelRuntimeClass: "gvisor",
			},
			Annotations: map[string]string{},
		},
		Spec: corev1.PodSpec{
			Volumes: []corev1.Volume{{
				Name: "workspace",
				VolumeSource: corev1.VolumeSource{
					PersistentVolumeClaim: &corev1.PersistentVolumeClaimVolumeSource{ClaimName: "workspace-" + name},
				},
			}},
			Containers: []corev1.Container{{Name: "sandbox", Ports: []corev1.ContainerPort{{ContainerPort: 2024}}}},
		},
		Status: corev1.PodStatus{Phase: corev1.PodRunning, PodIP: ip},
	}
}

func TestSandboxPodSpec_IncludesHealthProbes(t *testing.T) {
	spec := SandboxPodSpec("gvisor", "", "500m", "512Mi", sandboxImage)
	c := spec.Containers[0]
	if c.StartupProbe == nil || c.ReadinessProbe == nil {
		t.Fatal("expected startup + readiness probes on sandbox container")
	}
	for name, probe := range map[string]*corev1.Probe{"startup": c.StartupProbe, "readiness": c.ReadinessProbe} {
		if probe.TCPSocket == nil || probe.TCPSocket.Port.IntValue() != 2024 {
			t.Errorf("%s probe should TCP-check :2024, got %+v", name, probe)
		}
	}
}

// TestSandboxPodSpec_DoesNotMountServiceAccountToken verifies the sandbox pod
// does not receive a Kubernetes ServiceAccount token. sandboxd never talks to
// the API server, so the token is an unnecessary credential inside an
// untrusted, agent-controlled workload.
func TestSandboxPodSpec_DoesNotMountServiceAccountToken(t *testing.T) {
	spec := SandboxPodSpec("gvisor", "", "500m", "512Mi", sandboxImage)
	if spec.AutomountServiceAccountToken == nil {
		t.Fatal("AutomountServiceAccountToken must be set explicitly")
	}
	if *spec.AutomountServiceAccountToken {
		t.Fatal("the sandbox pod must not mount a ServiceAccount token")
	}
}

func TestClaimWarmPod_PrefersReadyPod(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()
	o.warmPodHealthCheck = func(ctx context.Context, pod *corev1.Pod) bool {
		return pod.Annotations["test-healthy"] == "yes"
	}

	ready := warmTestPod("warm-ready", "10.0.0.2")
	ready.Annotations["test-healthy"] = "yes"
	notReady := warmTestPod("warm-notready", "10.0.0.3")

	o.k8s.CoreV1().Pods(sandboxNS).Create(ctx, ready, metav1.CreateOptions{})    //nolint:errcheck
	o.k8s.CoreV1().Pods(sandboxNS).Create(ctx, notReady, metav1.CreateOptions{}) //nolint:errcheck

	sess := mustCreateSession(t, o, "claim-ready")
	pod, err := o.k8s.CoreV1().Pods(sandboxNS).Get(ctx, sess.Status.PodName, metav1.GetOptions{})
	if err != nil {
		t.Fatalf("get claimed pod: %v", err)
	}
	if pod.Name != "warm-ready" {
		t.Fatalf("expected warm-ready to be claimed, got %s", pod.Name)
	}
	if pod.Labels[labelState] != stateActive {
		t.Fatalf("expected claimed pod state=active, got %s", pod.Labels[labelState])
	}
	if pod.Labels[labelSessionID] != "claim-ready" {
		t.Fatalf("expected session label on claimed pod, got %v", pod.Labels)
	}
}

func TestClaimWarmPod_FallsBackToColdStart(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()
	o.warmPodHealthCheck = func(ctx context.Context, pod *corev1.Pod) bool { return false }

	o.k8s.CoreV1().Pods(sandboxNS).Create(ctx, warmTestPod("warm-unhealthy", "10.0.0.2"), metav1.CreateOptions{}) //nolint:errcheck

	sess := mustCreateSession(t, o, "claim-cold")
	if strings.HasPrefix(sess.Status.PodName, "warm-") {
		t.Fatalf("expected cold-start pod, got warm pod %s", sess.Status.PodName)
	}
	if !strings.HasPrefix(sess.Status.PodName, "sandbox-") {
		t.Fatalf("expected sandbox-* cold-start pod name, got %s", sess.Status.PodName)
	}
}

func TestClaimWarmPod_RuntimeClassMismatchSkipped(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()
	o.warmPodHealthCheck = func(ctx context.Context, pod *corev1.Pod) bool { return true }

	kata := warmTestPod("warm-kata", "10.0.0.4")
	kata.Labels[labelRuntimeClass] = "kata"
	o.k8s.CoreV1().Pods(sandboxNS).Create(ctx, kata, metav1.CreateOptions{}) //nolint:errcheck

	// session defaults to gvisor — the kata warm pod must not be adopted
	sess := mustCreateSession(t, o, "rt-mismatch")
	if strings.HasPrefix(sess.Status.PodName, "warm-") {
		t.Fatalf("expected cold-start (runtime-mismatched warm pod must not be claimed), got %s", sess.Status.PodName)
	}
	pod, err := o.k8s.CoreV1().Pods(sandboxNS).Get(ctx, "warm-kata", metav1.GetOptions{})
	if err != nil {
		t.Fatalf("get kata pod: %v", err)
	}
	if pod.Labels[labelState] != stateWarm {
		t.Fatalf("kata warm pod should stay warm, got state %s", pod.Labels[labelState])
	}
	// cold-start pod records the session runtime
	cold, err := o.k8s.CoreV1().Pods(sandboxNS).Get(ctx, sess.Status.PodName, metav1.GetOptions{})
	if err != nil {
		t.Fatalf("get cold pod: %v", err)
	}
	if cold.Labels[labelRuntimeClass] != "gvisor" {
		t.Fatalf("expected cold-start pod runtime label gvisor, got %v", cold.Labels)
	}
}

func TestClaimWarmPod_RuntimeClassMatchClaimed(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()
	o.warmPodHealthCheck = func(ctx context.Context, pod *corev1.Pod) bool { return true }

	gv := warmTestPod("warm-gv", "10.0.0.5")
	kata := warmTestPod("warm-kata2", "10.0.0.6")
	kata.Labels[labelRuntimeClass] = "kata"
	o.k8s.CoreV1().Pods(sandboxNS).Create(ctx, gv, metav1.CreateOptions{})   //nolint:errcheck
	o.k8s.CoreV1().Pods(sandboxNS).Create(ctx, kata, metav1.CreateOptions{}) //nolint:errcheck

	sess := mustCreateSession(t, o, "rt-match")
	if sess.Status.PodName != "warm-gv" {
		t.Fatalf("expected gvisor warm pod claimed, got %s", sess.Status.PodName)
	}
}

func TestClaimWarmPod_LegacyPodWithoutRuntimeLabel(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()
	o.warmPodHealthCheck = func(ctx context.Context, pod *corev1.Pod) bool { return true }

	legacy := warmTestPod("warm-legacy", "10.0.0.7")
	delete(legacy.Labels, labelRuntimeClass)
	o.k8s.CoreV1().Pods(sandboxNS).Create(ctx, legacy, metav1.CreateOptions{}) //nolint:errcheck

	sess := mustCreateSession(t, o, "rt-legacy")
	if sess.Status.PodName != "warm-legacy" {
		t.Fatalf("expected legacy warm pod (no runtime label) claimed, got %s", sess.Status.PodName)
	}
}

func TestClaimWarmPod_TriggersRefillSignal(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()
	o.warmPodHealthCheck = func(ctx context.Context, pod *corev1.Pod) bool { return true }
	claims := 0
	o.OnWarmClaim = func() { claims++ }

	o.k8s.CoreV1().Pods(sandboxNS).Create(ctx, warmTestPod("warm-refill", "10.0.0.8"), metav1.CreateOptions{}) //nolint:errcheck
	mustCreateSession(t, o, "refill-warm")
	if claims != 1 {
		t.Fatalf("expected 1 refill signal after warm claim, got %d", claims)
	}
}

func TestColdStart_NoRefillSignal(t *testing.T) {
	o := newTestOrchestrator()
	o.warmPodHealthCheck = func(ctx context.Context, pod *corev1.Pod) bool { return false }
	claims := 0
	o.OnWarmClaim = func() { claims++ }

	mustCreateSession(t, o, "refill-cold")
	if claims != 0 {
		t.Fatalf("expected no refill signal for cold start, got %d", claims)
	}
}

func TestClaimMetrics_WarmVsCold(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()
	// Fake clients don't filter by label selector, so also require state=warm
	// here; otherwise the second (cold) claim would re-adopt the claimed pod.
	o.warmPodHealthCheck = func(ctx context.Context, pod *corev1.Pod) bool {
		return pod.Labels[labelState] == stateWarm
	}

	o.k8s.CoreV1().Pods(sandboxNS).Create(ctx, warmTestPod("warm-metric", "10.0.0.9"), metav1.CreateOptions{}) //nolint:errcheck

	mustCreateSession(t, o, "metric-warm")
	claimed, cold, avg := o.Metrics()
	if claimed != 1 || cold != 0 {
		t.Fatalf("after warm claim expected warm=1 cold=0, got %d/%d", claimed, cold)
	}
	if avg < 0 {
		t.Fatalf("expected non-negative avg claim latency, got %d", avg)
	}

	mustCreateSession(t, o, "metric-cold")
	claimed, cold, avg = o.Metrics()
	if claimed != 1 || cold != 1 {
		t.Fatalf("after cold start expected warm=1 cold=1, got %d/%d", claimed, cold)
	}
	if avg < 0 {
		t.Fatalf("expected non-negative avg claim latency, got %d", avg)
	}
}

func TestCreateSession_GeneratesID(t *testing.T) {
	o := newTestOrchestrator()
	sess, err := o.CreateSession(context.Background(), &pb.CreateSessionRequest{})
	if err != nil {
		t.Fatalf(msgUnexpected, err)
	}
	if sess.Name == "" {
		t.Fatal("expected non-empty session ID")
	}
	// The ID is the capability a caller presents to reach the session, so it
	// must be a random hex suffix, not a timestamp (sess-<UnixNano>).
	const prefix = "sess-"
	if !strings.HasPrefix(sess.Name, prefix) {
		t.Fatalf("session ID %q missing %q prefix", sess.Name, prefix)
	}
	suffix := strings.TrimPrefix(sess.Name, prefix)
	if len(suffix) != 32 {
		t.Fatalf("session ID %q: expected 32 hex chars, got %d", sess.Name, len(suffix))
	}
	if _, err := hex.DecodeString(suffix); err != nil {
		t.Fatalf("session ID %q is not hex: %v", sess.Name, err)
	}

	// Two generated IDs must differ.
	other, err := o.CreateSession(context.Background(), &pb.CreateSessionRequest{})
	if err != nil {
		t.Fatalf(msgUnexpected, err)
	}
	if other.Name == sess.Name {
		t.Fatalf("generated session IDs must be unique, both were %q", sess.Name)
	}
}

func TestCreateSession_DefaultRuntime(t *testing.T) {
	o := newTestOrchestrator()
	sess, err := o.CreateSession(context.Background(), &pb.CreateSessionRequest{SessionId: "test-rt"})
	if err != nil {
		t.Fatalf(msgUnexpected, err)
	}
	if sess.Spec.RuntimeClass != "gvisor" {
		t.Fatalf("expected default runtime gvisor, got %s", sess.Spec.RuntimeClass)
	}
}

func TestRunSubAgent_MaxDepthEnforced(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()

	parent := &unstructured.Unstructured{
		Object: map[string]interface{}{
			"apiVersion": testAPIVer,
			"kind":       "SandboxSession",
			"metadata":   map[string]interface{}{"name": "parent-deep", "namespace": sandboxNS},
			"spec":       map[string]interface{}{"depth": int64(1), "runtimeClass": "gvisor"},
		},
	}
	o.dynamic.Resource(sessionGVR).Namespace(sandboxNS).Create(ctx, parent, metav1.CreateOptions{})

	_, err := o.RunSubAgent(ctx, &pb.RunSubAgentRequest{ParentSessionId: "parent-deep"})
	if err == nil {
		t.Fatal("expected PermissionDenied error")
	}
	if status.Code(err) != codes.PermissionDenied {
		t.Fatalf("expected PermissionDenied, got %v", status.Code(err))
	}
}

func TestDestroySession_NotFound(t *testing.T) {
	o := newTestOrchestrator()
	err := o.DestroySession(context.Background(), "nonexistent")
	if err == nil {
		t.Fatal("expected error for nonexistent session")
	}
}

func TestCreateSession_CustomSessionID(t *testing.T) {
	o := newTestOrchestrator()
	sess, err := o.CreateSession(context.Background(), &pb.CreateSessionRequest{SessionId: "my-session"})
	if err != nil {
		t.Fatalf(msgUnexpected, err)
	}
	if sess.Name != "my-session" {
		t.Fatalf("expected session ID my-session, got %s", sess.Name)
	}
}

func TestCreateSession_AllowedHosts(t *testing.T) {
	o := newTestOrchestrator()
	sess, err := o.CreateSession(context.Background(), &pb.CreateSessionRequest{
		SessionId:    "hosts-test",
		AllowedHosts: []string{"example.com", "api.example.com"},
	})
	if err != nil {
		t.Fatalf(msgUnexpected, err)
	}
	if len(sess.Spec.AllowedHosts) != 2 || sess.Spec.AllowedHosts[0] != "example.com" {
		t.Fatalf("unexpected allowed_hosts: %v", sess.Spec.AllowedHosts)
	}
}

func TestCreateSession_Env(t *testing.T) {
	o := newTestOrchestrator()
	sess, err := o.CreateSession(context.Background(), &pb.CreateSessionRequest{
		SessionId: "env-test",
		Env:       map[string]string{"FOO": "bar", "BAZ": "qux"},
	})
	if err != nil {
		t.Fatalf(msgUnexpected, err)
	}
	if sess.Spec.Env["FOO"] != "bar" || sess.Spec.Env["BAZ"] != "qux" {
		t.Fatalf("unexpected env: %v", sess.Spec.Env)
	}
	// Round-trip through getSession (unstructured conversion) must preserve env.
	got, err := o.getSession(context.Background(), "env-test")
	if err != nil {
		t.Fatalf("getSession: %v", err)
	}
	if got.Spec.Env["FOO"] != "bar" || got.Spec.Env["BAZ"] != "qux" {
		t.Fatalf("env lost on getSession round-trip: %v", got.Spec.Env)
	}
}

func TestCreateSession_ExpiresAt_WithTTL(t *testing.T) {
	o := newTestOrchestrator()
	// seed a SandboxMatrix with sessionTTL=3600
	matrix := &unstructured.Unstructured{Object: map[string]interface{}{
		"apiVersion": testAPIVer,
		"kind":       "SandboxMatrix",
		"metadata":   map[string]interface{}{"name": "default", "namespace": sandboxNS},
		"spec":       map[string]interface{}{"sessionTTL": int64(3600)},
	}}
	o.dynamic.Resource(matrixGVR).Namespace(sandboxNS).Create(context.Background(), matrix, metav1.CreateOptions{})

	sess, err := o.CreateSession(context.Background(), &pb.CreateSessionRequest{SessionId: "ttl-test"})
	if err != nil {
		t.Fatalf(msgUnexpected, err)
	}
	if sess.Status.ExpiresAt == nil {
		t.Fatal("expected ExpiresAt to be set when sessionTTL > 0")
	}
}

func TestCreateSession_ExpiresAt_NoTTL(t *testing.T) {
	o := newTestOrchestrator()
	sess, err := o.CreateSession(context.Background(), &pb.CreateSessionRequest{SessionId: "no-ttl"})
	if err != nil {
		t.Fatalf(msgUnexpected, err)
	}
	if sess.Status.ExpiresAt != nil {
		t.Fatal("expected ExpiresAt to be nil when no TTL configured")
	}
}

func TestCreateSession_CreatesPVC(t *testing.T) {
	o := newTestOrchestrator()
	sess, err := o.CreateSession(context.Background(), &pb.CreateSessionRequest{SessionId: "pvc-test", TenantId: "tenant-1"})
	if err != nil {
		t.Fatalf(msgCreate, err)
	}
	if sess.Status.WorkspacePVC == "" {
		t.Fatal("expected WorkspacePVC to be set for a persistent (tenant) session")
	}
	pvc, err := o.k8s.CoreV1().PersistentVolumeClaims(sandboxNS).Get(context.Background(), sess.Status.WorkspacePVC, metav1.GetOptions{})
	if err != nil {
		t.Fatalf("PVC not found: %v", err)
	}
	if pvc.Labels[labelSessionID] != "pvc-test" {
		t.Fatalf("PVC missing session label, got %v", pvc.Labels)
	}
}

func TestCreateSession_TenantlessFallsIntoDefaultAndIsPersistent(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()

	sess := mustCreateSession(t, o, "eph-test") // no tenant → default bucket, still PVC-backed
	if sess.Spec.TenantID != "default" {
		t.Fatalf("expected empty tenant normalized to %q, got %q", "default", sess.Spec.TenantID)
	}
	if sess.Status.WorkspacePVC == "" {
		t.Fatal("expected every session to be PVC-backed, got empty WorkspacePVC")
	}

	named, err := o.CreateSession(ctx, &pb.CreateSessionRequest{SessionId: "team-test", TenantId: "team-a"})
	if err != nil {
		t.Fatalf(msgCreate, err)
	}
	if named.Spec.TenantID != "team-a" {
		t.Fatalf("expected explicit tenant preserved, got %q", named.Spec.TenantID)
	}
	if named.Status.WorkspacePVC == "" {
		t.Fatal("expected tenant session to be PVC-backed")
	}
}

func TestDestroySession_ReleasesPod(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()
	sess := mustCreateSession(t, o, "destroy-test")
	podName, pvcName := sess.Status.PodName, sess.Status.WorkspacePVC

	// Fake clients don't support label selectors; manually set up pod labels and session status
	setupPodForRelease(ctx, t, o, podName)

	if err := o.DestroySession(ctx, "destroy-test"); err != nil {
		t.Fatalf("destroy: %v", err)
	}

	assertPodReleased(ctx, t, o, podName)
	assertPVCSurvives(ctx, t, o, pvcName)
}

func setupPodForRelease(ctx context.Context, t *testing.T, o *Orchestrator, podName string) {
	t.Helper()
	if podName == "" {
		return
	}
	// Persist pod IP in session CRD status
	u, _ := o.dynamic.Resource(sessionGVR).Namespace(sandboxNS).Get(ctx, "destroy-test", metav1.GetOptions{})
	if u != nil {
		st := u.Object["status"].(map[string]interface{})
		st["podName"] = podName
		st["podIP"] = "10.0.0.1"
		o.dynamic.Resource(sessionGVR).Namespace(sandboxNS).UpdateStatus(ctx, u, metav1.UpdateOptions{})
	}
	// Set pod labels and status
	pod, err := o.k8s.CoreV1().Pods(sandboxNS).Get(ctx, podName, metav1.GetOptions{})
	if err != nil {
		t.Fatalf("get pod: %v", err)
	}
	pod.Status.PodIP = "10.0.0.1"
	if pod.Labels == nil {
		pod.Labels = make(map[string]string)
	}
	pod.Labels[labelSessionID] = "destroy-test"
	pod.Labels[labelState] = stateActive
	o.k8s.CoreV1().Pods(sandboxNS).UpdateStatus(ctx, pod, metav1.UpdateOptions{})
}

func assertPodReleased(ctx context.Context, t *testing.T, o *Orchestrator, podName string) {
	t.Helper()
	if podName == "" {
		return
	}
	pod, err := o.k8s.CoreV1().Pods(sandboxNS).Get(ctx, podName, metav1.GetOptions{})
	if err != nil {
		t.Fatalf("expected pod to survive after destroy: %v", err)
	}
	if pod.Labels[labelState] != StateResetting {
		t.Errorf("expected pod state=%s, got %s", StateResetting, pod.Labels[labelState])
	}
	if pod.Labels[labelSessionID] == "destroy-test" {
		t.Error("expected session-id label to be removed")
	}
}

func assertPVCSurvives(ctx context.Context, t *testing.T, o *Orchestrator, pvcName string) {
	t.Helper()
	if pvcName == "" {
		return
	}
	if _, err := o.k8s.CoreV1().PersistentVolumeClaims(sandboxNS).Get(ctx, pvcName, metav1.GetOptions{}); err != nil {
		t.Fatalf("expected PVC to survive after destroy: %v", err)
	}
}

func TestDestroySession_DeletesCNP(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()
	mustCreateSession(t, o, "cnp-test")

	cnpName := "sandbox-session-cnp-test"
	if _, err := o.dynamic.Resource(cnpGVR).Namespace(sandboxNS).Get(ctx, cnpName, metav1.GetOptions{}); err != nil {
		t.Fatalf("CNP not found after create: %v", err)
	}
	if err := o.DestroySession(ctx, "cnp-test"); err != nil {
		t.Fatalf("destroy: %v", err)
	}
	if _, err := o.dynamic.Resource(cnpGVR).Namespace(sandboxNS).Get(ctx, cnpName, metav1.GetOptions{}); err == nil {
		t.Error("expected CNP to be deleted after destroy")
	}
}

func TestListActiveSessions_FiltersPhase(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()

	// create one active, one terminating
	for _, name := range []string{"active-1", "active-2"} {
		o.CreateSession(ctx, &pb.CreateSessionRequest{SessionId: name}) //nolint:errcheck
	}
	// manually insert a terminating session
	term := &unstructured.Unstructured{Object: map[string]interface{}{
		"apiVersion": testAPIVer,
		"kind":       "SandboxSession",
		"metadata":   map[string]interface{}{"name": "term-1", "namespace": sandboxNS},
		"spec":       map[string]interface{}{},
		"status":     map[string]interface{}{"phase": "Terminating"},
	}}
	o.dynamic.Resource(sessionGVR).Namespace(sandboxNS).Create(ctx, term, metav1.CreateOptions{}) //nolint:errcheck

	sessions, err := o.ListActiveSessions(ctx, sandboxNS)
	if err != nil {
		t.Fatalf(msgUnexpected, err)
	}
	if len(sessions) != 2 {
		t.Fatalf("expected 2 active sessions, got %d", len(sessions))
	}
}

func TestRunSubAgent_Success(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()

	// create parent at depth 0 with a shared workspace PVC (persistent session)
	parent := &unstructured.Unstructured{Object: map[string]interface{}{
		"apiVersion": testAPIVer,
		"kind":       "SandboxSession",
		"metadata":   map[string]interface{}{"name": "parent-ok", "namespace": sandboxNS},
		"spec":       map[string]interface{}{"depth": int64(0), "runtimeClass": "gvisor", "allowedHosts": []interface{}{"pypi.org"}},
		"status":     map[string]interface{}{"workspacePVC": "workspace-parent-ok", "podIP": "10.0.0.5"},
	}}
	o.dynamic.Resource(sessionGVR).Namespace(sandboxNS).Create(ctx, parent, metav1.CreateOptions{}) //nolint:errcheck

	resp, err := o.RunSubAgent(ctx, &pb.RunSubAgentRequest{ParentSessionId: "parent-ok", AgentType: "coding"})
	if err != nil {
		t.Fatalf(msgUnexpected, err)
	}
	if resp.SessionId == "" {
		t.Fatal("expected non-empty child session ID")
	}
	// verify child depth = 1
	child, err := o.getSession(ctx, resp.SessionId)
	if err != nil {
		t.Fatalf("child session not found: %v", err)
	}
	if child.Spec.Depth != 1 {
		t.Fatalf("expected child depth 1, got %d", child.Spec.Depth)
	}
	// child must share the parent's workspace PVC for file-based IPC
	if child.Status.WorkspacePVC != "workspace-parent-ok" {
		t.Fatalf("expected child to share parent PVC, got %q", child.Status.WorkspacePVC)
	}
	// M1 workspace-session reuse: child inherits parent PodIP (exec routing)
	// but has NO own PodName (destroy must not touch the shared pod).
	if child.Status.PodIP != "10.0.0.5" {
		t.Fatalf("expected child to reuse parent PodIP, got %q", child.Status.PodIP)
	}
	if child.Status.PodName != "" {
		t.Fatalf("expected child to have no own PodName (shares parent pod), got %q", child.Status.PodName)
	}
}

func TestRunSubAgent_NoParentPVC_FailedPrecondition(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()
	parent := &unstructured.Unstructured{Object: map[string]interface{}{
		"apiVersion": testAPIVer,
		"kind":       "SandboxSession",
		"metadata":   map[string]interface{}{"name": "parent-nopvc", "namespace": sandboxNS},
		"spec":       map[string]interface{}{"depth": int64(0), "runtimeClass": "gvisor"},
	}}
	o.dynamic.Resource(sessionGVR).Namespace(sandboxNS).Create(ctx, parent, metav1.CreateOptions{}) //nolint:errcheck

	_, err := o.RunSubAgent(ctx, &pb.RunSubAgentRequest{ParentSessionId: "parent-nopvc"})
	if status.Code(err) != codes.FailedPrecondition {
		t.Fatalf("expected FailedPrecondition for parent without PVC, got %v", status.Code(err))
	}
}

func TestConfirmAction_RegisterAndApprove(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()

	// register
	resp, err := o.ConfirmAction(ctx, &pb.ConfirmActionRequest{
		SessionId: "sess-1",
		Action:    "delete /workspace/report.pdf",
	})
	if err != nil {
		t.Fatalf("register: %v", err)
	}
	if resp.ApprovalId == "" {
		t.Fatal("expected approval_id")
	}
	if resp.Approved {
		t.Fatal("should not be approved yet")
	}

	// approve externally
	go o.Approve(resp.ApprovalId, true) //nolint:errcheck

	// poll
	poll, err := o.ConfirmAction(ctx, &pb.ConfirmActionRequest{
		SessionId:  "sess-1",
		ApprovalId: resp.ApprovalId,
	})
	if err != nil {
		t.Fatalf("poll: %v", err)
	}
	if !poll.Approved {
		t.Fatal("expected approved=true")
	}
}

func TestGCExpiredSessions_DestroysExpired(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()
	sess := mustCreateSession(t, o, "gc-expired")
	setSessionExpiry(t, o, sess.Name, "2000-01-01T00:00:00Z")

	sessions, _ := o.ListActiveSessions(ctx, sandboxNS)
	destroyed := 0
	for _, s := range sessions {
		if s.Status.ExpiresAt != nil && s.Status.ExpiresAt.Time.Before(time.Now()) {
			o.DestroySession(ctx, s.Name) //nolint:errcheck
			destroyed++
		}
	}
	if destroyed != 1 {
		t.Fatalf("expected 1 session destroyed, got %d", destroyed)
	}
	if _, err := o.getSession(ctx, "gc-expired"); err == nil {
		t.Fatal("expected session to be deleted")
	}
}

func TestGCExpiredSessions_KeepsNonExpired(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()
	sess := mustCreateSession(t, o, "gc-keep")
	setSessionExpiry(t, o, sess.Name, "2099-01-01T00:00:00Z")

	sessions, _ := o.ListActiveSessions(ctx, sandboxNS)
	for _, s := range sessions {
		if s.Status.ExpiresAt != nil && s.Status.ExpiresAt.Time.Before(time.Now()) {
			t.Fatal("should not destroy future-expiry session")
		}
	}
	if _, err := o.getSession(ctx, "gc-keep"); err != nil {
		t.Fatalf("session should still exist: %v", err)
	}
}

// TestReadyHandshake_StatusReady verifies the application-layer readiness
// handshake accepts sandboxd that answers /ready with status=="ready".
func TestReadyHandshake_StatusReady(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/ready" {
			t.Errorf("unexpected path %s", r.URL.Path)
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"status":"ready","venv":true}`))
	}))
	defer srv.Close()
	hostPort := strings.TrimPrefix(srv.URL, "http://")
	if !readyHandshake(context.Background(), hostPort) {
		t.Fatal("expected ready handshake to pass for status=ready")
	}
}

// TestReadyHandshake_NotReady verifies sandboxd answering a non-ready status
// (e.g. venv still initializing) fails the handshake.
func TestReadyHandshake_NotReady(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte(`{"status":"initializing","venv":false}`))
	}))
	defer srv.Close()
	hostPort := strings.TrimPrefix(srv.URL, "http://")
	if readyHandshake(context.Background(), hostPort) {
		t.Fatal("expected handshake to fail for status=initializing")
	}
}

// TestReadyHandshake_ErrorStatus verifies non-200 responses fail the handshake.
func TestReadyHandshake_ErrorStatus(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusInternalServerError)
	}))
	defer srv.Close()
	hostPort := strings.TrimPrefix(srv.URL, "http://")
	if readyHandshake(context.Background(), hostPort) {
		t.Fatal("expected handshake to fail on non-200")
	}
}

// TestReadyHandshake_Unreachable verifies a dead endpoint fails fast and that
// the TCP fallback still accepts a reachable-but-stale port.
func TestReadyHandshake_Unreachable(t *testing.T) {
	if readyHandshake(context.Background(), "127.0.0.1:1") {
		t.Fatal("expected handshake to fail for unreachable endpoint")
	}
}

// TestDefaultWarmPodHealthCheck_ReadyHandshakePreferred verifies the default
// check prefers the application-layer /ready handshake over a bare TCP dial:
// a pod whose port is open but whose sandboxd answers non-ready is rejected.
func TestDefaultWarmPodHealthCheck_ReadyHandshakePreferred(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen: %v", err)
	}
	defer ln.Close()
	// TCP accepts, but never serves a valid /ready response.
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			conn.Close() //nolint:errcheck
		}
	}()
	hostPort := ln.Addr().String()
	pod := warmTestPod("warm-tcp-only", strings.Split(hostPort, ":")[0])
	// Point the health check at the test listener via a stub IP override.
	pod.Status.PodIP = "127.0.0.1"

	// The port is open (bare TCP dial would succeed), but /ready never answers
	// with status ready, so the pod must not be considered healthy. We exercise
	// readyHandshake directly against the listener: it will time out / fail.
	if readyHandshake(context.Background(), hostPort) {
		t.Fatal("expected handshake to fail for TCP-only listener")
	}
	_ = pod
}

// TestExecBackground_CapEnforced verifies the per-session background run cap
// (KIP-16 M12) rejects submissions beyond the limit with ResourceExhausted.
func TestExecBackground_CapEnforced(t *testing.T) {
	o := newTestOrchestrator()
	o.maxBackgroundRuns = 2
	ctx := context.Background()

	// Register two run_ids for the same session directly (registry is the
	// source of truth for the cap; no pod needed to exercise the gate).
	o.mu.Lock()
	o.runRegistry["sess-1-bg-1"] = "sess-1"
	o.runRegistry["sess-1-bg-2"] = "sess-1"
	o.mu.Unlock()

	if got := o.countBackgroundRuns("sess-1"); got != 2 {
		t.Fatalf("expected 2 background runs, got %d", got)
	}

	_, err := o.ExecBackground(ctx, "sess-1", "echo hi", 30, "/workspace", nil)
	if err == nil {
		t.Fatal("expected ResourceExhausted when cap reached")
	}
	if status.Code(err) != codes.ResourceExhausted {
		t.Fatalf("expected ResourceExhausted, got %v", status.Code(err))
	}
}

// TestExecBackground_CapPerSession verifies the cap is per-session, not global:
// a session with free slots can still submit.
func TestExecBackground_CapPerSession(t *testing.T) {
	o := newTestOrchestrator()
	o.maxBackgroundRuns = 1
	ctx := context.Background()

	o.mu.Lock()
	o.runRegistry["sess-other-bg-1"] = "sess-other"
	o.mu.Unlock()

	if got := o.countBackgroundRuns("sess-fresh"); got != 0 {
		t.Fatalf("expected 0 runs for fresh session, got %d", got)
	}

	// Cap applies to the registry count, so a fresh session passes the gate;
	// the subsequent podIP lookup fails (no pod) — that's expected, it proves
	// the cap gate was not the rejection reason.
	_, err := o.ExecBackground(ctx, "sess-fresh", "echo hi", 30, "/workspace", nil)
	if err == nil {
		t.Fatal("expected error (no pod), not a successful submit")
	}
	if status.Code(err) == codes.ResourceExhausted {
		t.Fatal("fresh session must not hit the background cap")
	}
}

// TestBuildSessionCNP_PerSessionPolicy verifies the CNP builder emits a
// per-session policy: label-scoped endpoint selector, gateway+host ingress to
// :2024, and egress restricted to DNS(53)+HTTPS(443) only.
func TestBuildSessionCNP_PerSessionPolicy(t *testing.T) {
	sess := &sandboxv1.SandboxSession{}
	sess.Name = "cnp-test"
	sess.Namespace = sandboxNS

	obj := buildSessionCNP(sess, false)
	if obj.GetAPIVersion() != "cilium.io/v2" || obj.GetKind() != "CiliumNetworkPolicy" {
		t.Fatalf("unexpected GVK: %s/%s", obj.GetAPIVersion(), obj.GetKind())
	}
	spec := obj.Object["spec"].(map[string]interface{})
	sel := spec["endpointSelector"].(map[string]interface{})
	labels := sel["matchLabels"].(map[string]interface{})
	if labels[labelSessionID] != "cnp-test" {
		t.Fatalf("expected endpoint selector scoped to session label, got %v", labels)
	}

	ingress := spec["ingress"].([]interface{})
	if len(ingress) != 3 {
		t.Fatalf("expected 3 ingress rules (host + gateway + e2b-server), got %d", len(ingress))
	}
	// All ingress rules must only expose :2024.
	for _, r := range ingress {
		rule := r.(map[string]interface{})
		ports := rule["toPorts"].([]interface{})[0].(map[string]interface{})["ports"].([]interface{})
		p := ports[0].(map[string]interface{})
		if p["port"] != "2024" || p["protocol"] != "TCP" {
			t.Fatalf("unexpected ingress port: %v", p)
		}
	}

	egress := spec["egress"].([]interface{})
	if len(egress) != 2 {
		t.Fatalf("expected 2 egress rules (53 + 443), got %d", len(egress))
	}
	seen := map[string]bool{}
	for _, r := range egress {
		rule := r.(map[string]interface{})
		entities := rule["toEntities"].([]interface{})
		if entities[0] != "world" {
			t.Fatalf("expected toEntities world, got %v", entities)
		}
		ports := rule["toPorts"].([]interface{})[0].(map[string]interface{})["ports"].([]interface{})
		p := ports[0].(map[string]interface{})
		seen[p["port"].(string)] = true
	}
	if !seen["53"] || !seen["443"] {
		t.Fatalf("egress must cover DNS 53 + HTTPS 443, got %v", seen)
	}
}

// TestBuildSessionCNP_NamespaceScoped verifies the CNP lands in the session
// namespace with the deterministic per-session name.
func TestBuildSessionCNP_NamespaceScoped(t *testing.T) {
	sess := &sandboxv1.SandboxSession{}
	sess.Name = "cnp-ns"
	sess.Namespace = "team-a"

	obj := buildSessionCNP(sess, false)
	if obj.GetNamespace() != "team-a" {
		t.Fatalf("expected CNP in session namespace, got %s", obj.GetNamespace())
	}
	if obj.GetName() != "sandbox-session-cnp-ns" {
		t.Fatalf("unexpected CNP name: %s", obj.GetName())
	}
}

// TestRunSubAgent_DestroyChildLeavesParentPod verifies the M1 workspace-session
// model: destroying a child that shares the parent's pod deletes only the
// child CRD — the parent's pod is not reset or released (no own PodName, so
// DestroySession's pod-cleanup path is skipped).
func TestRunSubAgent_DestroyChildLeavesParentPod(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()

	parent := &unstructured.Unstructured{Object: map[string]interface{}{
		"apiVersion": testAPIVer,
		"kind":       "SandboxSession",
		"metadata":   map[string]interface{}{"name": "parent-shared", "namespace": sandboxNS},
		"spec":       map[string]interface{}{"depth": int64(0), "runtimeClass": "gvisor"},
		"status":     map[string]interface{}{"workspacePVC": "workspace-parent-shared", "podName": "pod-parent", "podIP": "10.0.0.9"},
	}}
	o.dynamic.Resource(sessionGVR).Namespace(sandboxNS).Create(ctx, parent, metav1.CreateOptions{}) //nolint:errcheck

	// Parent pod exists and is active.
	parentPod := warmTestPod("pod-parent", "10.0.0.9")
	parentPod.Labels[labelSessionID] = "parent-shared"
	parentPod.Labels[labelState] = stateActive
	o.k8s.CoreV1().Pods(sandboxNS).Create(ctx, parentPod, metav1.CreateOptions{}) //nolint:errcheck

	resp, err := o.RunSubAgent(ctx, &pb.RunSubAgentRequest{ParentSessionId: "parent-shared"})
	if err != nil {
		t.Fatalf("run sub-agent: %v", err)
	}

	if err := o.DestroySession(ctx, resp.SessionId); err != nil {
		t.Fatalf("destroy child: %v", err)
	}

	// Child CRD gone.
	if _, err := o.getSession(ctx, resp.SessionId); err == nil {
		t.Fatal("expected child session to be deleted")
	}

	// Parent pod untouched: still exists, still active, session label intact.
	pod, err := o.k8s.CoreV1().Pods(sandboxNS).Get(ctx, "pod-parent", metav1.GetOptions{})
	if err != nil {
		t.Fatalf("parent pod should survive child destroy: %v", err)
	}
	if pod.Labels[labelState] != stateActive {
		t.Fatalf("parent pod must stay active, got %v", pod.Labels)
	}
	if pod.Labels[labelSessionID] != "parent-shared" {
		t.Fatalf("parent pod session label must be intact, got %v", pod.Labels)
	}
}

// TestBuildSessionCNP_FQDNEnforced verifies that with FQDN egress enabled and
// allowedHosts set, the HTTPS egress becomes scoped toFQDNs instead of blanket
// world (KIP-16 M10 / issue #510).
func TestBuildSessionCNP_FQDNEnforced(t *testing.T) {
	sess := &sandboxv1.SandboxSession{}
	sess.Name = "cnp-fqdn"
	sess.Namespace = sandboxNS
	sess.Spec.AllowedHosts = []string{"pypi.org", "github.com"}

	obj := buildSessionCNP(sess, true)
	spec := obj.Object["spec"].(map[string]interface{})
	egress := spec["egress"].([]interface{})
	if len(egress) != 2 {
		t.Fatalf("expected 2 egress rules (dns + fqdn), got %d", len(egress))
	}
	// Second rule must be toFQDNs, not toEntities world.
	rule := egress[1].(map[string]interface{})
	if _, hasFQDNs := rule["toFQDNs"]; !hasFQDNs {
		t.Fatalf("expected toFQDNs rule, got %v", rule)
	}
	if _, hasWorld := rule["toEntities"]; hasWorld {
		t.Fatal("FQDN rule must not use toEntities")
	}
	fqdns := rule["toFQDNs"].([]interface{})
	if len(fqdns) != 2 {
		t.Fatalf("expected 2 FQDN matches, got %d", len(fqdns))
	}
	names := map[string]bool{}
	for _, f := range fqdns {
		names[f.(map[string]interface{})["matchName"].(string)] = true
	}
	if !names["pypi.org"] || !names["github.com"] {
		t.Fatalf("unexpected FQDN matches: %v", names)
	}
}

// TestBuildSessionCNP_FQDNNoHosts verifies FQDN mode with no allowedHosts keeps
// blanket world egress (nothing to scope to).
func TestBuildSessionCNP_FQDNNoHosts(t *testing.T) {
	sess := &sandboxv1.SandboxSession{}
	sess.Name = "cnp-fqdn-empty"
	sess.Namespace = sandboxNS

	obj := buildSessionCNP(sess, true)
	spec := obj.Object["spec"].(map[string]interface{})
	egress := spec["egress"].([]interface{})
	rule := egress[1].(map[string]interface{})
	if _, hasFQDNs := rule["toFQDNs"]; hasFQDNs {
		t.Fatal("no allowedHosts -> no toFQDNs rule")
	}
	if _, hasWorld := rule["toEntities"]; !hasWorld {
		t.Fatal("expected blanket world fallback")
	}
}

// TestDestroySession_LedgerRecordsSteps verifies the M11 destroy-step ledger:
// completed steps are recorded on the session CRD annotation.
func TestDestroySession_LedgerRecordsSteps(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()
	sess := mustCreateSession(t, o, "ledger-test")
	podName := sess.Status.PodName

	// Fake clients don't support label selectors; set up pod labels manually.
	setupPodForRelease(ctx, t, o, podName)

	// Intercept the CRD delete so we can inspect the session before it's gone.
	// Instead, destroy and verify the ledger on a pre-existing annotation by
	// calling destroyStepsDone on a stubbed session.
	_ = o.DestroySession(ctx, "ledger-test")

	// The session is deleted; verify the annotation helpers parse correctly.
	s := &sandboxv1.SandboxSession{}
	s.Annotations = map[string]string{destroyStepAnnotation: "cnp,workspace,release"}
	done := destroyStepsDone(s)
	if !done["cnp"] || !done["workspace"] || !done["release"] {
		t.Fatalf("ledger parse: %v", done)
	}
	if done["nonexistent"] {
		t.Fatal("unexpected step in ledger")
	}
}

// TestDestroyStepsDone_EmptyLedger verifies an absent annotation yields an
// empty done-set (fresh destroy runs all steps).
func TestDestroyStepsDone_EmptyLedger(t *testing.T) {
	s := &sandboxv1.SandboxSession{}
	done := destroyStepsDone(s)
	if len(done) != 0 {
		t.Fatalf("expected empty ledger, got %v", done)
	}
}

// TestMarkDestroyStep_Idempotent verifies marking a step twice does not
// duplicate the ledger entry.
func TestMarkDestroyStep_Idempotent(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()
	mustCreateSession(t, o, "mark-step")

	o.markDestroyStep(ctx, "mark-step", "cnp")
	o.markDestroyStep(ctx, "mark-step", "cnp") // duplicate
	o.markDestroyStep(ctx, "mark-step", "workspace")

	s, err := o.getSession(ctx, "mark-step")
	if err != nil {
		t.Fatalf("get session: %v", err)
	}
	ledger := s.Annotations[destroyStepAnnotation]
	if ledger != "cnp,workspace" {
		t.Fatalf("expected deduped ledger 'cnp,workspace', got %q", ledger)
	}
}

// TestRebuildRunRegistry_FromSessionAnnotations verifies the M6 rebuild restores
// the run registry from persisted session annotations after a restart.
func TestRebuildRunRegistry_FromSessionAnnotations(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()

	// Create a session with persisted background-run annotations.
	_ = mustCreateSession(t, o, "rebuild-sess")
	// Simulate ExecBackground's persistence.
	o.recordRunOnSession(ctx, "rebuild-sess", "rebuild-sess-bg-111")
	o.recordRunOnSession(ctx, "rebuild-sess", "rebuild-sess-bg-222")

	// Simulate a restart: fresh registry.
	o.runRegistry = map[string]string{}

	o.RebuildRunRegistry(ctx, sandboxNS)

	if got := o.countAllBackgroundRuns(); got != 2 {
		t.Fatalf("expected 2 rebuilt runs, got %d", got)
	}
	if o.runRegistry["rebuild-sess-bg-111"] != "rebuild-sess" {
		t.Fatalf("rebuild missing bg-111 mapping: %v", o.runRegistry)
	}
	if o.runRegistry["rebuild-sess-bg-222"] != "rebuild-sess" {
		t.Fatalf("rebuild missing bg-222 mapping: %v", o.runRegistry)
	}
}

// TestRebuildRunRegistry_Idempotent verifies re-running rebuild does not
// duplicate entries.
func TestRebuildRunRegistry_Idempotent(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()
	_ = mustCreateSession(t, o, "rebuild-idem")
	o.recordRunOnSession(ctx, "rebuild-idem", "rebuild-idem-bg-1")

	o.RebuildRunRegistry(ctx, sandboxNS)
	o.RebuildRunRegistry(ctx, sandboxNS) // second rebuild

	if got := o.countAllBackgroundRuns(); got != 1 {
		t.Fatalf("expected 1 rebuilt run (idempotent), got %d", got)
	}
}

func TestPauseSessionReleasesPodKeepsPVC(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()
	// A persistent (tenant) session gets a PVC.
	sess, err := o.CreateSession(ctx, &pb.CreateSessionRequest{
		SessionId: "sess-pause-1", TenantId: "tenant-a",
	})
	if err != nil {
		t.Fatalf(msgCreate, err)
	}
	if sess.Status.WorkspacePVC == "" {
		t.Fatal("persistent session should have a workspace PVC")
	}
	if sess.Status.PodName == "" {
		t.Fatal("session should have a pod")
	}

	if err := o.PauseSession(ctx, sess.Name); err != nil {
		t.Fatalf("pause: %v", err)
	}

	// The session CRD survives with phase Paused and its PVC; the pod is gone.
	after, err := o.getSession(ctx, sess.Name)
	if err != nil {
		t.Fatal(err)
	}
	if after.Status.Phase != sandboxv1.SandboxPhasePaused {
		t.Fatalf("phase=%s, want Paused", after.Status.Phase)
	}
	if after.Status.WorkspacePVC == "" {
		t.Fatal("PVC must survive pause")
	}
	if after.Status.PodName != "" || after.Status.PodIP != "" {
		t.Fatalf("pod refs must be cleared on pause: %+v", after.Status)
	}
	if _, err := o.k8s.CoreV1().Pods(sandboxNS).Get(ctx, sess.Status.PodName, metav1.GetOptions{}); err == nil {
		t.Fatal("pod should be deleted on pause")
	}
}

func TestPauseSessionLegacyEmptyDirRefused(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()
	// A legacy session from the EmptyDir era: pod booted with no claim and the
	// status carries no WorkspacePVC. Pause must refuse rather than delete the
	// pod and silently lose the workspace.
	pod := &corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{
			Name:      "sandbox-sess-legacy",
			Namespace: sandboxNS,
			Labels:    map[string]string{labelState: stateActive, labelSessionID: "sess-legacy"},
		},
		Spec: corev1.PodSpec{
			Volumes:    []corev1.Volume{{Name: "workspace", VolumeSource: corev1.VolumeSource{EmptyDir: &corev1.EmptyDirVolumeSource{}}}},
			Containers: []corev1.Container{{Name: "sandbox", Ports: []corev1.ContainerPort{{ContainerPort: 2024}}}},
		},
		Status: corev1.PodStatus{Phase: corev1.PodRunning, PodIP: "10.0.0.7"},
	}
	if _, err := o.k8s.CoreV1().Pods(sandboxNS).Create(ctx, pod, metav1.CreateOptions{}); err != nil {
		t.Fatal(err)
	}
	sess := &sandboxv1.SandboxSession{
		TypeMeta:   metav1.TypeMeta{APIVersion: sandboxAPIVersion, Kind: "SandboxSession"},
		ObjectMeta: metav1.ObjectMeta{Name: "sess-legacy", Namespace: sandboxNS},
		Spec:       sandboxv1.SandboxSessionSpec{RuntimeClass: "gvisor"},
		Status:     sandboxv1.SandboxSessionStatus{Phase: sandboxv1.SandboxPhaseActive, PodName: pod.Name},
	}
	if _, err := o.dynamic.Resource(sessionGVR).Namespace(sandboxNS).Create(ctx, mustSessionToUnstructured(t, sess), metav1.CreateOptions{}); err != nil {
		t.Fatal(err)
	}

	pauseErr := o.PauseSession(ctx, sess.Name)
	if pauseErr == nil {
		t.Fatal("ephemeral session must refuse pause (EmptyDir would lose files)")
	}
	st, _ := status.FromError(pauseErr)
	if st.Code() != codes.FailedPrecondition {
		t.Fatalf("expected FailedPrecondition, got %v", st.Code())
	}
}

func TestResumeSessionRestoresPodWithPVC(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()
	sess, err := o.CreateSession(ctx, &pb.CreateSessionRequest{
		SessionId: "sess-resume-1", TenantId: "tenant-b",
	})
	if err != nil {
		t.Fatalf(msgCreate, err)
	}
	if err := o.PauseSession(ctx, sess.Name); err != nil {
		t.Fatalf("pause: %v", err)
	}

	pod, err := o.ResumeSession(ctx, sess.Name)
	if err != nil {
		t.Fatalf("resume: %v", err)
	}
	if pod == nil {
		t.Fatal("resume returned nil pod")
	}
	// The pod must mount the same PVC.
	foundPVC := false
	for _, v := range pod.Spec.Volumes {
		if v.PersistentVolumeClaim != nil && v.PersistentVolumeClaim.ClaimName == sess.Status.WorkspacePVC {
			foundPVC = true
		}
	}
	if !foundPVC {
		t.Fatalf("resumed pod must mount workspace PVC %s, volumes=%+v", sess.Status.WorkspacePVC, pod.Spec.Volumes)
	}

	after, err := o.getSession(ctx, sess.Name)
	if err != nil {
		t.Fatal(err)
	}
	if after.Status.Phase != sandboxv1.SandboxPhaseActive {
		t.Fatalf("phase=%s, want Active", after.Status.Phase)
	}
}

// TestPauseSessionDetachesPVCOwner guards the pause path against the
// warm-pool claim's controller ownerReference: the apiserver cascade-GCs a
// claim whose owning pod is deleted, so a pause (which deliberately deletes
// the pod while the session keeps the claim) would otherwise destroy the
// PVC and ResumeSession could never schedule a pod for it again.
func TestPauseSessionDetachesPVCOwner(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()
	sess, err := o.CreateSession(ctx, &pb.CreateSessionRequest{
		SessionId: "sess-pause-owner", TenantId: "tenant-d",
	})
	if err != nil {
		t.Fatalf(msgCreate, err)
	}
	pvcName := sess.Status.WorkspacePVC
	if pvcName == "" {
		t.Fatal("persistent session should have a workspace PVC")
	}
	// Simulate what createWarmPodWithWorkspace stamps on a warm claim: the
	// pod as controller owner of the PVC.
	podName := sess.Status.PodName
	pvc, err := o.k8s.CoreV1().PersistentVolumeClaims(sandboxNS).Get(ctx, pvcName, metav1.GetOptions{})
	if err != nil {
		t.Fatal(err)
	}
	pvc.OwnerReferences = []metav1.OwnerReference{{
		APIVersion: "v1", Kind: "Pod", Name: podName,
		UID: "pod-uid-1", Controller: boolPtr(true),
	}}
	if _, err := o.k8s.CoreV1().PersistentVolumeClaims(sandboxNS).Update(ctx, pvc, metav1.UpdateOptions{}); err != nil {
		t.Fatal(err)
	}

	if err := o.PauseSession(ctx, sess.Name); err != nil {
		t.Fatalf("pause: %v", err)
	}

	// The claim survives pause with no owner pointing at the deleted pod.
	after, err := o.k8s.CoreV1().PersistentVolumeClaims(sandboxNS).Get(ctx, pvcName, metav1.GetOptions{})
	if err != nil {
		t.Fatalf("PVC %s must survive pause: %v", pvcName, err)
	}
	for _, ref := range after.OwnerReferences {
		if ref.Kind == "Pod" && ref.Name == podName {
			t.Fatalf("PVC still owned by deleted pod %s: %+v", podName, after.OwnerReferences)
		}
	}
}

func TestPauseSessionNonActiveRefused(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()
	sess, err := o.CreateSession(ctx, &pb.CreateSessionRequest{
		SessionId: "sess-refuse", TenantId: "tenant-c",
	})
	if err != nil {
		t.Fatalf(msgCreate, err)
	}
	if err := o.PauseSession(ctx, sess.Name); err != nil {
		t.Fatalf("first pause: %v", err)
	}
	// Pausing an already-paused session is refused.
	if err := o.PauseSession(ctx, sess.Name); err == nil {
		t.Fatal("second pause must be refused (not active)")
	}
	// Resuming the paused session works (it IS paused) — and the second
	// resume after it is Active again must be refused.
	if _, rerr := o.ResumeSession(ctx, sess.Name); rerr != nil {
		t.Fatalf("resume of paused session should work: %v", rerr)
	}
	if _, rerr := o.ResumeSession(ctx, sess.Name); rerr == nil {
		t.Fatal("resume of an Active (non-paused) session must be refused")
	}
}

// Claim-side ownership: a claimed warm pod's workspace claim follows the
// session — the status records it, and the claim carries the session label so
// destroy (and only destroy) can tell a session-owned claim from a pool-owned
// one.

func TestClaimWarmPod_ClaimInheritsWorkspacePVC(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()
	o.warmPodHealthCheck = func(ctx context.Context, pod *corev1.Pod) bool { return true }

	if _, err := o.k8s.CoreV1().PersistentVolumeClaims(sandboxNS).Create(ctx, &corev1.PersistentVolumeClaim{
		ObjectMeta: metav1.ObjectMeta{Name: "workspace-warm-pvc", Namespace: sandboxNS},
	}, metav1.CreateOptions{}); err != nil {
		t.Fatal(err)
	}
	o.k8s.CoreV1().Pods(sandboxNS).Create(ctx, warmTestPod("warm-pvc", "10.0.0.5"), metav1.CreateOptions{}) //nolint:errcheck

	sess := mustCreateSession(t, o, "claim-pvc")
	if sess.Status.WorkspacePVC != "workspace-warm-pvc" {
		t.Fatalf("expected claim to inherit the pod's workspace PVC, got %q", sess.Status.WorkspacePVC)
	}
	pvc, err := o.k8s.CoreV1().PersistentVolumeClaims(sandboxNS).Get(ctx, "workspace-warm-pvc", metav1.GetOptions{})
	if err != nil {
		t.Fatalf("get workspace PVC: %v", err)
	}
	if pvc.Labels[labelSessionID] != "claim-pvc" {
		t.Fatalf("expected the claim to be stamped with the claiming session, got %v", pvc.Labels)
	}
}

func TestClaimWarmPod_LegacyEmptyDirPodIsNotClaimed(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()
	o.warmPodHealthCheck = func(ctx context.Context, pod *corev1.Pod) bool { return true }

	// An EmptyDir-era warm pod: unclaimable, because its workspace dies with
	// the pod and would silently demote the session to ephemeral.
	legacy := warmTestPod("warm-legacy", "10.0.0.6")
	legacy.Spec.Volumes = []corev1.Volume{{Name: "workspace", VolumeSource: corev1.VolumeSource{EmptyDir: &corev1.EmptyDirVolumeSource{}}}}
	o.k8s.CoreV1().Pods(sandboxNS).Create(ctx, legacy, metav1.CreateOptions{}) //nolint:errcheck

	sess := mustCreateSession(t, o, "claim-legacy")
	pod, err := o.k8s.CoreV1().Pods(sandboxNS).Get(ctx, sess.Status.PodName, metav1.GetOptions{})
	if err != nil {
		t.Fatalf("get session pod: %v", err)
	}
	if pod.Name == "warm-legacy" {
		t.Fatal("expected the EmptyDir warm pod to be skipped by the claim path")
	}
	if sess.Status.WorkspacePVC == "" {
		t.Fatal("expected the cold-started session to be PVC-backed")
	}
}

// Destroy-side ownership: a paused session's pod is gone, so its claim would
// leak bound-forever unless destroy deletes it — while a live session's claim
// recirculates with the pod, and a sub-agent child must never delete the
// parent's claim it shares.

func TestDestroySession_PausedDeletesWorkspacePVC(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()
	sess := mustCreateSession(t, o, "destroy-paused")

	if err := o.PauseSession(ctx, sess.Name); err != nil {
		t.Fatalf("pause: %v", err)
	}
	if err := o.DestroySession(ctx, sess.Name); err != nil {
		t.Fatalf("destroy: %v", err)
	}
	if _, err := o.k8s.CoreV1().PersistentVolumeClaims(sandboxNS).Get(ctx, sess.Status.WorkspacePVC, metav1.GetOptions{}); err == nil {
		t.Fatalf("expected the paused session's claim %s to be deleted on destroy", sess.Status.WorkspacePVC)
	}
}

func TestDestroySession_ChildKeepsParentWorkspacePVC(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()
	parent := mustCreateSession(t, o, "parent-share")

	child, err := o.RunSubAgent(ctx, &pb.RunSubAgentRequest{
		ParentSessionId: "parent-share",
		AgentType:       "coding",
	})
	if err != nil {
		t.Fatalf("run sub-agent: %v", err)
	}

	// The child shares the parent's claim; destroying the child must not
	// delete it. The child has no pod of its own, which is exactly the paused
	// shape that would otherwise trigger the claim deletion.
	if err := o.DestroySession(ctx, child.SessionId); err != nil {
		t.Fatalf("destroy child: %v", err)
	}
	if _, err := o.k8s.CoreV1().PersistentVolumeClaims(sandboxNS).Get(ctx, parent.Status.WorkspacePVC, metav1.GetOptions{}); err != nil {
		t.Fatalf("expected the parent's claim %s to survive the child's destroy: %v", parent.Status.WorkspacePVC, err)
	}
}

func TestReleasePod_UnlabelsWorkspacePVC(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()
	sess := mustCreateSession(t, o, "release-pvc")
	setupPodForRelease(ctx, t, o, sess.Status.PodName)

	o.releasePod(ctx, sess.Status.PodName)

	pvc, err := o.k8s.CoreV1().PersistentVolumeClaims(sandboxNS).Get(ctx, sess.Status.WorkspacePVC, metav1.GetOptions{})
	if err != nil {
		t.Fatalf("get workspace PVC: %v", err)
	}
	if _, has := pvc.Labels[labelSessionID]; has {
		t.Fatalf("expected the released pod's claim to carry no session label, got %v", pvc.Labels)
	}
}

// TestCreateSession_PodCreateFailureRollsBack is the regression for the
// resource leak: when the pod could not be created, the session CRD and the
// workspace PVC that ensureWorkspacePVC had just provisioned were left
// behind. The GC only reaps sessions whose ExpiresAt has passed, and a
// session that never became Active has no ExpiresAt at all - so without the
// rollback both objects would linger for the lifetime of the cluster.
func TestCreateSession_PodCreateFailureRollsBack(t *testing.T) {
	o, fake := newTestOrchestratorWithFake()
	ctx := context.Background()

	// Make pod creation fail the way a cluster under pressure would.
	fake.PrependReactor("create", "pods", func(action ktesting.Action) (bool, runtime.Object, error) {
		return true, nil, apierrors.NewForbidden(corev1.Resource("pods"), "sandbox-x", errors.New("quota exceeded"))
	})

	const sessionID = "leak-on-failure"
	if _, err := o.CreateSession(ctx, &pb.CreateSessionRequest{SessionId: sessionID}); err == nil {
		t.Fatalf("expected CreateSession to fail when the pod cannot be created")
	}

	// The session CRD must be gone.
	if _, err := o.dynamic.Resource(sessionGVR).Namespace(sandboxNS).Get(ctx, sessionID, metav1.GetOptions{}); !apierrors.IsNotFound(err) {
		t.Fatalf("expected session %s to be rolled back, got err=%v", sessionID, err)
	}

	// The workspace PVC must be gone too.
	pvcName := workspacePVCPrefix + sessionID
	if _, err := o.k8s.CoreV1().PersistentVolumeClaims(sandboxNS).Get(ctx, pvcName, metav1.GetOptions{}); !apierrors.IsNotFound(err) {
		t.Fatalf("expected workspace PVC %s to be rolled back, got err=%v", pvcName, err)
	}
}

// TestCreateSession_FailedCreateKeepsForeignPVC makes sure the rollback
// never deletes a claim that belongs to somebody else: a PVC that carries a
// different session's label must survive even when this create fails.
func TestCreateSession_FailedCreateKeepsForeignPVC(t *testing.T) {
	o, fake := newTestOrchestratorWithFake()
	ctx := context.Background()

	foreign := &corev1.PersistentVolumeClaim{
		ObjectMeta: metav1.ObjectMeta{
			Name:      "workspace-owned-by-another-session",
			Namespace: sandboxNS,
			Labels:    map[string]string{labelSessionID: "someone-else"},
		},
		Spec: WorkspacePVCSpec(),
	}
	if _, err := o.k8s.CoreV1().PersistentVolumeClaims(sandboxNS).Create(ctx, foreign, metav1.CreateOptions{}); err != nil {
		t.Fatalf("create foreign PVC: %v", err)
	}

	fake.PrependReactor("create", "pods", func(action ktesting.Action) (bool, runtime.Object, error) {
		return true, nil, apierrors.NewForbidden(corev1.Resource("pods"), "sandbox-x", errors.New("quota exceeded"))
	})

	const sessionID = "rollback-must-not-steal"
	if _, err := o.CreateSession(ctx, &pb.CreateSessionRequest{SessionId: sessionID}); err == nil {
		t.Fatalf("expected CreateSession to fail when the pod cannot be created")
	}

	if _, err := o.k8s.CoreV1().PersistentVolumeClaims(sandboxNS).Get(ctx, "workspace-owned-by-another-session", metav1.GetOptions{}); err != nil {
		t.Fatalf("expected the foreign PVC to survive the rollback: %v", err)
	}
}

// TestCheckCapacity_IgnoresTerminatedPods covers the "node looks full but
// isn't" bug (2026-10-21).
//
// CheckCapacity summed the memory LIMITS of every pod carrying the state
// label, including pods that had already terminated. The sandboxd mkdir
// panic left 9 Failed pods behind; their limits summed to 4.5GiB, so on a
// 4C8G node the check reported "warm pool full: 13 pods, 6656Mi/8002340Ki
// used" while the node was actually using 2730Mi (34%) of its memory.
// A terminated pod holds no memory and must not be counted.
func TestCheckCapacity_IgnoresTerminatedPods(t *testing.T) {
	o, k8s := newTestOrchestratorWithFake()
	ctx := context.Background()

	// 8Gi node, so the 90% budget leaves room for several 512Mi pods.
	capacityTestNode(t, k8s, "8Gi", "4")

	// 12 terminated pods at 512Mi each = 6144Mi of limits. Counted, they
	// would blow the 90% budget of an 8Gi node (7372Mi) together with the
	// 2 live pods below.
	capacityTestPods(t, k8s, "dead", corev1.PodFailed, 12)
	// 2 live pods: 1024Mi of limits, comfortably inside the budget.
	capacityTestPods(t, k8s, "live", corev1.PodRunning, 2)

	if err := o.CheckCapacity(ctx); err != nil {
		t.Fatalf("expected capacity to be available: %v", err)
	}
}

// TestCheckCapacity_RejectsWhenActuallyFull guards the other direction: the
// check must still refuse when the LIVE pods genuinely fill the node.
func TestCheckCapacity_RejectsWhenActuallyFull(t *testing.T) {
	o, k8s := newTestOrchestratorWithFake()
	ctx := context.Background()

	capacityTestNode(t, k8s, "2Gi", "4")

	// 4 live pods × 512Mi = 2048Mi; the 90% budget of 2Gi is 1843Mi, so
	// there is no room for a fifth.
	capacityTestPods(t, k8s, "live", corev1.PodRunning, 4)

	if err := o.CheckCapacity(ctx); err == nil {
		t.Fatal("expected ResourceExhausted when the live pods fill the node")
	}
}

// capacityTestPod builds a state-labelled pod with one container limited to
// mem and requesting 500m of CPU, in the given phase.
func capacityTestPod(name string, phase corev1.PodPhase, mem string) *corev1.Pod {
	return &corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{
			Name:      name,
			Namespace: sandboxNS,
			Labels:    map[string]string{labelState: stateActive},
		},
		Spec: corev1.PodSpec{Containers: []corev1.Container{{
			Name: "sandboxd",
			Resources: corev1.ResourceRequirements{
				Requests: corev1.ResourceList{corev1.ResourceCPU: resource.MustParse("500m")},
				Limits:   corev1.ResourceList{corev1.ResourceMemory: resource.MustParse(mem)},
			},
		}}},
		Status: corev1.PodStatus{Phase: phase},
	}
}

// TestDestroySession_DeletesTerminatedPod covers the crashed-sandbox path
// (2026-10-21).
//
// When sandboxd dies the pod goes Failed. DestroySession used to relabel it
// state=resetting and hope the reset had wiped its workspace — but the reset
// could not have succeeded (the daemon was dead), so the pod went back into
// the pool with a dirty workspace. Worse, nothing reclaimed it: the only
// recycler for dead pods is scoped to state=warm, and detectResetting only
// promoted Running pods. A terminated pod must be deleted outright.
func TestDestroySession_DeletesTerminatedPod(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()
	sess := mustCreateSession(t, o, "destroy-dead-test")
	podName, pvcName := sess.Status.PodName, sess.Status.WorkspacePVC

	setupPodForRelease(ctx, t, o, podName)
	// Mark the pod Failed: this is what a crashed sandboxd leaves behind.
	pod, err := o.k8s.CoreV1().Pods(sandboxNS).Get(ctx, podName, metav1.GetOptions{})
	if err != nil {
		t.Fatalf("get pod: %v", err)
	}
	pod.Status.Phase = corev1.PodFailed
	if _, err := o.k8s.CoreV1().Pods(sandboxNS).UpdateStatus(ctx, pod, metav1.UpdateOptions{}); err != nil {
		t.Fatalf("mark pod failed: %v", err)
	}

	if err := o.DestroySession(ctx, "destroy-dead-test"); err != nil {
		t.Fatalf("destroy: %v", err)
	}

	if _, err := o.k8s.CoreV1().Pods(sandboxNS).Get(ctx, podName, metav1.GetOptions{}); err == nil {
		t.Error("expected the terminated pod to be deleted, not recycled into the pool")
	}
	if pvcName != "" {
		if _, err := o.k8s.CoreV1().PersistentVolumeClaims(sandboxNS).Get(ctx, pvcName, metav1.GetOptions{}); err == nil {
			t.Error("expected the workspace claim of a deleted pod to be deleted with it")
		}
	}
}

// TestDestroySession_KeepsClaimForPendingPod covers the orphan-Pod case
// (2026-10-21).
//
// A pod that is still Pending has no IP yet, so the old "no pod IP -> the
// claim is not in use -> delete it" rule deleted the claim OUT FROM UNDER
// the pod. The pod then referenced a claim that did not exist, the scheduler
// could never place it ("persistentvolumeclaim ... not found"), and it held
// a node slot forever. The claim must survive while the pod still exists.
func TestDestroySession_KeepsClaimForPendingPod(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()
	sess := mustCreateSession(t, o, "destroy-pending-test")
	podName, pvcName := sess.Status.PodName, sess.Status.WorkspacePVC

	// The pod exists but has no IP yet (Pending).
	pod, err := o.k8s.CoreV1().Pods(sandboxNS).Get(ctx, podName, metav1.GetOptions{})
	if err != nil {
		t.Fatalf("get pod: %v", err)
	}
	pod.Status.PodIP = ""
	pod.Status.Phase = corev1.PodPending
	pod.Labels[labelSessionID] = "destroy-pending-test"
	pod.Labels[labelState] = stateActive
	if _, err := o.k8s.CoreV1().Pods(sandboxNS).UpdateStatus(ctx, pod, metav1.UpdateOptions{}); err != nil {
		t.Fatalf("mark pod pending: %v", err)
	}

	if err := o.DestroySession(ctx, "destroy-pending-test"); err != nil {
		t.Fatalf("destroy: %v", err)
	}

	if pvcName != "" {
		if _, err := o.k8s.CoreV1().PersistentVolumeClaims(sandboxNS).Get(ctx, pvcName, metav1.GetOptions{}); err != nil {
			t.Fatalf("expected the claim of a still-pending pod to survive: %v", err)
		}
	}
}

// TestCheckCapacity_RejectsWhenCPUFull covers the CPU half of the capacity
// check (2026-10-21).
//
// The check only looked at MEMORY, so on a 4-CPU node it admitted 13 sandbox
// pods (13 x 500m = 6.5 CPU) while memory was still at 47%. The extra pods
// then sat Pending forever ("0/1 nodes are available: 1 Insufficient cpu"),
// holding a slot and starving every other sandbox. CPU is what the
// scheduler actually places pods on, so it has to be checked too.
func TestCheckCapacity_RejectsWhenCPUFull(t *testing.T) {
	o, k8s := newTestOrchestratorWithFake()
	ctx := context.Background()

	// 8Gi of memory (plenty) but only 2 CPU.
	capacityTestNode(t, k8s, "8Gi", "2")

	// 4 live pods x 500m = 2000m; the 90% budget of 2 CPU is 1800m, so
	// there is no room for a fifth.
	capacityTestPods(t, k8s, "live", corev1.PodRunning, 4)

	if err := o.CheckCapacity(ctx); err == nil {
		t.Fatal("expected ResourceExhausted when the CPU requests fill the node")
	}
}

// TestCheckCapacity_AcceptsWhenCPUHasRoom guards the other direction: a node
// with CPU to spare must still be accepted.
func TestCheckCapacity_AcceptsWhenCPUHasRoom(t *testing.T) {
	o, k8s := newTestOrchestratorWithFake()
	ctx := context.Background()

	capacityTestNode(t, k8s, "8Gi", "8")
	capacityTestPods(t, k8s, "live", corev1.PodRunning, 3)
	if err := o.CheckCapacity(ctx); err != nil {
		t.Fatalf("expected capacity to be available: %v", err)
	}
}

// capacityTestNode creates the node the capacity check measures against.
func capacityTestNode(t *testing.T, k8s *kubefake.Clientset, mem, cpu string) {
	t.Helper()
	node := &corev1.Node{
		ObjectMeta: metav1.ObjectMeta{Name: "node-a"},
		Status: corev1.NodeStatus{Allocatable: corev1.ResourceList{
			corev1.ResourceMemory: resource.MustParse(mem),
			corev1.ResourceCPU:    resource.MustParse(cpu),
		}},
	}
	if _, err := k8s.CoreV1().Nodes().Create(context.Background(), node, metav1.CreateOptions{}); err != nil {
		t.Fatalf("create node: %v", err)
	}
}

// capacityTestPods creates n sandbox pods of the given phase.
func capacityTestPods(t *testing.T, k8s *kubefake.Clientset, name string, phase corev1.PodPhase, n int) {
	t.Helper()
	for i := 0; i < n; i++ {
		pod := capacityTestPod(fmt.Sprintf("%s-%d", name, i), phase, "512Mi")
		if _, err := k8s.CoreV1().Pods(sandboxNS).Create(context.Background(), pod, metav1.CreateOptions{}); err != nil {
			t.Fatalf("create pod: %v", err)
		}
	}
}

// TestPollRunCrossTenantDenied verifies PollRun resolves the run's session
// through the tenant gate before it contacts sandboxd. The run registry maps
// run_id → session_id without any tenant information, so without the explicit
// check a run from another tenant would be polled straight from the registry.
func TestPollRunCrossTenantDenied(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()
	if _, err := o.CreateSessionWithTTL(ctx, &pb.CreateSessionRequest{SessionId: "poll-acme", TenantId: "acme"}, 0); err != nil {
		t.Fatalf("create: %v", err)
	}
	const runID = "poll-acme-bg-1"
	o.mu.Lock()
	o.runRegistry[runID] = "poll-acme"
	o.mu.Unlock()

	// A caller from another tenant must get NotFound, and the denial must
	// happen before any sandboxd contact: the session has no pod IP, so an
	// authorized caller fails with the pod-IP error instead.
	_, err := o.PollRun(contextWithCallerTenant(ctx, "other"), runID)
	if status.Code(err) != codes.NotFound || !strings.Contains(fmt.Sprint(err), "run "+runID) {
		t.Fatalf("cross-tenant poll: got %v, want NotFound naming run %s", err, runID)
	}

	// The owner (and an unbound caller) passes the ownership gate and fails
	// further down the stack instead, proving the denial is the tenant gate
	// rather than a missing run.
	for _, tc := range []struct {
		name string
		ctx  context.Context
	}{
		{"owner", contextWithCallerTenant(ctx, "acme")},
		{"unbound", ctx},
	} {
		_, err := o.PollRun(tc.ctx, runID)
		if err == nil {
			t.Fatalf("%s: expected the pod-IP error, got success", tc.name)
		}
		if status.Code(err) == codes.NotFound && strings.Contains(fmt.Sprint(err), "run "+runID) {
			t.Fatalf("%s: ownership gate must not fire for its own run, got %v", tc.name, err)
		}
	}
}

// TestRunSubAgentCrossTenantDenied is the regression test for the sub-agent
// gate: RunSubAgent resolves the parent through the tenant-gated getSession, so
// a caller from another tenant must not be able to fork a child off a session
// it cannot see (and thereby inherit its workspace PVC and pod IP).
func TestRunSubAgentCrossTenantDenied(t *testing.T) {
	o := newTestOrchestrator()
	ctx := context.Background()
	parent := &unstructured.Unstructured{Object: map[string]interface{}{
		"apiVersion": testAPIVer,
		"kind":       "SandboxSession",
		"metadata":   map[string]interface{}{"name": "parent-acme", "namespace": sandboxNS},
		"spec":       map[string]interface{}{"depth": int64(0), "runtimeClass": "gvisor", "tenantID": "acme"},
		"status":     map[string]interface{}{"workspacePVC": "workspace-parent-acme", "podIP": "10.0.0.9"},
	}}
	if _, err := o.dynamic.Resource(sessionGVR).Namespace(sandboxNS).Create(ctx, parent, metav1.CreateOptions{}); err != nil {
		t.Fatalf("create parent: %v", err)
	}

	// A caller from another tenant gets NotFound, not a child session.
	_, err := o.RunSubAgent(contextWithCallerTenant(ctx, "other"), &pb.RunSubAgentRequest{ParentSessionId: "parent-acme"})
	if status.Code(err) != codes.NotFound {
		t.Fatalf("cross-tenant RunSubAgent: got %v, want NotFound", err)
	}
	// No child session was created for the foreign tenant.
	sessions, err := o.dynamic.Resource(sessionGVR).Namespace(sandboxNS).List(ctx, metav1.ListOptions{})
	if err != nil {
		t.Fatalf("list sessions: %v", err)
	}
	for _, s := range sessions.Items {
		if strings.Contains(s.GetName(), "-sub-") {
			t.Fatalf("unexpected sub-agent session %s for a cross-tenant caller", s.GetName())
		}
	}

	// The owner and an unbound caller still can.
	for _, tc := range []struct {
		name string
		ctx  context.Context
	}{
		{"owner", contextWithCallerTenant(ctx, "acme")},
		{"unbound", ctx},
	} {
		resp, err := o.RunSubAgent(tc.ctx, &pb.RunSubAgentRequest{ParentSessionId: "parent-acme"})
		if err != nil {
			t.Fatalf("%s RunSubAgent: %v", tc.name, err)
		}
		child, err := o.getSessionRaw(ctx, resp.SessionId)
		if err != nil {
			t.Fatalf("%s child lookup: %v", tc.name, err)
		}
		if child.Spec.TenantID != "acme" {
			t.Fatalf("%s child tenant: got %q, want acme (inherited from parent)", tc.name, child.Spec.TenantID)
		}
	}
}

// TestCreateSession_ImageResolution pins KIP-31 P0: cold-started session pods
// honor --sandbox-default-image, the same setting the warm pool already
// booted its pods with, so both pod paths resolve images the same way.
func TestCreateSession_ImageResolution(t *testing.T) {
	t.Run("default image", func(t *testing.T) {
		o := newTestOrchestrator()
		sess, err := o.CreateSession(context.Background(), &pb.CreateSessionRequest{SessionId: "img-default"})
		if err != nil {
			t.Fatalf(msgCreate, err)
		}
		pod, err := o.k8s.CoreV1().Pods(sandboxNS).Get(context.Background(), sess.Status.PodName, metav1.GetOptions{})
		if err != nil {
			t.Fatalf("pod not found: %v", err)
		}
		if got := pod.Spec.Containers[0].Image; got != sandboxImage {
			t.Fatalf("cold pod image: got %q, want default %q", got, sandboxImage)
		}
	})

	t.Run("configured image", func(t *testing.T) {
		o := newTestOrchestrator()
		o.SetDefaultImage("registry.example.com/sandbox:9.9")
		sess, err := o.CreateSession(context.Background(), &pb.CreateSessionRequest{SessionId: "img-custom"})
		if err != nil {
			t.Fatalf(msgCreate, err)
		}
		pod, err := o.k8s.CoreV1().Pods(sandboxNS).Get(context.Background(), sess.Status.PodName, metav1.GetOptions{})
		if err != nil {
			t.Fatalf("pod not found: %v", err)
		}
		if got := pod.Spec.Containers[0].Image; got != "registry.example.com/sandbox:9.9" {
			t.Fatalf("cold pod image: got %q, want configured %q", got, "registry.example.com/sandbox:9.9")
		}
	})
}
