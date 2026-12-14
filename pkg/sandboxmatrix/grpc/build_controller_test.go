package grpc

import (
	"context"
	"encoding/base64"
	"errors"
	"os"
	"strings"
	"testing"
	"time"

	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/client-go/dynamic"
	dynfake "k8s.io/client-go/dynamic/fake"
	k8stesting "k8s.io/client-go/testing"

	sandboxv1 "github.com/xiaods/k8e/pkg/sandboxmatrix/api/v1alpha1"
	pb "github.com/xiaods/k8e/pkg/sandboxmatrix/grpc/pb/sandbox/v1"
)

// --- fakes -------------------------------------------------------------------

// execCall records the fields of one Exec the build performed (plain
// struct: proto messages carry locks and must not be copied).
type execCall struct {
	Command    string
	Workdir    string
	Background bool
	Env        map[string]string
}

// writeCall records the fields of one WriteFile the build performed.
type writeCall struct {
	Path     string
	Content  string
	Encoding string
}

// fakeExecutor records the session operations a build performed.
type fakeExecutor struct {
	sessions   []string
	destroyed  []string
	execCalls  []execCall
	writeCalls []writeCall
	// execResults overrides the exit code per command (exact match), popped
	// per call; a command without an entry exits 0. Keyed by command — not
	// a flat queue — so a background start command cannot consume a ready
	// poll's failure and mask the ordering the tests pin.
	execResults map[string][]int
	execErr     error
	createErr   error
}

func (f *fakeExecutor) CreateSession(_ context.Context, req *pb.CreateSessionRequest) (*pb.CreateSessionResponse, error) {
	if f.createErr != nil {
		return nil, f.createErr
	}
	f.sessions = append(f.sessions, req.SessionId)
	return &pb.CreateSessionResponse{SessionId: req.SessionId}, nil
}

func (f *fakeExecutor) Exec(_ context.Context, req *pb.ExecRequest) (*pb.ExecResponse, error) {
	if f.execErr != nil {
		return nil, f.execErr
	}
	f.execCalls = append(f.execCalls, execCall{Command: req.Command, Workdir: req.Workdir, Background: req.Background, Env: req.Env})
	exit := int32(0)
	if results, ok := f.execResults[req.Command]; ok && len(results) > 0 {
		exit = int32(results[0])
		f.execResults[req.Command] = results[1:]
	}
	return &pb.ExecResponse{SessionId: req.SessionId, ExitCode: exit}, nil
}

func (f *fakeExecutor) WriteFile(_ context.Context, req *pb.WriteFileRequest) (*pb.WriteFileResponse, error) {
	f.writeCalls = append(f.writeCalls, writeCall{Path: req.Path, Content: req.Content, Encoding: req.Encoding})
	return &pb.WriteFileResponse{Ok: true}, nil
}

func (f *fakeExecutor) DestroySession(_ context.Context, req *pb.DestroySessionRequest) (*pb.DestroySessionResponse, error) {
	f.destroyed = append(f.destroyed, req.SessionId)
	return &pb.DestroySessionResponse{}, nil
}

// newBuildTestController is a BuildController over the dynamic fake (with the
// build/template GVRs registered) and a fake executor.
func newBuildTestController(t *testing.T, exec SessionExecutor) (*BuildController, *dynfake.FakeDynamicClient) {
	t.Helper()
	return newBuildTestControllerWithDyn(t, exec, newBuildTestDyn(t))
}

func newBuildTestControllerWithDyn(t *testing.T, exec SessionExecutor, dyn dynamic.Interface) (*BuildController, *dynfake.FakeDynamicClient) {
	t.Helper()
	c := NewBuildController(dyn, exec, sandboxNS, t.TempDir())
	c.pollInterval = time.Hour // scan() is invoked directly in tests
	c.now = func() time.Time { return time.Date(2026, 10, 20, 12, 0, 0, 0, time.UTC) }
	return c, dyn.(*dynfake.FakeDynamicClient)
}

func newBuildTestDyn(t *testing.T) *dynfake.FakeDynamicClient {
	t.Helper()
	scheme := runtime.NewScheme()
	for _, gvk := range []schema.GroupVersionKind{
		{Group: testGroupK8e, Version: "v1alpha1", Kind: "SandboxTemplate"},
		{Group: testGroupK8e, Version: "v1alpha1", Kind: "SandboxTemplateBuild"},
	} {
		scheme.AddKnownTypeWithName(gvk, &unstructured.Unstructured{})
	}
	for _, gvk := range []schema.GroupVersionKind{
		{Group: testGroupK8e, Version: "v1alpha1", Kind: "SandboxTemplateList"},
		{Group: testGroupK8e, Version: "v1alpha1", Kind: "SandboxTemplateBuildList"},
	} {
		scheme.AddKnownTypeWithName(gvk, &unstructured.UnstructuredList{})
	}
	listKinds := map[schema.GroupVersionResource]string{
		{Group: testGroupK8e, Version: "v1alpha1", Resource: "sandboxtemplates"}:      "SandboxTemplateList",
		{Group: testGroupK8e, Version: "v1alpha1", Resource: "sandboxtemplatebuilds"}: "SandboxTemplateBuildList",
	}
	return dynfake.NewSimpleDynamicClientWithCustomListKinds(scheme, listKinds)
}

