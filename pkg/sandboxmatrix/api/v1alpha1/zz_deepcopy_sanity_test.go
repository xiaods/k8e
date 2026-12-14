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

// TestSandboxTemplateBuildDeepCopyRoundTrip guards the hand-extended deepcopy
// against drift from the KIP-31 M1 build CRD fields.
func TestSandboxTemplateBuildDeepCopyRoundTrip(t *testing.T) {
	b := &SandboxTemplateBuild{
		Spec: SandboxTemplateBuildSpec{
			TemplateRef:   "my-template",
			FromImage:     "ubuntu:22.04",
			FromTemplate:  "base",
			Steps:         []TemplateStep{{Type: "COPY", Args: []string{"a", "/b"}, FilesHash: "abc"}},
			StartCmd:      "serve",
			ReadyCmd:      "curl localhost",
			Force:         true,
			CPUCount:      2,
			MemoryMB:      1024,
			MinFreeDiskMB: 512,
			Tags:          []string{"v1"},
			Files:         []TemplateFile{{Hash: "abc", Source: "a", SizeBytes: 3, Staged: true}},
		},
		Status: SandboxTemplateBuildStatus{
			Phase:     BuildPhaseBuilding,
			BuildID:   "b1",
			SessionID: "s1",
			Error:     "",
			StartedAt: &metav1.Time{},
			LogLines:  4,
		},
	}
	cp := b.DeepCopy()
	if !reflect.DeepEqual(b, cp) {
		t.Fatal("deepcopy round-trip mismatch")
	}
	cp.Spec.Steps[0].Args[0] = "mutated"
	cp.Spec.Tags[0] = "mutated"
	cp.Spec.Files[0].Hash = "mutated"
	// The timestamps are fresh allocations: mutating the copy's pointee must
	// not reach the original (the self-copy variant aliases them).
	cp.Status.StartedAt.Time = cp.Status.StartedAt.Add(time.Hour)
	if b.Status.StartedAt.Time.Equal(cp.Status.StartedAt.Time) {
		t.Fatal("StartedAt is aliased: the copy shares the original's timestamp")
	}
	cp.Status.StartedAt = nil
	if b.Spec.Steps[0].Args[0] != "a" || b.Spec.Tags[0] != "v1" || b.Spec.Files[0].Hash != "abc" || b.Status.StartedAt == nil {
		t.Fatal("deepcopy is not deep: mutation leaked into the original")
	}
	lst := &SandboxTemplateBuildList{Items: []SandboxTemplateBuild{*b, *b}}
	lcp := lst.DeepCopy()
	if !reflect.DeepEqual(lst, lcp) {
		t.Fatal("list deepcopy round-trip mismatch")
	}
	lcp.Items[0].Spec.TemplateRef = "mutated"
	if lst.Items[0].Spec.TemplateRef != "my-template" {
		t.Fatal("list deepcopy is not deep")
	}
}
