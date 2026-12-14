package grpc

import (
	"context"
	"strings"
	"testing"

	sandboxv1 "github.com/xiaods/k8e/pkg/sandboxmatrix/api/v1alpha1"
	pb "github.com/xiaods/k8e/pkg/sandboxmatrix/grpc/pb/sandbox/v1"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	dynfake "k8s.io/client-go/dynamic/fake"
	kubefake "k8s.io/client-go/kubernetes/fake"
)

// newTemplateTestOrchestrator is newTestOrchestrator with the SandboxTemplate
// GVR added to the dynamic fake's scheme, so resolver tests can seed CRDs
// directly. The fake is built whole: a swapped-in client that only knows
// templates would break the CreateSession path's matrix lookup.
func newTemplateTestOrchestrator() *Orchestrator {
	scheme := runtime.NewScheme()
	for _, gvk := range []schema.GroupVersionKind{
		{Group: testGroupK8e, Version: "v1alpha1", Kind: "SandboxSession"},
		{Group: testGroupK8e, Version: "v1alpha1", Kind: "SandboxMatrix"},
		{Group: testGroupK8e, Version: "v1alpha1", Kind: "SandboxTemplate"},
		{Group: testGroupCilium, Version: "v2", Kind: "CiliumNetworkPolicy"},
	} {
		scheme.AddKnownTypeWithName(gvk, &unstructured.Unstructured{})
	}
	for _, gvk := range []schema.GroupVersionKind{
		{Group: testGroupK8e, Version: "v1alpha1", Kind: "SandboxSessionList"},
		{Group: testGroupK8e, Version: "v1alpha1", Kind: "SandboxMatrixList"},
		{Group: testGroupK8e, Version: "v1alpha1", Kind: "SandboxTemplateList"},
		{Group: testGroupCilium, Version: "v2", Kind: "CiliumNetworkPolicyList"},
	} {
		scheme.AddKnownTypeWithName(gvk, &unstructured.UnstructuredList{})
	}
	listKinds := map[schema.GroupVersionResource]string{
		{Group: testGroupK8e, Version: "v1alpha1", Resource: "sandboxsessions"}:    "SandboxSessionList",
		{Group: testGroupK8e, Version: "v1alpha1", Resource: "sandboxmatrices"}:    "SandboxMatrixList",
		{Group: testGroupK8e, Version: "v1alpha1", Resource: "sandboxtemplates"}:   "SandboxTemplateList",
		{Group: testGroupCilium, Version: "v2", Resource: "ciliumnetworkpolicies"}: "CiliumNetworkPolicyList",
	}
	dyn := dynfake.NewSimpleDynamicClientWithCustomListKinds(scheme, listKinds)
	return NewOrchestrator(kubefake.NewSimpleClientset(), dyn, sandboxNS)
}

// seedTemplate creates a SandboxTemplate CRD in the fake dynamic client.
func seedTemplate(t *testing.T, o *Orchestrator, name string, labels, annotations map[string]string, spec map[string]interface{}) *unstructured.Unstructured {
	t.Helper()
	// The dynamic fake deep-copies via runtime.DeepCopyJSON, which only
	// understands JSON-shaped values: every map must be map[string]interface{}.
	meta := map[string]interface{}{"name": name, "namespace": sandboxNS}
	if labels != nil {
		l := map[string]interface{}{}
		for k, v := range labels {
			l[k] = v
		}
		meta["labels"] = l
	}
	if annotations != nil {
		a := map[string]interface{}{}
		for k, v := range annotations {
			a[k] = v
		}
		meta["annotations"] = a
	}
	obj := &unstructured.Unstructured{Object: map[string]interface{}{
		"apiVersion": testAPIVer,
		"kind":       "SandboxTemplate",
		"metadata":   meta,
		"spec":       spec,
	}}
	created, err := o.dynamic.Resource(templateGVR).Namespace(sandboxNS).Create(context.Background(), obj, metav1.CreateOptions{})
	if err != nil {
		t.Fatalf("seed template %s: %v", name, err)
	}
	return created
}

func TestNormalizeTemplateRef(t *testing.T) {
	tests := []struct{ in, want string }{
		{"my-template", "my-template"},
		{"My_Template", "my-template"},
		{"  Spaced_Name ", "spaced-name"},
		{"UPPER", "upper"},
		{"", ""},
	}
	for _, tt := range tests {
		if got := normalizeTemplateRef(tt.in); got != tt.want {
			t.Errorf("normalizeTemplateRef(%q) = %q, want %q", tt.in, got, tt.want)
		}
	}
}