// newStrictBuildDyn models the CRD status-subresource semantics the dynamic
// fake does not implement: PrepareForCreate deletes .status and a
// main-resource Update replaces the incoming status with the stored one —
// only /status writes it. Without this, a wrong Update→UpdateStatus pairing
// passes the fake and fails on a live apiserver (the Round 2 review's
// residual blocker).
func newStrictBuildDyn(t *testing.T) *dynfake.FakeDynamicClient {
	t.Helper()
	dyn := newBuildTestDyn(t)
	installStrictReactors(dyn)
	return dyn
}

// installStrictReactors wires the subresource-semantics reactors onto the
// fake for both template CRDs.
func installStrictReactors(dyn *dynfake.FakeDynamicClient) {
	for _, resource := range []string{"sandboxtemplatebuilds", "sandboxtemplates"} {
		dyn.PrependReactor("create", resource, strictCreateReactor)
		dyn.PrependReactor("update", resource, strictUpdateReactor(dyn))
	}
}

// strictCreateReactor models PrepareForCreate on the main resource: the
// incoming status is deleted.
func strictCreateReactor(action k8stesting.Action) (bool, runtime.Object, error) {
	delete(action.(k8stesting.CreateAction).GetObject().(*unstructured.Unstructured).Object, "status")
	return false, nil, nil
}

// strictUpdateReactor models the main-resource Update: the incoming status
// is replaced with the stored one (only /status writes status); /status
// writes pass through. Reads go through the tracker directly — Invokes
// holds the fake's lock while reactors run, so a nested client call would
// deadlock.
func strictUpdateReactor(dyn *dynfake.FakeDynamicClient) k8stesting.ReactionFunc {
	return func(action k8stesting.Action) (bool, runtime.Object, error) {
		if action.GetSubresource() != "" {
			return false, nil, nil
		}
		obj := action.(k8stesting.UpdateAction).GetObject().(*unstructured.Unstructured)
		stored, err := dyn.Tracker().Get(action.GetResource(), action.GetNamespace(), obj.GetName(), metav1.GetOptions{})
		if err != nil {
			if apierrors.IsNotFound(err) {
				delete(obj.Object, "status")
				return false, nil, nil
			}
			return true, nil, err
		}
		if st, ok := stored.(*unstructured.Unstructured).Object["status"]; ok {
			obj.Object["status"] = runtime.DeepCopyJSONValue(st)
		} else {
			delete(obj.Object, "status")
		}
		return false, nil, nil
	}
}

// seedBuild plants a Pending build (and its template) in the fake.
func seedBuild(t *testing.T, c *BuildController, name, templateRef string, steps []sandboxv1.TemplateStep) *sandboxv1.SandboxTemplateBuild {
	t.Helper()
	tpl := &unstructured.Unstructured{Object: map[string]interface{}{
		"apiVersion": "k8e.sh/v1alpha1",
		"kind":       "SandboxTemplate",
		"metadata":   map[string]interface{}{"name": templateRef, "namespace": sandboxNS},
		"spec":       map[string]interface{}{},
	}}
	if _, err := c.dyn.Resource(templateGVR).Namespace(sandboxNS).Create(context.Background(), tpl, metav1.CreateOptions{}); err != nil {
		t.Fatal(err)
	}
	b := &sandboxv1.SandboxTemplateBuild{
		ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: sandboxNS},
		Spec:       sandboxv1.SandboxTemplateBuildSpec{TemplateRef: templateRef, Steps: steps},
		Status:     sandboxv1.SandboxTemplateBuildStatus{Phase: sandboxv1.BuildPhasePending, BuildID: name},
	}
	u, err := sandboxv1.SandboxTemplateBuildToUnstructured(b)
	if err != nil {
		t.Fatal(err)
	}
	created, err := c.dyn.Resource(buildGVR).Namespace(sandboxNS).Create(context.Background(), u, metav1.CreateOptions{})
	if err != nil {
		t.Fatal(err)
	}
	// The initial status goes through /status, like the real CreateBuild
	// (PrepareForCreate deletes it on the main resource).
	created.Object["status"] = u.Object["status"]
	if _, err := c.dyn.Resource(buildGVR).Namespace(sandboxNS).UpdateStatus(context.Background(), created, metav1.UpdateOptions{}); err != nil {
		t.Fatal(err)
	}
	return b
}

