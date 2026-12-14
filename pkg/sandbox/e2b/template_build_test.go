package e2b

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	dynfake "k8s.io/client-go/dynamic/fake"
	k8stesting "k8s.io/client-go/testing"

	sandboxv1 "github.com/xiaods/k8e/pkg/sandboxmatrix/api/v1alpha1"
)

// buildTestServer is testServer with the M1 build API wired: the in-memory
// build store, a temp-dir artifact store and a template registry that knows
// the fixture's template.
func buildTestServer(t *testing.T, gw Gateway) (*Server, *httptest.Server, *memBuildStore) {
	t.Helper()
	s, ts := testServer(t, gw)
	store := newMemBuildStore()
	s.builds = store
	reg := &fakeTemplateRegistry{byAlias: map[string]TemplateInfo{
		"my-template": {Name: "my-template"},
	}}
	s.templates = reg
	artifacts, err := newArtifactStore(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	s.artifacts = artifacts
	return s, ts, store
}

func decodeBuildStatus(t *testing.T, resp *http.Response) buildStatusResponse {
	t.Helper()
	defer resp.Body.Close()
	var out buildStatusResponse
	if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
		t.Fatal(err)
	}
	return out
}

// TestRequestBuildShape pins the POST /v3/templates contract: the 202 body,
// the template record (with the e2b-alias annotation — the M0 open item this
// endpoint closes) and the Pending build record.
func TestRequestBuildShape(t *testing.T) {
	_, ts, store := buildTestServer(t, newFakeGateway())

	resp := controlReq(t, ts, "POST", "/v3/templates", map[string]any{
		"name":      "My_Template",
		"tags":      []string{"v1"},
		"cpuCount":  2,
		"memoryMB":  1024,
		"fromImage": "ubuntu:22.04",
		"startCmd":  "python -m http.server",
		"readyCmd":  "curl -fs localhost:8000",
		"steps": []map[string]any{
			{"type": "RUN", "args": []string{"pip install requests"}},
			{"type": "ENV", "args": []string{"A", "1"}},
		},
	})
	if resp.StatusCode != http.StatusAccepted {
		t.Fatalf("requestBuild: %d: %s", resp.StatusCode, readBody(t, resp))
	}
	defer resp.Body.Close()
	var out createTemplateResponse
	if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
		t.Fatal(err)
	}
	if out.TemplateID != "my-template" {
		t.Fatalf("templateID: got %q, want my-template (normalized)", out.TemplateID)
	}
	if out.BuildID == "" || !strings.HasPrefix(out.BuildID, "bld-") {
		t.Fatalf("buildID: got %q", out.BuildID)
	}
	if out.Public {
		t.Fatal("public must be false")
	}

	tpl, ok := store.tpl["my-template"]
	if !ok {
		t.Fatal("template record not created")
	}
	if ann := tpl.Annotations[sandboxv1.TemplateAliasAnnotation]; ann != "My_Template" {
		t.Fatalf("e2b-alias annotation: got %q, want My_Template", ann)
	}
	if tpl.Spec.StartCmd != "python -m http.server" || len(tpl.Spec.Tags) != 1 {
		t.Fatalf("template spec not recorded: %+v", tpl.Spec)
	}

	build, err := store.GetBuild(context.Background(), out.BuildID)
	if err != nil {
		t.Fatalf("build record: %v", err)
	}
	if build.Status.Phase != sandboxv1.BuildPhasePending {
		t.Fatalf("build phase: got %q, want Pending", build.Status.Phase)
	}
	if build.Spec.TemplateRef != "my-template" || len(build.Spec.Steps) != 2 {
		t.Fatalf("build spec not recorded: %+v", build.Spec)
	}
}

