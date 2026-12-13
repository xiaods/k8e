package v1alpha1

import (
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
)

// +k8s:deepcopy-gen:interfaces=k8s.io/apimachinery/pkg/runtime.Object

type SandboxMatrixList struct {
	metav1.TypeMeta `json:",inline"`
	metav1.ListMeta `json:"metadata"`
	Items           []SandboxMatrix `json:"items"`
}

// +k8s:deepcopy-gen:interfaces=k8s.io/apimachinery/pkg/runtime.Object

type SandboxSessionList struct {
	metav1.TypeMeta `json:",inline"`
	metav1.ListMeta `json:"metadata"`
	Items           []SandboxSession `json:"items"`
}

// +k8s:deepcopy-gen:interfaces=k8s.io/apimachinery/pkg/runtime.Object

type SandboxWarmPoolList struct {
	metav1.TypeMeta `json:",inline"`
	metav1.ListMeta `json:"metadata"`
	Items           []SandboxWarmPool `json:"items"`
}

// +k8s:deepcopy-gen:interfaces=k8s.io/apimachinery/pkg/runtime.Object

type SandboxTemplateList struct {
	metav1.TypeMeta `json:",inline"`
	metav1.ListMeta `json:"metadata"`
	Items           []SandboxTemplate `json:"items"`
}

func (in *SandboxMatrix) DeepCopyObject() runtime.Object     { return in.DeepCopy() }
func (in *SandboxMatrixList) DeepCopyObject() runtime.Object { return in.DeepCopy() }
func (in *SandboxMatrix) DeepCopy() *SandboxMatrix {
	if in == nil {
		return nil
	}
	out := new(SandboxMatrix)
	in.DeepCopyInto(out)
	return out
}
func (in *SandboxMatrix) DeepCopyInto(out *SandboxMatrix) {
	*out = *in
	out.TypeMeta = in.TypeMeta
	in.ObjectMeta.DeepCopyInto(&out.ObjectMeta)
	in.Spec.DeepCopyInto(&out.Spec)
	out.Status = in.Status
}
func (in *SandboxMatrixSpec) DeepCopyInto(out *SandboxMatrixSpec) {
	*out = *in
	if in.DefaultAllowedHosts != nil {
		out.DefaultAllowedHosts = append([]string{}, in.DefaultAllowedHosts...)
	}
	if in.ResourceLimits != nil {
		in.ResourceLimits.DeepCopyInto(&out.ResourceLimits)
	}
}
func (in *SandboxMatrixList) DeepCopy() *SandboxMatrixList {
	if in == nil {
		return nil
	}
	out := new(SandboxMatrixList)
	*out = *in
	if in.Items != nil {
		out.Items = make([]SandboxMatrix, len(in.Items))
		for i := range in.Items {
			in.Items[i].DeepCopyInto(&out.Items[i])
		}
	}
	return out
}

func (in *SandboxSession) DeepCopyObject() runtime.Object     { return in.DeepCopy() }
func (in *SandboxSessionList) DeepCopyObject() runtime.Object { return in.DeepCopy() }
func (in *SandboxSession) DeepCopy() *SandboxSession {
	if in == nil {
		return nil
	}
	out := new(SandboxSession)
	in.DeepCopyInto(out)
	return out
}
func (in *SandboxSession) DeepCopyInto(out *SandboxSession) {
	*out = *in
	out.TypeMeta = in.TypeMeta
	in.ObjectMeta.DeepCopyInto(&out.ObjectMeta)
	in.Spec.DeepCopyInto(&out.Spec)
	in.Status.DeepCopyInto(&out.Status)
}
func (in *SecretRef) DeepCopyInto(out *SecretRef) {
	*out = *in
}
func (in *SecretRef) DeepCopy() *SecretRef {
	if in == nil {
		return nil
	}
	out := new(SecretRef)
	in.DeepCopyInto(out)
	return out
}