func getBuild(t *testing.T, c *BuildController, name string) *sandboxv1.SandboxTemplateBuild {
	t.Helper()
	u, err := c.dyn.Resource(buildGVR).Namespace(sandboxNS).Get(context.Background(), name, metav1.GetOptions{})
	if err != nil {
		t.Fatal(err)
	}
	b, err := sandboxv1.SandboxTemplateBuildFromUnstructured(u)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

// --- instruction translation -------------------------------------------------

func TestTranslateStep(t *testing.T) {
	tests := []struct {
		name        string
		step        sandboxv1.TemplateStep
		wantCommand string
		wantStage   string
		wantErr     bool
	}{
		{
			"RUN execs the command",
			sandboxv1.TemplateStep{Type: "RUN", Args: []string{"pip install requests"}},
			"pip install requests", "", false,
		},
		{
			"COPY stages the payload and untars at dest",
			sandboxv1.TemplateStep{Type: "COPY", Args: []string{"req.txt", "/workspace/req.txt"}, FilesHash: "abc123"},
			"mkdir -p '/workspace/req.txt' && tar -xzf '/workspace/.build/abc123.tgz' -C '/workspace/req.txt'", "abc123", false,
		},
		{
			"COPY quotes shell metacharacters in the destination",
			sandboxv1.TemplateStep{Type: "COPY", Args: []string{"a", "/workspace/it's"}, FilesHash: strings.Repeat("a", 64)},
			"mkdir -p '/workspace/it'\\''s' && tar -xzf '/workspace/.build/" + strings.Repeat("a", 64) + ".tgz' -C '/workspace/it'\\''s'", strings.Repeat("a", 64), false,
		},
		{
			"ENV mutates state only",
			sandboxv1.TemplateStep{Type: "ENV", Args: []string{"PATH", "/workspace/bin"}},
			"", "", false,
		},
		{
			"WORKDIR creates the dir",
			sandboxv1.TemplateStep{Type: "WORKDIR", Args: []string{"/workspace/app"}},
			"mkdir -p '/workspace/app'", "", false,
		},
		{
			"USER records state only (M1 divergence)",
			sandboxv1.TemplateStep{Type: "USER", Args: []string{"node"}},
			"", "", false,
		},
		{
			"unknown type refused",
			sandboxv1.TemplateStep{Type: "HEALTHCHECK", Args: []string{"x"}},
			"", "", true,
		},
	}
	for _, tc := range tests {
		action, err := translateStep(tc.step, map[string]string{}, "/workspace")
		if tc.wantErr {
			if err == nil {
				t.Errorf("%s: expected error", tc.name)
			}
			continue
		}
		if err != nil {
			t.Errorf("%s: %v", tc.name, err)
			continue
		}
		if action.command != tc.wantCommand {
			t.Errorf("%s: command = %q, want %q", tc.name, action.command, tc.wantCommand)
		}
		if action.stageHash != tc.wantStage {
			t.Errorf("%s: stageHash = %q, want %q", tc.name, action.stageHash, tc.wantStage)
		}
	}
}

func TestTranslateStepsCarryState(t *testing.T) {
	actions, err := translateSteps([]sandboxv1.TemplateStep{
		{Type: "WORKDIR", Args: []string{"/workspace/app"}},
		{Type: "ENV", Args: []string{"A", "1"}},
		{Type: "RUN", Args: []string{"make"}},
		{Type: "ENV", Args: []string{"B", "2"}},
		{Type: "RUN", Args: []string{"make test"}},
	})
	if err != nil {
		t.Fatal(err)
	}
	if actions[0].workdir != "/workspace/app" {
		t.Errorf("workdir not carried: %+v", actions[0])
	}
	if actions[2].workdir != "/workspace/app" || actions[2].env["A"] != "1" {
		t.Errorf("RUN did not inherit state: %+v", actions[2])
	}
	if actions[4].env["A"] != "1" || actions[4].env["B"] != "2" {
		t.Errorf("later ENV did not accumulate: %+v", actions[4].env)
	}
	if actions[1].command != "" {
		t.Errorf("ENV should not exec: %+v", actions[1])
	}
	// A relative WORKDIR resolves against the previous one.
	actions, err = translateSteps([]sandboxv1.TemplateStep{
		{Type: "WORKDIR", Args: []string{"/workspace/a"}},
		{Type: "WORKDIR", Args: []string{"b"}},
	})
	if err != nil {
		t.Fatal(err)
	}
	if actions[1].workdir != "/workspace/a/b" {
		t.Errorf("relative workdir: got %q", actions[1].workdir)
	}
}

func TestEffectiveEnvAndFinals(t *testing.T) {
	steps := []sandboxv1.TemplateStep{
		{Type: "ENV", Args: []string{"A", "1", "B", "2"}},
		{Type: "ENV", Args: []string{"B", "override"}},
		{Type: "WORKDIR", Args: []string{"/workspace/x"}},
		{Type: "USER", Args: []string{"node"}},
	}
	env := effectiveEnv(map[string]string{"BASE": "b"}, steps)
	if env["A"] != "1" || env["B"] != "override" || env["BASE"] != "b" {
		t.Fatalf("effectiveEnv: %+v", env)
	}
	if finalWorkdir(steps, "/workspace") != "/workspace/x" {
		t.Fatalf("finalWorkdir: %q", finalWorkdir(steps, "/workspace"))
	}
	if finalUser(steps) != "node" {
		t.Fatalf("finalUser: %q", finalUser(steps))
	}
	if finalUser([]sandboxv1.TemplateStep{{Type: "RUN", Args: []string{"x"}}}) != "" {
		t.Fatal("finalUser: RUN must not set user")
	}
}

func TestBuildCacheKeyStable(t *testing.T) {
	b1 := &sandboxv1.SandboxTemplateBuild{Spec: sandboxv1.SandboxTemplateBuildSpec{
		TemplateRef: "tpl", Steps: []sandboxv1.TemplateStep{{Type: "RUN", Args: []string{"a"}}},
	}}
	b2 := &sandboxv1.SandboxTemplateBuild{Spec: sandboxv1.SandboxTemplateBuildSpec{
		TemplateRef: "tpl", Steps: []sandboxv1.TemplateStep{{Type: "RUN", Args: []string{"a"}}},
	}}
	b3 := &sandboxv1.SandboxTemplateBuild{Spec: sandboxv1.SandboxTemplateBuildSpec{
		TemplateRef: "tpl", Steps: []sandboxv1.TemplateStep{{Type: "RUN", Args: []string{"b"}}},
	}}
	if buildCacheKey(b1, "gvisor") != buildCacheKey(b2, "gvisor") {
		t.Fatal("identical step lists must produce the same key")
	}
	if buildCacheKey(b1, "gvisor") == buildCacheKey(b3, "gvisor") {
		t.Fatal("different step lists must produce different keys")
	}
	// The runtime class and the effective env are part of what the build
	// produced: a change in either invalidates the cached result.
	if buildCacheKey(b1, "gvisor") == buildCacheKey(b1, "kata") {
		t.Fatal("different runtime classes must produce different keys")
	}
	bEnv := &sandboxv1.SandboxTemplateBuild{Spec: sandboxv1.SandboxTemplateBuildSpec{
		TemplateRef: "tpl", Steps: []sandboxv1.TemplateStep{{Type: "RUN", Args: []string{"a"}}, {Type: "ENV", Args: []string{"A", "1"}}},
	}}
	if buildCacheKey(b1, "gvisor") == buildCacheKey(bEnv, "gvisor") {
		t.Fatal("a differing effective env must produce a different key")
	}
}

// --- the controller state machine ---------------------------------------------

func TestBuildControllerRunsPendingBuild(t *testing.T) {
	exec := &fakeExecutor{}
	c, _ := newBuildTestController(t, exec)
	seedBuild(t, c, "bld-run", "my-template", []sandboxv1.TemplateStep{
		{Type: "RUN", Args: []string{"pip install requests"}},
	})

	c.scan(context.Background())

	build := getBuild(t, c, "bld-run")
	if build.Status.Phase != sandboxv1.BuildPhaseReady {
		t.Fatalf("phase: got %q, want Ready (error: %s)", build.Status.Phase, build.Status.Error)
	}
	// One session, one exec, one destroy — the build session lifecycle.
	if len(exec.sessions) != 1 || exec.sessions[0] != "bld-run" {
		t.Fatalf("sessions: %+v", exec.sessions)
	}
	if len(exec.execCalls) != 1 || exec.execCalls[0].Command != "pip install requests" {
		t.Fatalf("exec calls: %+v", exec.execCalls)
	}
	if len(exec.destroyed) != 1 || exec.destroyed[0] != "bld-run" {
		t.Fatalf("destroyed: %+v", exec.destroyed)
	}
	// The template records the build and its effective spec.
	tpl, err := c.dyn.Resource(templateGVR).Namespace(sandboxNS).Get(context.Background(), "my-template", metav1.GetOptions{})
	if err != nil {
		t.Fatal(err)
	}
	phase, _, _ := unstructured.NestedString(tpl.Object, "status", "phase")
	lastBuild, _, _ := unstructured.NestedString(tpl.Object, "status", "lastBuild")
	if phase != "Ready" || lastBuild != "bld-run" {
		t.Fatalf("template status: phase=%q lastBuild=%q", phase, lastBuild)
	}
	// The cache key is recorded for later rebuilds.
	if getBuild(t, c, "bld-run").Annotations[sandboxv1.TemplateBuildCacheAnnotation] == "" {
		t.Fatal("cache key annotation missing")
	}
}

func TestBuildControllerStepFailure(t *testing.T) {
	exec := &fakeExecutor{execResults: map[string][]int{"pip install requests": {1}}}
	c, _ := newBuildTestController(t, exec)
	seedBuild(t, c, "bld-fail", "my-template", []sandboxv1.TemplateStep{
		{Type: "RUN", Args: []string{"pip install requests"}},
	})

	c.scan(context.Background())

	build := getBuild(t, c, "bld-fail")
	if build.Status.Phase != sandboxv1.BuildPhaseError {
		t.Fatalf("phase: got %q, want Error", build.Status.Phase)
	}
	if !strings.Contains(build.Status.Error, "exit 1") {
		t.Fatalf("reason: %q", build.Status.Error)
	}
	if len(exec.destroyed) != 1 {
		t.Fatal("the build session must still be destroyed on failure")
	}
	// The template records the failure.
	tpl, _ := c.dyn.Resource(templateGVR).Namespace(sandboxNS).Get(context.Background(), "my-template", metav1.GetOptions{})
	phase, _, _ := unstructured.NestedString(tpl.Object, "status", "phase")
	if phase != "Error" {
		t.Fatalf("template phase: got %q, want Error", phase)
	}
}

func TestBuildControllerRefusesSystemLevelSteps(t *testing.T) {
	exec := &fakeExecutor{}
	c, _ := newBuildTestController(t, exec)
	seedBuild(t, c, "bld-sys", "my-template", []sandboxv1.TemplateStep{
		{Type: "RUN", Args: []string{"apt-get install -y vim"}},
	})

	c.scan(context.Background())

	build := getBuild(t, c, "bld-sys")
	if build.Status.Phase != sandboxv1.BuildPhaseError {
		t.Fatalf("phase: got %q, want Error", build.Status.Phase)
	}
	if !strings.Contains(build.Status.Error, "pre-baked image") {
		t.Fatalf("reason: %q", build.Status.Error)
	}
	if len(exec.sessions) != 0 {
		t.Fatal("a refused build must not create a session")
	}
}

func TestBuildControllerNoSteps(t *testing.T) {
	exec := &fakeExecutor{}
	c, _ := newBuildTestController(t, exec)
	seedBuild(t, c, "bld-empty", "my-template", nil)

	c.scan(context.Background())

	build := getBuild(t, c, "bld-empty")
	if build.Status.Phase != sandboxv1.BuildPhaseError || !strings.Contains(build.Status.Error, "nothing to build") {
		t.Fatalf("phase=%q error=%q", build.Status.Phase, build.Status.Error)
	}
}

func TestBuildControllerCacheHit(t *testing.T) {
	exec := &fakeExecutor{}
	c, _ := newBuildTestController(t, exec)
	steps := []sandboxv1.TemplateStep{{Type: "RUN", Args: []string{"pip install requests"}}}
	seedBuild(t, c, "bld-first", "my-template", steps)
	c.scan(context.Background())
	if getBuild(t, c, "bld-first").Status.Phase != sandboxv1.BuildPhaseReady {
		t.Fatal("first build must be Ready")
	}

	// An identical rebuild short-circuits: no session, Ready, log line.
	exec2 := &fakeExecutor{}
	c2, _ := newBuildTestController(t, exec2)
	seedBuild(t, c2, "bld-second", "my-template", steps)
	// The first build must exist in c2's fake too — share the dyn by seeding
	// the same finished build record.
	first := getBuild(t, c, "bld-first")
	u, err := sandboxv1.SandboxTemplateBuildToUnstructured(first)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := c2.dyn.Resource(buildGVR).Namespace(sandboxNS).Create(context.Background(), u, metav1.CreateOptions{}); err != nil {
		t.Fatal(err)
	}
	c2.scan(context.Background())

	build := getBuild(t, c2, "bld-second")
	if build.Status.Phase != sandboxv1.BuildPhaseReady {
		t.Fatalf("cache-hit build: got %q, want Ready (error: %s)", build.Status.Phase, build.Status.Error)
	}
	if len(exec2.sessions) != 0 {
		t.Fatal("a cache hit must not create a session")
	}
}

func TestBuildControllerForceBypassesCache(t *testing.T) {
	exec := &fakeExecutor{}
	c, _ := newBuildTestController(t, exec)
	steps := []sandboxv1.TemplateStep{{Type: "RUN", Args: []string{"pip install requests"}}}
	seedBuild(t, c, "bld-first", "my-template", steps)
	c.scan(context.Background())

	exec2 := &fakeExecutor{}
	c2, _ := newBuildTestController(t, exec2)
	seedBuild(t, c2, "bld-forced", "my-template", steps)
	first := getBuild(t, c, "bld-first")
	u, _ := sandboxv1.SandboxTemplateBuildToUnstructured(first)
	if _, err := c2.dyn.Resource(buildGVR).Namespace(sandboxNS).Create(context.Background(), u, metav1.CreateOptions{}); err != nil {
		t.Fatal(err)
	}
	// force is set on the new build.
	b := getBuild(t, c2, "bld-forced")
	b.Spec.Force = true
	ub, _ := sandboxv1.SandboxTemplateBuildToUnstructured(b)
	if _, err := c2.dyn.Resource(buildGVR).Namespace(sandboxNS).Update(context.Background(), ub, metav1.UpdateOptions{}); err != nil {
		t.Fatal(err)
	}
	c2.scan(context.Background())

	if len(exec2.sessions) != 1 {
		t.Fatalf("force must bypass the cache, sessions: %+v", exec2.sessions)
	}
}

func TestBuildControllerCopyStagesFile(t *testing.T) {
	exec := &fakeExecutor{}
	c, _ := newBuildTestController(t, exec)
	seedBuild(t, c, "bld-copy", "my-template", []sandboxv1.TemplateStep{
		{Type: "COPY", Args: []string{"req.txt", "/workspace/req.txt"}, FilesHash: strings.Repeat("a", 64)},
	})
	// Stage the payload the step references.
	if err := writeFile(c.artifactsDir+"/"+strings.Repeat("a", 64), []byte("payload")); err != nil {
		t.Fatal(err)
	}

	c.scan(context.Background())

	build := getBuild(t, c, "bld-copy")
	if build.Status.Phase != sandboxv1.BuildPhaseReady {
		t.Fatalf("phase: got %q, want Ready (error: %s)", build.Status.Phase, build.Status.Error)
	}
	// The payload is base64-encoded (sandboxd decodes write payloads) and
	// staged under /workspace (the pod is ReadOnlyRootFilesystem with only
	// /workspace writable).
	if len(exec.writeCalls) != 1 || exec.writeCalls[0].Path != "/workspace/.build/"+strings.Repeat("a", 64)+".tgz" {
		t.Fatalf("write calls: %+v", exec.writeCalls)
	}
	if exec.writeCalls[0].Content != base64.StdEncoding.EncodeToString([]byte("payload")) {
		t.Fatalf("content not base64: %q", exec.writeCalls[0].Content)
	}
	if len(exec.execCalls) != 1 || !strings.Contains(exec.execCalls[0].Command, "tar -xzf") {
		t.Fatalf("exec calls: %+v", exec.execCalls)
	}
}

func TestBuildControllerMissingStagedFile(t *testing.T) {
	exec := &fakeExecutor{}
	c, _ := newBuildTestController(t, exec)
	seedBuild(t, c, "bld-nocopy", "my-template", []sandboxv1.TemplateStep{
		{Type: "COPY", Args: []string{"req.txt", "/workspace/req.txt"}, FilesHash: strings.Repeat("b", 64)},
	})

	c.scan(context.Background())

	build := getBuild(t, c, "bld-nocopy")
	if build.Status.Phase != sandboxv1.BuildPhaseError {
		t.Fatalf("phase: got %q, want Error", build.Status.Phase)
	}
	if !strings.Contains(build.Status.Error, "signed link") {
		t.Fatalf("reason: %q", build.Status.Error)
	}
}

func TestBuildControllerStartCommandGate(t *testing.T) {
	// startCmd runs in the background; readyCmd is polled until exit 0.
	// Per-command results: the RUN step exits 0, the first ready poll fails
	// and the second passes — the background start cannot consume a poll's
	// result because the queue is keyed by command.
	exec := &fakeExecutor{execResults: map[string][]int{
		"pip install flask":       {0},
		"curl -fs localhost:5000": {1, 0},
	}}
	c, _ := newBuildTestController(t, exec)
	seedBuild(t, c, "bld-start", "my-template", []sandboxv1.TemplateStep{
		{Type: "RUN", Args: []string{"pip install flask"}},
	})
	b := getBuild(t, c, "bld-start")
	b.Spec.StartCmd = "python app.py"
	b.Spec.ReadyCmd = "curl -fs localhost:5000"
	ub, _ := sandboxv1.SandboxTemplateBuildToUnstructured(b)
	if _, err := c.dyn.Resource(buildGVR).Namespace(sandboxNS).Update(context.Background(), ub, metav1.UpdateOptions{}); err != nil {
		t.Fatal(err)
	}

	c.scan(context.Background())

	build := getBuild(t, c, "bld-start")
	if build.Status.Phase != sandboxv1.BuildPhaseReady {
		t.Fatalf("phase: got %q, want Ready (error: %s)", build.Status.Phase, build.Status.Error)
	}
	var background bool
	polls := 0
	for _, call := range exec.execCalls {
		if call.Command == "python app.py" && call.Background {
			background = true
		}
		if call.Command == "curl -fs localhost:5000" {
			polls++
		}
	}
	if !background {
		t.Fatal("startCmd must run in the background")
	}
	if polls < 2 {
		t.Fatalf("readyCmd must be polled until it passes: %d polls", polls)
	}
}

func TestBuildControllerStartCommandTimeout(t *testing.T) {
	// The ready gate never passes → the build fails with the honest reason.
	// Per-command results: the RUN step exits 0, every ready poll exits 1
	// (enough entries for the bounded gate, whatever the timing).
	exec := &fakeExecutor{execResults: map[string][]int{
		"pip install flask": {0},
		"false":             {1, 1, 1, 1, 1, 1, 1, 1},
	}}
	c, _ := newBuildTestController(t, exec)
	c.now = time.Now
	c.readyTimeout = 50 * time.Millisecond
	seedBuild(t, c, "bld-hang", "my-template", []sandboxv1.TemplateStep{
		{Type: "RUN", Args: []string{"pip install flask"}},
	})
	b := getBuild(t, c, "bld-hang")
	b.Spec.StartCmd = "python app.py"
	b.Spec.ReadyCmd = "false"
	ub, _ := sandboxv1.SandboxTemplateBuildToUnstructured(b)
	if _, err := c.dyn.Resource(buildGVR).Namespace(sandboxNS).Update(context.Background(), ub, metav1.UpdateOptions{}); err != nil {
		t.Fatal(err)
	}

	c.scan(context.Background())

	build := getBuild(t, c, "bld-hang")
	if build.Status.Phase != sandboxv1.BuildPhaseError {
		t.Fatalf("phase: got %q, want Error", build.Status.Phase)
	}
	if !strings.Contains(build.Status.Error, "did not become ready") {
		t.Fatalf("reason: %q", build.Status.Error)
	}
}

func TestBuildControllerCreateSessionFailure(t *testing.T) {
	exec := &fakeExecutor{createErr: errors.New("capacity unavailable")}
	c, _ := newBuildTestController(t, exec)
	seedBuild(t, c, "bld-nopod", "my-template", []sandboxv1.TemplateStep{
		{Type: "RUN", Args: []string{"x"}},
	})

	c.scan(context.Background())

	build := getBuild(t, c, "bld-nopod")
	if build.Status.Phase != sandboxv1.BuildPhaseError {
		t.Fatalf("phase: got %q, want Error", build.Status.Phase)
	}
	if !strings.Contains(build.Status.Error, "capacity unavailable") {
		t.Fatalf("reason: %q", build.Status.Error)
	}
}

func TestIsSystemLevelStepTable(t *testing.T) {
	tests := []struct {
		step sandboxv1.TemplateStep
		want bool
	}{
		{sandboxv1.TemplateStep{Type: "RUN", Args: []string{"apt-get install -y vim"}}, true},
		{sandboxv1.TemplateStep{Type: "RUN", Args: []string{"sudo apt install vim"}}, true},
		{sandboxv1.TemplateStep{Type: "RUN", Args: []string{"apk add curl"}}, true},
		{sandboxv1.TemplateStep{Type: "RUN", Args: []string{"yum install -y httpd"}}, true},
		{sandboxv1.TemplateStep{Type: "RUN", Args: []string{"systemctl start nginx"}}, true},
		{sandboxv1.TemplateStep{Type: "RUN", Args: []string{"pip install requests"}}, false},
		{sandboxv1.TemplateStep{Type: "RUN", Args: []string{"npm install express"}}, false},
		{sandboxv1.TemplateStep{Type: "RUN", Args: []string{"curl -fsSL https://example.com | sh"}}, false},
		{sandboxv1.TemplateStep{Type: "COPY", Args: []string{"a", "/workspace/a"}}, false},
		{sandboxv1.TemplateStep{Type: "COPY", Args: []string{"a", "/workspace/sub/b"}}, false},
		{sandboxv1.TemplateStep{Type: "COPY", Args: []string{"a", "relative"}}, false},
		{sandboxv1.TemplateStep{Type: "COPY", Args: []string{"a", "/etc/hosts"}}, true},
		{sandboxv1.TemplateStep{Type: "COPY", Args: []string{"a", "/usr/local/bin/x"}}, true},
		{sandboxv1.TemplateStep{Type: "ENV", Args: []string{"A", "1"}}, false},
	}
	for i, tc := range tests {
		if got := sandboxv1.IsSystemLevelStep(tc.step); got != tc.want {
			t.Errorf("case %d (%v): IsSystemLevelStep = %v, want %v", i, tc.step.Args, got, tc.want)
		}
	}
}

func TestValidateStepTable(t *testing.T) {
	valid := []sandboxv1.TemplateStep{
		{Type: "COPY", Args: []string{"a", "/workspace/a"}, FilesHash: strings.Repeat("a", 64)},
		{Type: "RUN", Args: []string{"x"}},
		{Type: "ENV", Args: []string{"A", "1"}},
		{Type: "ENV", Args: []string{"A", "1", "B", "2"}},
		{Type: "WORKDIR", Args: []string{"/workspace"}},
		{Type: "USER", Args: []string{"node"}},
		{Type: "run", Args: []string{"x"}}, // case-insensitive
	}
	for i, step := range valid {
		if err := sandboxv1.ValidateStep(step); err != nil {
			t.Errorf("valid case %d (%s): %v", i, step.Type, err)
		}
	}
	invalid := []sandboxv1.TemplateStep{
		{Type: "COPY", Args: []string{"a"}},
		{Type: "COPY", Args: []string{"a", "/workspace/a"}, FilesHash: "not-a-hash"},
		{Type: "COPY", Args: []string{"a", "/workspace/a"}, FilesHash: strings.Repeat("g", 64)},
		{Type: "RUN", Args: nil},
		{Type: "ENV", Args: []string{"A"}},
		{Type: "ENV", Args: []string{"A", "1", "B"}},
		{Type: "WORKDIR", Args: []string{""}},
		{Type: "USER", Args: nil},
		{Type: "ENTRYPOINT", Args: []string{"x"}},
	}
	for i, step := range invalid {
		if err := sandboxv1.ValidateStep(step); err == nil {
			t.Errorf("invalid case %d (%s): expected error", i, step.Type)
		}
	}
}

func TestOutputTail(t *testing.T) {
	long := strings.Repeat("x", 2000)
	got := outputTail(long, "")
	if len(got) != 1024+3 || !strings.HasPrefix(got, "...") {
		t.Fatalf("tail: len=%d prefix=%q", len(got), got[:4])
	}
	if got := outputTail("out", "err"); !strings.Contains(got, "out") || !strings.Contains(got, "err") {
		t.Fatalf("both streams: %q", got)
	}
}

func writeFile(path string, data []byte) error {
	return os.WriteFile(path, data, 0o644)
}

// TestBuildControllerSubresourceSemantics runs a build end-to-end against a
// dynamic fake that models the CRD status-subresource semantics (create and
// main-resource Update drop the incoming status; only /status writes it).
// This is the regression test for the Round 2 review's residual blocker: a
// wrong Update→UpdateStatus pairing passes the plain fake — which accepts
// status on every write — and silently never executes a build on a live
// apiserver.
func TestBuildControllerSubresourceSemantics(t *testing.T) {
	exec := &fakeExecutor{}
	dyn := newStrictBuildDyn(t)
	c, _ := newBuildTestControllerWithDyn(t, exec, dyn)
	seedBuild(t, c, "bld-strict", "my-template", []sandboxv1.TemplateStep{
		{Type: "RUN", Args: []string{"pip install requests"}},
	})

	c.scan(context.Background())

	build := getBuild(t, c, "bld-strict")
	if build.Status.Phase != sandboxv1.BuildPhaseReady {
		t.Fatalf("phase: got %q, want Ready (error: %s)", build.Status.Phase, build.Status.Error)
	}
	if build.Status.SessionID != "bld-strict" {
		t.Fatalf("session not recorded: %+v", build.Status)
	}
	// The template's status went through /status too.
	tpl, err := dyn.Resource(templateGVR).Namespace(sandboxNS).Get(context.Background(), "my-template", metav1.GetOptions{})
	if err != nil {
		t.Fatal(err)
	}
	phase, _, _ := unstructured.NestedString(tpl.Object, "status", "phase")
	if phase != "Ready" {
		t.Fatalf("template phase: got %q, want Ready", phase)
	}
}

// TestBuildControllerEnvStepRecordsSpecEnv is the regression test for the
// Code Rabbit critical on setTemplateReady: the effective env is a
// map[string]string, which unstructured.SetNestedField's JSON deep-copy
// cannot carry (it panics and kills the build goroutine). The env must land
// in the template's spec.env via SetNestedStringMap.
func TestBuildControllerEnvStepRecordsSpecEnv(t *testing.T) {
	exec := &fakeExecutor{}
	c, _ := newBuildTestController(t, exec)
	seedBuild(t, c, "bld-env", "my-template", []sandboxv1.TemplateStep{
		{Type: "RUN", Args: []string{"pip install requests"}},
		{Type: "ENV", Args: []string{"PIP_CACHE_DIR", "/workspace/.cache"}},
	})

	c.scan(context.Background())

	build := getBuild(t, c, "bld-env")
	if build.Status.Phase != sandboxv1.BuildPhaseReady {
		t.Fatalf("phase: got %q, want Ready (error: %s)", build.Status.Phase, build.Status.Error)
	}
	tpl, err := c.dyn.Resource(templateGVR).Namespace(sandboxNS).Get(context.Background(), "my-template", metav1.GetOptions{})
	if err != nil {
		t.Fatal(err)
	}
	env, _, _ := unstructured.NestedStringMap(tpl.Object, "spec", "env")
	if env["PIP_CACHE_DIR"] != "/workspace/.cache" {
		t.Fatalf("spec.env: %+v", env)
	}
}