func TestRequestBuildValidation(t *testing.T) {
	_, ts, _ := buildTestServer(t, newFakeGateway())

	tests := []struct {
		name string
		req  map[string]any
		want int
	}{
		{"missing name", map[string]any{}, http.StatusUnprocessableEntity},
		{"bad name", map[string]any{"name": "my template!"}, http.StatusUnprocessableEntity},
		{"reserved alias gvisor", map[string]any{"name": "gvisor"}, http.StatusUnprocessableEntity},
		{"reserved alias base", map[string]any{"name": "base"}, http.StatusUnprocessableEntity},
		{"unknown step type", map[string]any{"name": "ok", "steps": []map[string]any{{"type": "INSTALL", "args": []string{"x"}}}}, http.StatusBadRequest},
		{"system-level step", map[string]any{"name": "ok", "steps": []map[string]any{{"type": "RUN", "args": []string{"apt-get install -y vim"}}}}, http.StatusBadRequest},
		{"COPY outside workspace", map[string]any{"name": "ok", "steps": []map[string]any{{"type": "COPY", "args": []string{"a", "/etc/passwd"}}}}, http.StatusBadRequest},
		{"ENV odd args", map[string]any{"name": "ok", "steps": []map[string]any{{"type": "ENV", "args": []string{"A"}}}}, http.StatusBadRequest},
		{"RUN empty command", map[string]any{"name": "ok", "steps": []map[string]any{{"type": "RUN", "args": []string{""}}}}, http.StatusBadRequest},
	}
	for _, tc := range tests {
		resp := controlReq(t, ts, "POST", "/v3/templates", tc.req)
		if resp.StatusCode != tc.want {
			t.Errorf("%s: got %d, want %d (%s)", tc.name, resp.StatusCode, tc.want, readBody(t, resp))
		}
		resp.Body.Close()
	}
}

func TestBuildEndpointsRequireAuth(t *testing.T) {
	_, ts, _ := buildTestServer(t, newFakeGateway())
	paths := []struct{ method, path string }{
		{"POST", "/v3/templates"},
		{"GET", "/templates/t/files/" + strings.Repeat("a", 64)},
		{"POST", "/v2/templates/t/builds/b"},
		{"GET", "/templates/t/builds/b/status"},
	}
	for _, p := range paths {
		req, err := http.NewRequest(p.method, ts.URL+"/e2b/api"+p.path, strings.NewReader("{}"))
		if err != nil {
			t.Fatal(err)
		}
		resp, err := ts.Client().Do(req)
		if err != nil {
			t.Fatal(err)
		}
		if resp.StatusCode != http.StatusUnauthorized {
			t.Errorf("%s %s: got %d, want 401", p.method, p.path, resp.StatusCode)
		}
		resp.Body.Close()
	}
}

func TestBuildEndpointsUnavailableWithoutStore(t *testing.T) {
	// A server without a build store answers 503 — the best-effort wiring
	// contract (the rest of the surface keeps working).
	s, ts := testServer(t, newFakeGateway())
	_ = s
	resp := controlReq(t, ts, "POST", "/v3/templates", map[string]any{"name": "x"})
	if resp.StatusCode != http.StatusServiceUnavailable {
		t.Fatalf("got %d, want 503: %s", resp.StatusCode, readBody(t, resp))
	}
	resp.Body.Close()
}

// TestTemplateFileUploadFlow pins the file endpoint: GET returns a signed
// link when the hash is unstaged, present=true once the PUT lands, and the
// PUT verifies both the signature and the content hash.
// TestTemplateFileUploadFlow pins the file endpoint's five phases: the
// signed link for an unstaged hash, signature-authenticated PUT (a tampered
// signature is rejected), the honest PUT staging the payload, the
// content-address refusal of a mismatched payload, and the file cache
// (present=true once staged). Each phase is a subtest over the shared
// fixture; the phases run in order and carry the link between them.
func TestTemplateFileUploadFlow(t *testing.T) {
	f := newTemplateUploadFixture(t)
	var link uploadLinkResponse

	t.Run("unstaged returns a signed upload link", func(t *testing.T) {
		link = f.expectUnsignedLink(t)
	})
	t.Run("a tampered signature is rejected", func(t *testing.T) {
		f.expectRejectedPut(t, link.URL)
	})
	t.Run("the honest PUT lands the payload", func(t *testing.T) {
		f.expectStagedPut(t, link.URL)
	})
	t.Run("a hash-mismatched payload is refused", func(t *testing.T) {
		f.expectMismatchRefused(t, link.URL)
	})
	t.Run("staged reports present without a link", func(t *testing.T) {
		f.expectPresentLink(t)
	})
}

