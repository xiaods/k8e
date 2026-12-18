package v1alpha1

import (
	"reflect"
	"testing"
	"time"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

// TestSandboxTemplateDeepCopyRoundTrip guards the hand-extended deepcopy
// against drift from the KIP-31 M0 spec/status fields.
func TestSandboxTemplateDeepCopyRoundTrip(t *testing.T) {
	tpl := &SandboxTemplate{
		Spec: SandboxTemplateSpec{
			Image:        "example.com/img:1",
			RuntimeClass: "gvisor",
			Env:          map[string]string{"A": "1"},
			Workdir:      "/app",
			User:         "node",
			StartCmd:     "serve",
			ReadyCmd:     "curl localhost",
			Parent:       "base",
			Tags:         []string{"v1"},
			Steps:        []TemplateStep{{Type: "RUN", Args: []string{"pip install x"}, Force: true}},
		},
		Status: SandboxTemplateStatus{
			Phase:     "Ready",
			Workspace: &TemplateWorkspace{Digest: "sha256:abc", SizeBytes: 10},
			LastBuild: "build-1",
			BuiltAt:   &metav1.Time{},
		},
	}
	cp := tpl.DeepCopy()
	if !reflect.DeepEqual(tpl, cp) {
		t.Fatal("deepcopy round-trip mismatch")
	}
	cp.Spec.Env["A"] = "2"
	cp.Spec.Tags[0] = "mutated"
	cp.Spec.Steps[0].Args[0] = "mutated"
	cp.Status.Workspace.Digest = "mutated"
	cp.Status.BuiltAt.Time = cp.Status.BuiltAt.Add(time.Hour)
	if tpl.Spec.Env["A"] != "1" || tpl.Spec.Tags[0] != "v1" || tpl.Spec.Steps[0].Args[0] != "pip install x" || tpl.Status.Workspace.Digest != "sha256:abc" {
		t.Fatal("deepcopy is not deep: mutation leaked into the original")
	}
	if tpl.Status.BuiltAt.Time.Equal(cp.Status.BuiltAt.Time) {
		t.Fatal("BuiltAt is aliased: the copy shares the original's timestamp")
	}
}

// TestSandboxTemplateListDeepCopyRoundTrip guards the generated list deepcopy
// against aliasing drift.
func TestSandboxTemplateListDeepCopyRoundTrip(t *testing.T) {
	mk := func() SandboxTemplate {
		return SandboxTemplate{
			Spec: SandboxTemplateSpec{
				Image: "example.com/img:1",
				Env:   map[string]string{"A": "1"},
				Tags:  []string{"v1"},
			},
			Status: SandboxTemplateStatus{Phase: "Ready"},
		}
	}
	lst := &SandboxTemplateList{Items: []SandboxTemplate{mk(), mk()}}
	lcp := lst.DeepCopy()
	if !reflect.DeepEqual(lst, lcp) {
		t.Fatal("list deepcopy round-trip mismatch")
	}
	lcp.Items[0].Spec.Image = "mutated"
	lcp.Items[0].Spec.Env["A"] = "mutated"
	if lst.Items[0].Spec.Image != "example.com/img:1" || lst.Items[0].Spec.Env["A"] != "1" {
		t.Fatal("list deepcopy is not deep")
	}
}