func TestResolveRuntimeAlias(t *testing.T) {
	tests := []struct {
		in      string
		rc      string
		isAlias bool
	}{{"gvisor", "gvisor", true}, {"kata", "kata", true}, {"firecracker", "firecracker", true}, {"base", "", true}, {"my-template", "", false}}
	for _, tt := range tests {
		rc, ok := resolveRuntimeAlias(normalizeTemplateRef(tt.in))
		if ok != tt.isAlias || rc != tt.rc {
			t.Errorf("resolveRuntimeAlias(%q) = (%q, %v), want (%q, %v)", tt.in, rc, ok, tt.rc, tt.isAlias)
		}
	}
}

func TestParseTemplateRef(t *testing.T) {
	tests := []struct {
		ref, explicit string
		name, tag     string
		wantErr       bool
	}{{"my-template", "", "my-template", "", false},
		{"my-template:v1", "", "my-template", "v1", false},
		{"my-template", "v2", "my-template", "v2", false},
		{"my-template:v1", "v1", "my-template", "v1", false},
		{"my-template:v1", "v2", "", "", true},
		{":v1", "", "", "", true}}
	for _, tt := range tests {
		name, tag, err := parseTemplateRef(tt.ref, tt.explicit)
		if tt.wantErr {
			if err == nil {
				t.Errorf("parseTemplateRef(%q, %q): want error, got (%q, %q)", tt.ref, tt.explicit, name, tag)
			}
			continue
		}
		if err != nil || name != tt.name || tag != tt.tag {
			t.Errorf("parseTemplateRef(%q, %q) = (%q, %q, %v), want (%q, %q, nil)", tt.ref, tt.explicit, name, tag, err, tt.name, tt.tag)
		}
	}
}

// TestResolveTemplate_Table covers the KIP-31 §3 resolution matrix: the
// default, the reserved runtime-class aliases, normalized names, alias
// annotations, tags, tenant scoping and the unchanged 404 dialect.
func TestResolveTemplate_Table(t *testing.T) {
	o := newTemplateTestOrchestrator()
	ctx := context.Background()
	seedTemplate(t, o, "my-template", nil,
		map[string]string{sandboxv1.TemplateAliasAnnotation: "my_tpl"},
		map[string]interface{}{
			"image":        "reg.example.com/tpl:2",
			"runtimeClass": "kata",
			"env":          map[string]interface{}{"TPL_ENV": "1"},
			"allowedHosts": []interface{}{"api.example.com:443"},
			"tags":         []interface{}{"v1", "v2"},
		})
	seedTemplate(t, o, "tenant-tpl",
		map[string]string{"sandbox.k8e.io/tenant": "tenant-a"}, nil,
		map[string]interface{}{"image": "reg.example.com/tenant:1"})

	tests := []resolveTemplateCase{
		{name: "empty is default", ref: "", wantCode: codes.OK},
		{name: "base is default", ref: "base", wantCode: codes.OK, wantRC: ""},
		{name: "gvisor alias", ref: "gvisor", wantCode: codes.OK, wantRC: "gvisor"},
		{name: "kata alias", ref: "kata", wantCode: codes.OK, wantRC: "kata"},
		{name: "firecracker alias", ref: "firecracker", wantCode: codes.OK, wantRC: "firecracker"},
		{name: "reserved alias wins over same-named template", ref: "gvisor", wantCode: codes.OK, wantRC: "gvisor"},
		{name: "template by normalized name", ref: "my-template", wantCode: codes.OK, wantImage: "reg.example.com/tpl:2", wantRC: "kata"},
		{name: "underscore normalizes to the same template", ref: "My_Template", wantCode: codes.OK, wantImage: "reg.example.com/tpl:2"},
		{name: "alias annotation resolves", ref: "my_tpl", wantCode: codes.OK, wantImage: "reg.example.com/tpl:2"},
		{name: "tagged reference", ref: "my-template:v1", wantCode: codes.OK, wantImage: "reg.example.com/tpl:2"},
		{name: "unknown tag", ref: "my-template:v9", wantCode: codes.NotFound, wantErrMsg: "template 'my-template:v9' not found"},
		{name: "unknown template", ref: "never-registered", wantCode: codes.NotFound, wantErrMsg: "template 'never-registered' not found"},
		{name: "unknown template normalizes in the message", ref: "Never_Registered", wantCode: codes.NotFound, wantErrMsg: "template 'Never_Registered' not found"},
		{name: "other tenant's template is invisible", ref: "tenant-tpl", tenant: "tenant-b", wantCode: codes.NotFound},
		{name: "own tenant's template resolves", ref: "tenant-tpl", tenant: "tenant-a", wantCode: codes.OK, wantImage: "reg.example.com/tenant:1"},
		{name: "unlabelled template is default-tenant only", ref: "my-template", tenant: "tenant-b", wantCode: codes.NotFound},
		{name: "tag without template", ref: "", tag: "v1", wantCode: codes.InvalidArgument},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			tpl, err := o.resolveTemplate(ctx, tt.ref, tt.tag, tt.tenant)
			checkResolveTemplateCase(t, tt, tpl, err)
		})
	}
}