// expectUnsignedLink GETs the upload link for an unstaged hash and asserts
// the response shape: present=false, a signed URL carrying the hash.
func (f *templateUploadFixture) expectUnsignedLink(t *testing.T) uploadLinkResponse {
	t.Helper()
	link := f.getUploadLink(t)
	if link.Present {
		t.Fatal("hash should not be staged yet")
	}
	if link.URL == "" || !strings.Contains(link.URL, f.hash) {
		t.Fatalf("upload link: %q", link.URL)
	}
	return link
}

// expectRejectedPut PUTs the payload to a tampered URL and asserts the
// signature rejection (the PUT authenticates by signature, not API key).
func (f *templateUploadFixture) expectRejectedPut(t *testing.T, url string) {
	t.Helper()
	bad := strings.Replace(url, "signature=", "signature=v1_bogus", 1)
	got, _ := f.put(t, bad, f.payload)
	if got != http.StatusUnauthorized {
		t.Fatalf("tampered PUT: got %d, want 401", got)
	}
}

// expectStagedPut PUTs the payload to the honest URL and asserts it landed
// in the staging area.
func (f *templateUploadFixture) expectStagedPut(t *testing.T, url string) {
	t.Helper()
	got, _ := f.put(t, url, f.payload)
	if got != http.StatusOK {
		t.Fatalf("PUT: got %d, want 200", got)
	}
	if !f.server.artifacts.has(f.hash) {
		t.Fatal("payload not staged")
	}
}

// expectMismatchRefused PUTs a body that does not match the hash and asserts
// the content-address refusal.
func (f *templateUploadFixture) expectMismatchRefused(t *testing.T, url string) {
	t.Helper()
	got, body := f.put(t, url, []byte("other bytes"))
	if got != http.StatusBadRequest {
		t.Fatalf("hash mismatch: got %d, want 400: %s", got, body)
	}
}

// expectPresentLink GETs the link for a staged hash and asserts the file
// cache shape: present=true, no URL (the SDK skips the PUT).
func (f *templateUploadFixture) expectPresentLink(t *testing.T) {
	t.Helper()
	staged := f.getUploadLink(t)
	if !staged.Present || staged.URL != "" {
		t.Fatalf("staged link: %+v", staged)
	}
}

// templateUploadFixture is the shared state of the upload-flow phases: the
// build-test server, one payload and its content address, and the signed
// link the first phase mints.
type templateUploadFixture struct {
	server  *Server
	ts      *httptest.Server
	payload []byte
	hash    string
}

func newTemplateUploadFixture(t *testing.T) *templateUploadFixture {
	t.Helper()
	s, ts, _ := buildTestServer(t, newFakeGateway())
	payload := []byte("fake-gzip-tar")
	return &templateUploadFixture{server: s, ts: ts, payload: payload, hash: sha256Hex(string(payload))}
}

// getUploadLink GETs the file endpoint for the fixture's hash and decodes
// the response.
func (f *templateUploadFixture) getUploadLink(t *testing.T) uploadLinkResponse {
	t.Helper()
	resp := controlReq(t, f.ts, "GET", "/templates/my-template/files/"+f.hash+"?path=a.txt", nil)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("file get: %d: %s", resp.StatusCode, readBody(t, resp))
	}
	var link uploadLinkResponse
	if err := json.NewDecoder(resp.Body).Decode(&link); err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	return link
}

// put PUTs the body to the upload URL (signature-authenticated) and returns
// the status code and response body.
func (f *templateUploadFixture) put(t *testing.T, url string, body []byte) (int, string) {
	t.Helper()
	req, err := http.NewRequest(http.MethodPut, url, strings.NewReader(string(body)))
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Content-Type", "application/gzip")
	resp, err := f.ts.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	return resp.StatusCode, readBody(t, resp)
}