func (in *SandboxSessionSpec) DeepCopyInto(out *SandboxSessionSpec) {
	*out = *in
	if in.AllowedHosts != nil {
		out.AllowedHosts = append([]string{}, in.AllowedHosts...)
	}
	if in.Env != nil {
		out.Env = make(map[string]string, len(in.Env))
		for k, v := range in.Env {
			out.Env[k] = v
		}
	}
	if in.SecretRefs != nil {
		out.SecretRefs = make([]SecretRef, len(in.SecretRefs))
		copy(out.SecretRefs, in.SecretRefs)
	}
}
func (in *SandboxSessionStatus) DeepCopyInto(out *SandboxSessionStatus) {
	*out = *in
	if in.CreatedAt != nil {
		t := in.CreatedAt.DeepCopy()
		out.CreatedAt = t
	}
	if in.ExpiresAt != nil {
		t := in.ExpiresAt.DeepCopy()
		out.ExpiresAt = t
	}
}
func (in *SandboxSessionList) DeepCopy() *SandboxSessionList {
	if in == nil {
		return nil
	}
	out := new(SandboxSessionList)
	*out = *in
	if in.Items != nil {
		out.Items = make([]SandboxSession, len(in.Items))
		for i := range in.Items {
			in.Items[i].DeepCopyInto(&out.Items[i])
		}
	}
	return out
}

func (in *SandboxWarmPool) DeepCopyObject() runtime.Object     { return in.DeepCopy() }
func (in *SandboxWarmPoolList) DeepCopyObject() runtime.Object { return in.DeepCopy() }
func (in *SandboxWarmPool) DeepCopy() *SandboxWarmPool {
	if in == nil {
		return nil
	}
	out := new(SandboxWarmPool)
	in.DeepCopyInto(out)
	return out
}
func (in *SandboxWarmPool) DeepCopyInto(out *SandboxWarmPool) {
	*out = *in
	out.TypeMeta = in.TypeMeta
	in.ObjectMeta.DeepCopyInto(&out.ObjectMeta)
	in.Spec.DeepCopyInto(&out.Spec)
	out.Status = in.Status
}
func (in *SandboxWarmPoolSpec) DeepCopyInto(out *SandboxWarmPoolSpec) {
	*out = *in
	if in.NodeSelector != nil {
		in, out := &in.NodeSelector, &out.NodeSelector
		*out = make(map[string]string, len(*in))
		for key, val := range *in {
			(*out)[key] = val
		}
	}
}
func (in *SandboxWarmPoolSpec) DeepCopy() *SandboxWarmPoolSpec {
	if in == nil {
		return nil
	}
	out := new(SandboxWarmPoolSpec)
	in.DeepCopyInto(out)
	return out
}
func (in *SandboxWarmPoolList) DeepCopy() *SandboxWarmPoolList {
	if in == nil {
		return nil
	}
	out := new(SandboxWarmPoolList)
	*out = *in
	if in.Items != nil {
		out.Items = make([]SandboxWarmPool, len(in.Items))
		for i := range in.Items {
			in.Items[i].DeepCopyInto(&out.Items[i])
		}
	}
	return out
}

