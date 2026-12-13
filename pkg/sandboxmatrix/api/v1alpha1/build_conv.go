package v1alpha1

import (
	"encoding/json"
	"fmt"

	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
)

// SandboxTemplateBuildGVK is the SandboxTemplateBuild group/version/kind.
var SandboxTemplateBuildGVK = schema.GroupVersionKind{Group: "k8e.sh", Version: "v1alpha1", Kind: "SandboxTemplateBuild"}

// SandboxTemplateBuildToUnstructured converts a typed build to its
// unstructured form for the dynamic client. The e2b build API and the build
// controller both speak this CRD, and the conversion lives in the shared
// leaf package so neither side duplicates it.
func SandboxTemplateBuildToUnstructured(b *SandboxTemplateBuild) (*unstructured.Unstructured, error) {
	data, err := json.Marshal(b)
	if err != nil {
		return nil, fmt.Errorf("marshal build: %w", err)
	}
	u := &unstructured.Unstructured{}
	if err := json.Unmarshal(data, &u.Object); err != nil {
		return nil, fmt.Errorf("unmarshal build: %w", err)
	}
	u.SetGroupVersionKind(SandboxTemplateBuildGVK)
	return u, nil
}

// SandboxTemplateBuildFromUnstructured converts an unstructured build back
// to its typed form.
func SandboxTemplateBuildFromUnstructured(u *unstructured.Unstructured) (*SandboxTemplateBuild, error) {
	data, err := u.MarshalJSON()
	if err != nil {
		return nil, fmt.Errorf("marshal unstructured build: %w", err)
	}
	b := &SandboxTemplateBuild{}
	if err := json.Unmarshal(data, b); err != nil {
		return nil, fmt.Errorf("unmarshal build: %w", err)
	}
	return b, nil
}