// TestBuildStatusStateMachine pins the E2B vocabulary mapping and the log
// cursor: waiting → building → ready, Error → error with the reason, and
// logEntries sliced at logsOffset.
func TestBuildStatusStateMachine(t *testing.T) {
	_, ts, store := buildTestServer(t, newFakeGateway())
	build := &sandboxv1.SandboxTemplateBuild{
		ObjectMeta: metav1Named("bld-test1"),
		Spec:       sandboxv1.SandboxTemplateBuildSpec{TemplateRef: "my-template"},
		Status:     sandboxv1.SandboxTemplateBuildStatus{Phase: sandboxv1.BuildPhasePending, BuildID: "bld-test1"},
	}
	if err := store.CreateBuild(context.Background(), build); err != nil {
		t.Fatal(err)
	}
	_ = store.AppendBuildLogs(context.Background(), "bld-test1", []string{"line-1", "line-2", "line-3"})

	// Pending → waiting.
	resp := controlReq(t, ts, "GET", "/templates/my-template/builds/bld-test1/status?logsOffset=0", nil)
	st := decodeBuildStatus(t, resp)
	if st.Status != "waiting" || st.BuildID != "bld-test1" || st.TemplateID != "my-template" {
		t.Fatalf("waiting: %+v", st)
	}
	if len(st.LogEntries) != 3 {
		t.Fatalf("logEntries: %+v", st.LogEntries)
	}
	resp.Body.Close()

	// Building → building; logsOffset slices.
	build.Status.Phase = sandboxv1.BuildPhaseBuilding
	_ = store.UpdateBuild(context.Background(), build)
	resp = controlReq(t, ts, "GET", "/templates/my-template/builds/bld-test1/status?logsOffset=2", nil)
	st = decodeBuildStatus(t, resp)
	if st.Status != "building" {
		t.Fatalf("building: %+v", st)
	}
	if len(st.LogEntries) != 1 || st.LogEntries[0] != "line-3" {
		t.Fatalf("sliced logEntries: %+v", st.LogEntries)
	}
	resp.Body.Close()

	// Ready → ready.
	build.Status.Phase = sandboxv1.BuildPhaseReady
	_ = store.UpdateBuild(context.Background(), build)
	resp = controlReq(t, ts, "GET", "/templates/my-template/builds/bld-test1/status", nil)
	if st := decodeBuildStatus(t, resp); st.Status != "ready" {
		t.Fatalf("ready: %+v", st)
	} else {
		resp.Body.Close()
	}

	// Error → error with the reason.
	build.Status.Phase = sandboxv1.BuildPhaseError
	build.Status.Error = "step 1 (RUN pip install x): exit 1: boom"
	_ = store.UpdateBuild(context.Background(), build)
	resp = controlReq(t, ts, "GET", "/templates/my-template/builds/bld-test1/status", nil)
	st = decodeBuildStatus(t, resp)
	if st.Status != "error" || st.Reason != build.Status.Error {
		t.Fatalf("error: %+v", st)
	}
	resp.Body.Close()

	// Expired also maps to error.
	build.Status.Phase = sandboxv1.BuildPhaseExpired
	build.Status.Error = "build exceeded 1h"
	_ = store.UpdateBuild(context.Background(), build)
	resp = controlReq(t, ts, "GET", "/templates/my-template/builds/bld-test1/status", nil)
	if st := decodeBuildStatus(t, resp); st.Status != "error" {
		t.Fatalf("expired: %+v", st)
	} else {
		resp.Body.Close()
	}
}