func (in *SandboxTemplate) DeepCopyObject() runtime.Object     { return in.DeepCopy() }
func (in *SandboxTemplateList) DeepCopyObject() runtime.Object { return in.DeepCopy() }
func (in *SandboxTemplate) DeepCopy() *SandboxTemplate {
	if in == nil {
		return nil
	}
	out := new(SandboxTemplate)
	in.DeepCopyInto(out)
	return out
}
func (in *SandboxTemplate) DeepCopyInto(out *SandboxTemplate) {
	*out = *in
	out.TypeMeta = in.TypeMeta
	in.ObjectMeta.DeepCopyInto(&out.ObjectMeta)
	in.Spec.DeepCopyInto(&out.Spec)
	in.Status.DeepCopyInto(&out.Status)
}
func (in *SandboxTemplateSpec) DeepCopyInto(out *SandboxTemplateSpec) {
	*out = *in
	if in.AllowedHosts != nil {
		out.AllowedHosts = append([]string{}, in.AllowedHosts...)
	}
	if in.ResourceLimits != nil {
		in.ResourceLimits.DeepCopyInto(&out.ResourceLimits)
	}
	if in.Env != nil {
		out.Env = make(map[string]string, len(in.Env))
		for k, v := range in.Env {
			out.Env[k] = v
		}
	}
	if in.Tags != nil {
		out.Tags = append([]string{}, in.Tags...)
	}
	if in.Steps != nil {
		out.Steps = make([]TemplateStep, len(in.Steps))
		for i := range in.Steps {
			in.Steps[i].DeepCopyInto(&out.Steps[i])
		}
	}
}
func (in *TemplateStep) DeepCopyInto(out *TemplateStep) {
	*out = *in
	if in.Args != nil {
		out.Args = append([]string{}, in.Args...)
	}
}
func (in *TemplateStep) DeepCopy() *TemplateStep {
	if in == nil {
		return nil
	}
	out := new(TemplateStep)
	in.DeepCopyInto(out)
	return out
}
func (in *TemplateWorkspace) DeepCopyInto(out *TemplateWorkspace) {
	*out = *in
}
func (in *TemplateWorkspace) DeepCopy() *TemplateWorkspace {
	if in == nil {
		return nil
	}
	out := new(TemplateWorkspace)
	in.DeepCopyInto(out)
	return out
}
func (in *SandboxTemplateStatus) DeepCopyInto(out *SandboxTemplateStatus) {
	*out = *in
	if in.Workspace != nil {
		out.Workspace = in.Workspace.DeepCopy()
	}
	if in.BuiltAt != nil {
		*out.BuiltAt = *in.BuiltAt
	}
}
func (in *SandboxTemplateStatus) DeepCopy() *SandboxTemplateStatus {
	if in == nil {
		return nil
	}
	out := new(SandboxTemplateStatus)
	in.DeepCopyInto(out)
	return out
}
func (in *SandboxTemplateList) DeepCopy() *SandboxTemplateList {
	if in == nil {
		return nil
	}
	out := new(SandboxTemplateList)
	*out = *in
	if in.Items != nil {
		out.Items = make([]SandboxTemplate, len(in.Items))
		for i := range in.Items {
			in.Items[i].DeepCopyInto(&out.Items[i])
		}
	}
	return out
}
func (in *SandboxTemplateBuild) DeepCopyObject() runtime.Object     { return in.DeepCopy() }
func (in *SandboxTemplateBuildList) DeepCopyObject() runtime.Object { return in.DeepCopy() }
func (in *SandboxTemplateBuild) DeepCopy() *SandboxTemplateBuild {
	if in == nil {
		return nil
	}
	out := new(SandboxTemplateBuild)
	in.DeepCopyInto(out)
	return out
}
func (in *SandboxTemplateBuild) DeepCopyInto(out *SandboxTemplateBuild) {
	*out = *in
	out.TypeMeta = in.TypeMeta
	in.ObjectMeta.DeepCopyInto(&out.ObjectMeta)
	in.Spec.DeepCopyInto(&out.Spec)
	in.Status.DeepCopyInto(&out.Status)
}
func (in *SandboxTemplateBuildSpec) DeepCopyInto(out *SandboxTemplateBuildSpec) {
	*out = *in
	if in.Steps != nil {
		out.Steps = make([]TemplateStep, len(in.Steps))
		for i := range in.Steps {
			in.Steps[i].DeepCopyInto(&out.Steps[i])
		}
	}
	if in.Tags != nil {
		out.Tags = append([]string{}, in.Tags...)
	}
	if in.Files != nil {
		out.Files = make([]TemplateFile, len(in.Files))
		copy(out.Files, in.Files)
	}
}
func (in *SandboxTemplateBuildSpec) DeepCopy() *SandboxTemplateBuildSpec {
	if in == nil {
		return nil
	}
	out := new(SandboxTemplateBuildSpec)
	in.DeepCopyInto(out)
	return out
}
func (in *SandboxTemplateBuildStatus) DeepCopyInto(out *SandboxTemplateBuildStatus) {
	*out = *in
	if in.StartedAt != nil {
		*out.StartedAt = *in.StartedAt
	}
	if in.EndedAt != nil {
		*out.EndedAt = *in.EndedAt
	}
}
func (in *SandboxTemplateBuildStatus) DeepCopy() *SandboxTemplateBuildStatus {
	if in == nil {
		return nil
	}
	out := new(SandboxTemplateBuildStatus)
	in.DeepCopyInto(out)
	return out
}
func (in *TemplateFile) DeepCopyInto(out *TemplateFile) {
	*out = *in
}
func (in *TemplateFile) DeepCopy() *TemplateFile {
	if in == nil {
		return nil
	}
	out := new(TemplateFile)
	in.DeepCopyInto(out)
	return out
}
func (in *SandboxTemplateBuildList) DeepCopy() *SandboxTemplateBuildList {
	if in == nil {
		return nil
	}
	out := new(SandboxTemplateBuildList)
	*out = *in
	if in.Items != nil {
		out.Items = make([]SandboxTemplateBuild, len(in.Items))
		for i := range in.Items {
			in.Items[i].DeepCopyInto(&out.Items[i])
		}
	}
	return out
}

// +k8s:deepcopy-gen:interfaces=k8s.io/apimachinery/pkg/runtime.Object

type SandboxTemplateBuildList struct {
	metav1.TypeMeta `json:",inline"`
	metav1.ListMeta `json:"metadata"`
	Items           []SandboxTemplateBuild `json:"items"`
}