// resolveTemplateCase is one row of the KIP-31 §3 resolution matrix.
type resolveTemplateCase struct {
	name       string
	ref, tag   string
	tenant     string
	wantCode   codes.Code
	wantRC     string
	wantImage  string
	wantErrMsg string
}

// checkResolveTemplateCase asserts one resolution outcome, keeping the
// table test itself free of the branching.
func checkResolveTemplateCase(t *testing.T, tt resolveTemplateCase, tpl *resolvedTemplate, err error) {
	t.Helper()
	if tt.wantCode == codes.OK {
		if err != nil {
			t.Fatalf("resolveTemplate(%q, %q): unexpected error: %v", tt.ref, tt.tag, err)
		}
		if tt.wantRC != "" && tpl.RuntimeClass != tt.wantRC {
			t.Fatalf("runtime class: got %q, want %q", tpl.RuntimeClass, tt.wantRC)
		}
		if tt.wantImage != "" && tpl.Image != tt.wantImage {
			t.Fatalf("image: got %q, want %q", tpl.Image, tt.wantImage)
		}
		return
	}
	if err == nil {
		t.Fatalf("resolveTemplate(%q, %q): want %v, got nil", tt.ref, tt.tag, tt.wantCode)
	}
	if status.Code(err) != tt.wantCode {
		t.Fatalf("resolveTemplate(%q, %q): got code %v, want %v (%v)", tt.ref, tt.tag, status.Code(err), tt.wantCode, err)
	}
	if tt.wantErrMsg != "" && status.Convert(err).Message() != tt.wantErrMsg {
		t.Fatalf("error message: got %q, want %q", status.Convert(err).Message(), tt.wantErrMsg)
	}
}

// TestResolveTemplate_RejectsBadTemplates fails closed on a template that
// could never produce a valid session pod (KIP-31 §8).
func TestResolveTemplate_RejectsBadTemplates(t *testing.T) {
	o := newTemplateTestOrchestrator()
	seedTemplate(t, o, "bad-runtime", nil, nil, map[string]interface{}{"runtimeClass": "runc"})
	seedTemplate(t, o, "bad-env", nil, nil, map[string]interface{}{"env": map[string]interface{}{"LD_PRELOAD": "/evil.so"}})

	if _, err := o.resolveTemplate(context.Background(), "bad-runtime", "", ""); status.Code(err) != codes.InvalidArgument {
		t.Fatalf("unknown runtime class: want InvalidArgument, got %v", err)
	}
	if _, err := o.resolveTemplate(context.Background(), "bad-env", "", ""); status.Code(err) != codes.InvalidArgument {
		t.Fatalf("forbidden env: want InvalidArgument, got %v", err)
	}
}

// TestCreateSession_FromTemplate pins the M0 ship criterion: a hand-written
// CRD creates a session with the template's image, runtime and env.
func TestCreateSession_FromTemplate(t *testing.T) {
	o := newTemplateTestOrchestrator()
	seedTemplate(t, o, "web-template", nil, nil, map[string]interface{}{
		"image":        "reg.example.com/web:7",
		"runtimeClass": "kata",
		"env":          map[string]interface{}{"TPL_ONLY": "yes", "OVERRIDE_ME": "template"},
		"allowedHosts": []interface{}{"api.example.com:443"},
		"resourceLimits": map[string]interface{}{
			"cpu":    "250m",
			"memory": "256Mi",
		},
	})

	sess, err := o.CreateSession(context.Background(), &pb.CreateSessionRequest{
		SessionId: "from-tpl",
		Template:  "web-template",
		Env:       map[string]string{"CALLER": "1", "OVERRIDE_ME": "caller"},
	})
	if err != nil {
		t.Fatalf(msgCreate, err)
	}
	if sess.Spec.RuntimeClass != "kata" {
		t.Fatalf("runtime: got %q, want kata", sess.Spec.RuntimeClass)
	}
	if sess.Spec.Env["TPL_ONLY"] != "yes" || sess.Spec.Env["CALLER"] != "1" {
		t.Fatalf("env not merged: %v", sess.Spec.Env)
	}
	if sess.Spec.Env["OVERRIDE_ME"] != "caller" {
		t.Fatalf("caller env must win the merge, got %q", sess.Spec.Env["OVERRIDE_ME"])
	}
	if len(sess.Spec.AllowedHosts) != 1 || sess.Spec.AllowedHosts[0] != "api.example.com:443" {
		t.Fatalf("template allowedHosts not applied: %v", sess.Spec.AllowedHosts)
	}

	pod, err := o.k8s.CoreV1().Pods(sandboxNS).Get(context.Background(), sess.Status.PodName, metav1.GetOptions{})
	if err != nil {
		t.Fatalf("pod not found: %v", err)
	}
	if got := pod.Spec.Containers[0].Image; got != "reg.example.com/web:7" {
		t.Fatalf("pod image: got %q, want template image", got)
	}
	if pod.Spec.RuntimeClassName == nil || *pod.Spec.RuntimeClassName != "kata" {
		t.Fatalf("pod runtime class: want kata, got %v", pod.Spec.RuntimeClassName)
	}
	cpu := pod.Spec.Containers[0].Resources.Limits["cpu"]
	if cpu.String() != "250m" {
		t.Fatalf("pod cpu: got %s, want 250m", cpu.String())
	}
}