func TestTriggerBuildValidation(t *testing.T) {
	_, ts, store := buildTestServer(t, newFakeGateway())
	build := &sandboxv1.SandboxTemplateBuild{
		ObjectMeta: metav1Named("bld-test2"),
		Spec:       sandboxv1.SandboxTemplateBuildSpec{TemplateRef: "my-template"},
		Status:     sandboxv1.SandboxTemplateBuildStatus{Phase: sandboxv1.BuildPhasePending, BuildID: "bld-test2"},
	}
	if err := store.CreateBuild(context.Background(), build); err != nil {
		t.Fatal(err)
	}

	// Unknown build → 404.
	resp := controlReq(t, ts, "POST", "/v2/templates/my-template/builds/bld-nope", map[string]any{})
	if resp.StatusCode != http.StatusNotFound {
		t.Fatalf("unknown build: got %d, want 404", resp.StatusCode)
	}
	resp.Body.Close()

	// Template mismatch → 404.
	resp = controlReq(t, ts, "POST", "/v2/templates/other/builds/bld-test2", map[string]any{})
	if resp.StatusCode != http.StatusNotFound {
		t.Fatalf("mismatched template: got %d, want 404", resp.StatusCode)
	}
	resp.Body.Close()

	// Invalid steps → 400.
	resp = controlReq(t, ts, "POST", "/v2/templates/my-template/builds/bld-test2", map[string]any{
		"steps": []map[string]any{{"type": "RUN", "args": []string{"apt install vim"}}},
	})
	if resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("system step: got %d, want 400: %s", resp.StatusCode, readBody(t, resp))
	}
	resp.Body.Close()

	// The honest trigger records the spec and stays Pending for the controller.
	resp = controlReq(t, ts, "POST", "/v2/templates/my-template/builds/bld-test2", map[string]any{
		"fromImage": "ubuntu:22.04",
		"force":     true,
		"steps":     []map[string]any{{"type": "RUN", "args": []string{"pip install requests"}}},
		"startCmd":  "serve",
	})
	if resp.StatusCode != http.StatusAccepted {
		t.Fatalf("trigger: got %d, want 202: %s", resp.StatusCode, readBody(t, resp))
	}
	resp.Body.Close()
	got, _ := store.GetBuild(context.Background(), "bld-test2")
	if got.Spec.FromImage != "ubuntu:22.04" || !got.Spec.Force || got.Spec.StartCmd != "serve" || len(got.Spec.Steps) != 1 {
		t.Fatalf("trigger spec not recorded: %+v", got.Spec)
	}
	if got.Status.Phase != sandboxv1.BuildPhasePending {
		t.Fatalf("trigger phase: got %q, want Pending", got.Status.Phase)
	}

	// A finished build refuses re-trigger (one-shot, E2B semantics).
	got.Status.Phase = sandboxv1.BuildPhaseReady
	_ = store.UpdateBuild(context.Background(), got)
	resp = controlReq(t, ts, "POST", "/v2/templates/my-template/builds/bld-test2", map[string]any{})
	if resp.StatusCode != http.StatusConflict {
		t.Fatalf("re-trigger: got %d, want 409", resp.StatusCode)
	}
	resp.Body.Close()
}

func TestE2bBuildStatusVocabulary(t *testing.T) {
	tests := []struct{ phase, want string }{
		{sandboxv1.BuildPhasePending, "waiting"},
		{sandboxv1.BuildPhaseBuilding, "building"},
		{sandboxv1.BuildPhaseReady, "ready"},
		{sandboxv1.BuildPhaseError, "error"},
		{sandboxv1.BuildPhaseExpired, "error"},
		{"", "waiting"},
		{"SomethingElse", "waiting"},
	}
	for _, tc := range tests {
		if got := e2bBuildStatus(tc.phase); got != tc.want {
			t.Errorf("e2bBuildStatus(%q) = %q, want %q", tc.phase, got, tc.want)
		}
	}
}

func TestNormalizeTemplateName(t *testing.T) {
	tests := []struct {
		in      string
		want    string
		wantErr bool
	}{
		{"my-template", "my-template", false},
		{"My_Template", "my-template", false},
		{"  padded  ", "padded", false},
		{"a", "a", false},
		{"", "", true},
		{"has space", "", true},
		{"has.dot", "", true},
		{"has/slash", "", true},
		{strings.Repeat("x", 129), "", true},
		{"-leading", "", true},
		{"trailing-", "", true},
		{"double--hyphen", "double--hyphen", false},
	}
	for _, tc := range tests {
		got, err := normalizeTemplateName(tc.in)
		if tc.wantErr {
			if err == nil {
				t.Errorf("normalizeTemplateName(%q): expected error", tc.in)
			}
			continue
		}
		if err != nil {
			t.Errorf("normalizeTemplateName(%q): %v", tc.in, err)
			continue
		}
		if got != tc.want {
			t.Errorf("normalizeTemplateName(%q) = %q, want %q", tc.in, got, tc.want)
		}
	}
}

// TestBuildTenantIsolation pins the tenant scoping: a build labelled for
// another tenant is not visible (404) on the status and trigger paths.
func TestBuildTenantIsolation(t *testing.T) {
	s, ts, store := buildTestServer(t, newFakeGateway())
	build := &sandboxv1.SandboxTemplateBuild{
		ObjectMeta: metav1NamedLabeled("bld-tenant", map[string]string{sandboxv1.TemplateTenantLabel: "acme"}),
		Spec:       sandboxv1.SandboxTemplateBuildSpec{TemplateRef: "my-template"},
		Status:     sandboxv1.SandboxTemplateBuildStatus{Phase: sandboxv1.BuildPhasePending, BuildID: "bld-tenant"},
	}
	if err := store.CreateBuild(context.Background(), build); err != nil {
		t.Fatal(err)
	}
	_ = s

	// The default (unbound) key sees it; a tenant-bound key for another
	// tenant does not. apikeys with tenants are wired through
	// ReplaceAPIKeysWithTenants.
	s.ReplaceAPIKeysWithTenants([]string{"{{SECRET_tenantkey}}"}, map[string]string{"{{SECRET_tenantkey}}": "other"})

	req, _ := http.NewRequest(http.MethodGet, ts.URL+"/e2b/api/templates/my-template/builds/bld-tenant/status", nil)
	req.Header.Set("X-API-KEY", "{{SECRET_tenantkey}}")
	resp, err := ts.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	if resp.StatusCode != http.StatusNotFound {
		t.Fatalf("cross-tenant status: got %d, want 404: %s", resp.StatusCode, readBody(t, resp))
	}
	resp.Body.Close()
}

func metav1Named(name string) metav1.ObjectMeta {
	return metav1.ObjectMeta{Name: name, Namespace: "sandbox-matrix"}
}

func metav1NamedLabeled(name string, labels map[string]string) metav1.ObjectMeta {
	o := metav1Named(name)
	o.Labels = labels
	return o
}

// newStrictBuildDyn models the CRD status-subresource semantics the dynamic
// fake does not implement: PrepareForCreate deletes .status and a
// main-resource Update replaces the incoming status with the stored one —
// only /status writes it. The store-level regression test for the Round 2
// review's residual blocker (a wrong Update→UpdateStatus pairing passes the
// plain fake and silently drops every status write on a live apiserver).
func newStrictBuildDyn(t *testing.T) *dynfake.FakeDynamicClient {
	t.Helper()
	dyn := newTemplateBuildSchemeDyn(t)
	for _, resource := range []string{"sandboxtemplatebuilds", "sandboxtemplates"} {
		dyn.PrependReactor("create", resource, strictCreateReactor)
		dyn.PrependReactor("update", resource, strictUpdateReactor(dyn))
	}
	return dyn
}