// TestCreateSession_UnknownTemplate404 keeps the e2b-facing 404 dialect
// unchanged when the reference reaches the gateway.
func TestCreateSession_UnknownTemplate404(t *testing.T) {
	o := newTemplateTestOrchestrator()
	_, err := o.CreateSession(context.Background(), &pb.CreateSessionRequest{SessionId: "nope", Template: "ghost"})
	if status.Code(err) != codes.NotFound {
		t.Fatalf("want NotFound, got %v", err)
	}
	if !strings.Contains(status.Convert(err).Message(), "template 'ghost' not found") {
		t.Fatalf("404 dialect changed: %q", status.Convert(err).Message())
	}
}

// TestCreateSession_RecordsResolvedTemplateRef verifies the session CRD
// records the resolved SandboxTemplate name (KIP-31: get/show report where a
// session came from) and that GetSession surfaces it. Runtime-class aliases
// stay unrecorded — the runtime class itself is the record.
func TestCreateSession_RecordsResolvedTemplateRef(t *testing.T) {
	o := newTemplateTestOrchestrator()
	seedTemplate(t, o, "web-template", nil, nil, map[string]interface{}{
		"image": "reg.example.com/web:7",
	})

	sess, err := o.CreateSession(context.Background(), &pb.CreateSessionRequest{
		SessionId: "tpl-ref",
		Template:  "web-template",
	})
	if err != nil {
		t.Fatalf(msgCreate, err)
	}
	if sess.Spec.TemplateRef != "web-template" {
		t.Fatalf("spec.templateRef = %q, want web-template", sess.Spec.TemplateRef)
	}

	srv := &Server{k8s: o.k8s, dyn: o.dynamic, orch: o}
	view, err := srv.GetSession(context.Background(), &pb.GetSessionRequest{SessionId: "tpl-ref"})
	if err != nil {
		t.Fatalf("get session: %v", err)
	}
	if view.Template != "web-template" {
		t.Fatalf("GetSession template = %q, want web-template", view.Template)
	}

	// A runtime-class alias resolves to a runtime, not a template: nothing
	// recorded, the runtime class itself is the provenance.
	aliasSess, err := o.CreateSession(context.Background(), &pb.CreateSessionRequest{
		SessionId: "alias-ref",
		Template:  "kata",
	})
	if err != nil {
		t.Fatalf(msgCreate, err)
	}
	if aliasSess.Spec.TemplateRef != "" {
		t.Fatalf("alias session recorded templateRef %q, want empty", aliasSess.Spec.TemplateRef)
	}
}

// TestCreateSession_TemplateRuntimeAllowlist pins the configured runtime
// allowlist (KIP-31): a template pinning an excluded runtime is refused even
// though it is in the built-in default set, and the configured set decides.
func TestCreateSession_TemplateRuntimeAllowlist(t *testing.T) {
	o := newTemplateTestOrchestrator()
	seedTemplate(t, o, "kata-tpl", nil, nil, map[string]interface{}{"runtimeClass": "kata"})

	// Without a configured allowlist the built-in default set applies: kata
	// is allowed.
	if _, err := o.CreateSession(context.Background(), &pb.CreateSessionRequest{
		SessionId: "allow-default", Template: "kata-tpl",
	}); err != nil {
		t.Fatalf(msgCreate, err)
	}

	// The operator excludes kata: the template is refused with the effective
	// allowlist named.
	o.SetAllowedRuntimes([]string{"gvisor"})
	_, err := o.CreateSession(context.Background(), &pb.CreateSessionRequest{
		SessionId: "deny-excluded", Template: "kata-tpl",
	})
	if status.Code(err) != codes.InvalidArgument {
		t.Fatalf("want InvalidArgument for an excluded runtime, got %v", err)
	}
	if !strings.Contains(status.Convert(err).Message(), "not allowed") {
		t.Fatalf("error should name the allowlist: %q", status.Convert(err).Message())
	}
}