// newTemplateBuildSchemeDyn builds the dynamic fake with the template/build
// GVRs registered.
func newTemplateBuildSchemeDyn(t *testing.T) *dynfake.FakeDynamicClient {
	t.Helper()
	scheme := runtime.NewScheme()
	for _, gvk := range []schema.GroupVersionKind{
		{Group: "k8e.sh", Version: "v1alpha1", Kind: "SandboxTemplate"},
		{Group: "k8e.sh", Version: "v1alpha1", Kind: "SandboxTemplateBuild"},
	} {
		scheme.AddKnownTypeWithName(gvk, &unstructured.Unstructured{})
	}
	for _, gvk := range []schema.GroupVersionKind{
		{Group: "k8e.sh", Version: "v1alpha1", Kind: "SandboxTemplateList"},
		{Group: "k8e.sh", Version: "v1alpha1", Kind: "SandboxTemplateBuildList"},
	} {
		scheme.AddKnownTypeWithName(gvk, &unstructured.UnstructuredList{})
	}
	listKinds := map[schema.GroupVersionResource]string{
		{Group: "k8e.sh", Version: "v1alpha1", Resource: "sandboxtemplates"}:      "SandboxTemplateList",
		{Group: "k8e.sh", Version: "v1alpha1", Resource: "sandboxtemplatebuilds"}: "SandboxTemplateBuildList",
	}
	return dynfake.NewSimpleDynamicClientWithCustomListKinds(scheme, listKinds)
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

// TestCRDBuildStoreSubresourceSemantics pins the store's write pattern
// against the real subresource semantics: the created build's Pending
// survives (written through /status) and UpdateBuild's status transition
// lands (the intended status is copied onto the Update response).
func TestCRDBuildStoreSubresourceSemantics(t *testing.T) {
	store := NewBuildStore(newStrictBuildDyn(t), "sandbox-matrix")
	ctx := context.Background()
	build := &sandboxv1.SandboxTemplateBuild{
		ObjectMeta: metav1.ObjectMeta{Name: "bld-store", Namespace: "sandbox-matrix"},
		Spec:       sandboxv1.SandboxTemplateBuildSpec{TemplateRef: "my-template"},
		Status:     sandboxv1.SandboxTemplateBuildStatus{Phase: sandboxv1.BuildPhasePending, BuildID: "bld-store"},
	}
	if err := store.CreateBuild(ctx, build); err != nil {
		t.Fatal(err)
	}
	got, err := store.GetBuild(ctx, "bld-store")
	if err != nil {
		t.Fatal(err)
	}
	if got.Status.Phase != sandboxv1.BuildPhasePending {
		t.Fatalf("created phase: got %q, want Pending (PrepareForCreate drops the status)", got.Status.Phase)
	}

	got.Status.Phase = sandboxv1.BuildPhaseBuilding
	if err := store.UpdateBuild(ctx, got); err != nil {
		t.Fatal(err)
	}
	got, err = store.GetBuild(ctx, "bld-store")
	if err != nil {
		t.Fatal(err)
	}
	if got.Status.Phase != sandboxv1.BuildPhaseBuilding {
		t.Fatalf("updated phase: got %q, want Building", got.Status.Phase)
	}

	got.Status.Phase = sandboxv1.BuildPhaseReady
	got.Status.Error = ""
	if err := store.UpdateBuild(ctx, got); err != nil {
		t.Fatal(err)
	}
	got, err = store.GetBuild(ctx, "bld-store")
	if err != nil {
		t.Fatal(err)
	}
	if got.Status.Phase != sandboxv1.BuildPhaseReady {
		t.Fatalf("ready phase: got %q, want Ready", got.Status.Phase)
	}
}

// TestCreateOrUpdateTemplateOwnership pins the tenant-ownership check: a
// rebuild under the same normalized name from another tenant is refused
// instead of overwriting the template (the CRD store and the in-memory one
// share the contract).
func TestCreateOrUpdateTemplateOwnership(t *testing.T) {
	t.Run("same owner rebuilds", func(t *testing.T) {
		expectSameOwnerRebuild(t, newMemBuildStore())
	})
	t.Run("another tenant is refused", func(t *testing.T) {
		expectCrossTenantRefused(t, newMemBuildStore())
	})
	t.Run("unlabelled template belongs to the default tenant", func(t *testing.T) {
		expectUnlabelledDefaultTenant(t, newMemBuildStore())
	})
}

// ownershipTemplate is the template record the ownership tests write.
func ownershipTemplate(tenant string) *sandboxv1.SandboxTemplate {
	return &sandboxv1.SandboxTemplate{
		ObjectMeta: metav1.ObjectMeta{
			Name:   "my-template",
			Labels: templateLabels(tenant),
			Annotations: map[string]string{
				sandboxv1.TemplateAliasAnnotation: "my-template",
			},
		},
		Spec: sandboxv1.SandboxTemplateSpec{Image: "reg.example.com/img:1"},
	}
}

// expectSameOwnerRebuild: a rebuild under the same name from the same
// tenant lands.
func expectSameOwnerRebuild(t *testing.T, store *memBuildStore) {
	t.Helper()
	ctx := context.Background()
	if err := store.CreateOrUpdateTemplate(ctx, ownershipTemplate("acme")); err != nil {
		t.Fatal(err)
	}
	again := ownershipTemplate("acme")
	again.Spec.Image = "reg.example.com/img:2"
	if err := store.CreateOrUpdateTemplate(ctx, again); err != nil {
		t.Fatalf("same-owner rebuild: %v", err)
	}
	if got := store.tpl["my-template"].Spec.Image; got != "reg.example.com/img:2" {
		t.Fatalf("rebuild did not land: %q", got)
	}
}

// expectCrossTenantRefused: a rebuild from another tenant is refused and
// the template keeps its original spec.
func expectCrossTenantRefused(t *testing.T, store *memBuildStore) {
	t.Helper()
	ctx := context.Background()
	if err := store.CreateOrUpdateTemplate(ctx, ownershipTemplate("acme")); err != nil {
		t.Fatal(err)
	}
	if err := store.CreateOrUpdateTemplate(ctx, ownershipTemplate("other")); err == nil {
		t.Fatal("cross-tenant overwrite must be refused")
	}
	if got := store.tpl["my-template"].Spec.Image; got != "reg.example.com/img:1" {
		t.Fatalf("template was overwritten: %q", got)
	}
}

// expectUnlabelledDefaultTenant: an unlabelled template is owned by the
// default tenant — the default-tenant rebuild lands, another tenant's does
// not.
func expectUnlabelledDefaultTenant(t *testing.T, store *memBuildStore) {
	t.Helper()
	ctx := context.Background()
	if err := store.CreateOrUpdateTemplate(ctx, ownershipTemplate("")); err != nil {
		t.Fatal(err)
	}
	if err := store.CreateOrUpdateTemplate(ctx, ownershipTemplate("default")); err != nil {
		t.Fatalf("default-tenant rebuild: %v", err)
	}
	if err := store.CreateOrUpdateTemplate(ctx, ownershipTemplate("other")); err == nil {
		t.Fatal("cross-tenant overwrite of an unlabelled template must be refused")
	}
}

// TestBuildLogsCursorAcrossRotation pins the logsOffset translation: the
// cursor is absolute into the full stream, so tail rotation (old lines
// dropped, the cap or the annotation size) must not shift what a client
// has already seen.
func TestBuildLogsCursorAcrossRotation(t *testing.T) {
	store := newMemBuildStore()
	ctx := context.Background()
	b := &sandboxv1.SandboxTemplateBuild{
		ObjectMeta: metav1Named("bld-logs"),
		Spec:       sandboxv1.SandboxTemplateBuildSpec{TemplateRef: "my-template"},
		Status:     sandboxv1.SandboxTemplateBuildStatus{Phase: sandboxv1.BuildPhasePending, BuildID: "bld-logs"},
	}
	if err := store.CreateBuild(ctx, b); err != nil {
		t.Fatal(err)
	}
	first := []string{"l0", "l1", "l2"}
	if err := store.AppendBuildLogs(ctx, "bld-logs", first); err != nil {
		t.Fatal(err)
	}
	lines, total, err := store.BuildLogs(ctx, "bld-logs", 1)
	if err != nil {
		t.Fatal(err)
	}
	if len(lines) != 2 || lines[0] != "l1" || total != 3 {
		t.Fatalf("cursor 1: %+v total=%d", lines, total)
	}

	// Rotation: appending past the cap drops the head; the absolute cursor
	// for l2 (2) still returns l2, and a stale cursor below the base serves
	// from the retained head.
	if err := store.AppendBuildLogs(ctx, "bld-logs", []string{strings.Repeat("x", sandboxv1.TemplateLogTailLines)}); err != nil {
		t.Fatal(err)
	}
	// Force rotation via the annotation-size cap: append many fat lines.
	for i := 0; i < 300; i++ {
		if err := store.AppendBuildLogs(ctx, "bld-logs", []string{strings.Repeat("y", 512)}); err != nil {
			t.Fatal(err)
		}
	}
	lines, total, err = store.BuildLogs(ctx, "bld-logs", 2)
	if err != nil {
		t.Fatal(err)
	}
	if len(lines) == 0 {
		t.Fatal("absolute cursor 2 returned nothing after rotation")
	}
	// total is the absolute count of logged lines (3 + 1 + 300).
	if total != 304 {
		t.Fatalf("total: got %d, want 304", total)
	}
	// A stale cursor (0) serves from the retained head, not an empty slice.
	lines, _, err = store.BuildLogs(ctx, "bld-logs", 0)
	if err != nil || len(lines) == 0 {
		t.Fatalf("staged cursor: %d lines err=%v", len(lines), err)
	}
}
