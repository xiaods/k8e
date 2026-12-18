package grpc

import (
	"context"
	"strings"

	sandboxv1 "github.com/xiaods/k8e/pkg/sandboxmatrix/api/v1alpha1"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
)

// templateGVR is the SandboxTemplate CRD the gateway resolves template
// references against (KIP-31 M0). The CRD is the single source of truth, so
// every node resolves a reference identically.
var templateGVR = schema.GroupVersionResource{Group: sandboxAPIGroup, Version: "v1alpha1", Resource: "sandboxtemplates"}

// reservedRuntimeAliases are the KIP-18 runtime-class aliases a templateID
// may name. They are reserved: the alias wins over a template of the same
// name, and the legacy behaviour is unchanged. "base" means the default
// runtime (the SDK default is the literal string 'base').
var reservedRuntimeAliases = map[string]string{
	"gvisor":      "gvisor",
	"kata":        "kata",
	"firecracker": "firecracker",
	"base":        "",
}

// knownRuntimeClasses is the set of RuntimeClass names a template may pin.
var knownRuntimeClasses = map[string]struct{}{
	"gvisor":      {},
	"kata":        {},
	"firecracker": {},
}

// normalizeTemplateRef normalizes an incoming template reference for lookup:
// trim, lowercase, `_` → `-`. Template names may carry `_` (the e2b-alias
// annotation preserves the original spelling); K8s object names
// are DNS-1123 and do not, so a template created as "my-template" is reached
// as "my_template" too (KIP-31 §3).
func normalizeTemplateRef(ref string) string {
	return strings.ReplaceAll(strings.ToLower(strings.TrimSpace(ref)), "_", "-")
}

// resolveRuntimeAlias reports whether a normalized reference is a reserved
// runtime-class alias, and the runtime class it maps to ("" = the default).
// The alias wins over a template of the same name.
func resolveRuntimeAlias(normalized string) (runtimeClass string, isAlias bool) {
	rc, ok := reservedRuntimeAliases[normalized]
	return rc, ok
}

// parseTemplateRef splits a template reference into name and tag. The tag
// comes from the reference ("my-template:v1") or the explicit field; when
// both are present they must agree. A reference may not name a template and
// carry an explicit tag that disagrees with the one in the reference — that
// is a caller bug, not a resolution failure.
func parseTemplateRef(ref, explicitTag string) (name, tag string, err error) {
	ref = strings.TrimSpace(ref)
	if ref == "" {
		return "", "", status.Error(codes.InvalidArgument, "template reference is empty")
	}
	name, tag, found := strings.Cut(ref, ":")
	if !found {
		return name, explicitTag, nil
	}
	if name == "" {
		return "", "", status.Errorf(codes.InvalidArgument, "template reference %q has an empty name", ref)
	}
	if explicitTag != "" && explicitTag != tag {
		return "", "", status.Errorf(codes.InvalidArgument,
			"template reference %q carries tag %q but template_tag is %q", ref, tag, explicitTag)
	}
	return name, tag, nil
}

// resolvedTemplate is the gateway's resolution of a template reference: the
// parameters a session inherits from the SandboxTemplate CRD.
type resolvedTemplate struct {
	// Name is the normalized CRD object name the reference resolved to.
	Name string
	// Ref is the original reference as the caller sent it (used in errors).
	Ref string
	// Tag is the matched tag, "" when the reference was untagged.
	Tag string
	// RuntimeClass is the template's pinned runtime; "" leaves the default.
	RuntimeClass string
	// Image is the template's sandbox image; "" leaves the configured default.
	Image string
	// Env is baked into the session (caller env overrides per key).
	Env map[string]string
	// AllowedHosts is the template's egress allowlist fallback.
	AllowedHosts []string
	// CPU/Memory are the template's resource limits, pod-spec shaped.
	CPU    string
	Memory string
}

// resolveTemplate resolves a template reference for a session create:
// empty and "base" resolve to the default, the reserved runtime-class
// aliases resolve to their runtime, and anything else is looked up in the
// SandboxTemplate CRD — tenant-scoped, normalized, tagged. An unknown
// reference is codes.NotFound with the same "template 'x' not found" dialect
// the gateway has always answered (KIP-31 §3).
func (o *Orchestrator) resolveTemplate(ctx context.Context, ref, explicitTag, tenant string) (*resolvedTemplate, error) {
	if strings.TrimSpace(ref) == "" {
		if strings.TrimSpace(explicitTag) != "" {
			return nil, status.Error(codes.InvalidArgument, "template_tag requires template")
		}
		return nil, nil
	}
	normalized := normalizeTemplateRef(ref)
	if rc, isAlias := resolveRuntimeAlias(normalized); isAlias {
		return &resolvedTemplate{Ref: ref, RuntimeClass: rc}, nil
	}
	name, tag, err := parseTemplateRef(ref, explicitTag)
	if err != nil {
		return nil, err
	}
	obj, found, err := o.lookupSandboxTemplate(ctx, normalizeTemplateRef(name), ref, tenant)
	if err != nil {
		return nil, err
	}
	if !found {
		return nil, status.Errorf(codes.NotFound, "template '%s' not found", ref)
	}
	return o.templateFromUnstructured(obj, ref, tag)
}

// lookupSandboxTemplate finds the SandboxTemplate a reference names: by
// normalized object name or by the e2b-alias annotation (the original E2B
// spelling). Tenant scoping mirrors the Secret convention: a labelled
// template is visible to its own tenant only, an unlabelled one to the
// default tenant only.
func (o *Orchestrator) lookupSandboxTemplate(ctx context.Context, name, ref, tenant string) (*unstructured.Unstructured, bool, error) {
	if tenant == "" {
		tenant = defaultTenantID
	}
	list, err := o.dynamic.Resource(templateGVR).Namespace(o.namespace).List(ctx, metav1.ListOptions{})
	if err != nil {
		if apierrors.IsNotFound(err) {
			return nil, false, nil
		}
		return nil, false, status.Errorf(codes.Internal, "template lookup: %v", err)
	}
	for i := range list.Items {
		obj := &list.Items[i]
		if templateTenantOf(obj) != tenant {
			continue
		}
		if obj.GetName() == name || normalizeTemplateRef(templateAliasOf(obj)) == name {
			return obj, true, nil
		}
	}
	return nil, false, nil
}

// templateTenantOf returns the tenant a template is scoped to; an unlabelled
// template belongs to the default tenant.
func templateTenantOf(obj *unstructured.Unstructured) string {
	labels := obj.GetLabels()
	if labels == nil {
		return defaultTenantID
	}
	if t := strings.TrimSpace(labels[sandboxv1.TemplateTenantLabel]); t != "" {
		return t
	}
	return defaultTenantID
}

// templateAliasOf returns the original E2B spelling a template was created
// under, if any.
func templateAliasOf(obj *unstructured.Unstructured) string {
	ann := obj.GetAnnotations()
	if ann == nil {
		return ""
	}
	return ann[sandboxv1.TemplateAliasAnnotation]
}

// templateFromUnstructured validates a SandboxTemplate CRD and extracts the
// parameters a session inherits from it. A template with an unknown runtime
// class or an env that fails the session env rules fails closed here rather
// than producing a pod that can never schedule (KIP-31 §8).
func (o *Orchestrator) templateFromUnstructured(obj *unstructured.Unstructured, ref, tag string) (*resolvedTemplate, error) {
	res := &resolvedTemplate{
		Name: obj.GetName(),
		Ref:  ref,
		Tag:  tag,
	}
	if rc, _, _ := unstructured.NestedString(obj.Object, "spec", "runtimeClass"); rc != "" {
		// The configured allowlist decides (KIP-31): a template pinning a
		// runtime the operator excluded is refused here rather than producing
		// a pod that can never schedule.
		if !o.runtimeClassAllowed(rc) {
			return nil, status.Errorf(codes.InvalidArgument,
				"template '%s': runtime class %q is not allowed (allowed: %s)", ref, rc, o.allowedRuntimesString())
		}
		res.RuntimeClass = rc
	}
	if img, _, _ := unstructured.NestedString(obj.Object, "spec", "image"); img != "" {
		res.Image = img
	}
	env, _, _ := unstructured.NestedStringMap(obj.Object, "spec", "env")
	if len(env) > 0 {
		if err := validateSessionEnv(env); err != nil {
			return nil, status.Errorf(codes.InvalidArgument, "template '%s' env: %v", ref, err)
		}
		res.Env = env
	}
	if hosts, _, _ := unstructured.NestedStringSlice(obj.Object, "spec", "allowedHosts"); len(hosts) > 0 {
		res.AllowedHosts = hosts
	}
	res.CPU, res.Memory = templateResourceLimits(obj)
	if tag != "" {
		tags, _, _ := unstructured.NestedStringSlice(obj.Object, "spec", "tags")
		if !containsString(tags, tag) {
			return nil, status.Errorf(codes.NotFound, "template '%s' not found", ref)
		}
	}
	return res, nil
}

// templateResourceLimits reads the template's cpu/memory limits in the
// pod-spec string shape SandboxPodSpec takes ("500m" / "512Mi").
func templateResourceLimits(obj *unstructured.Unstructured) (cpu, memory string) {
	cpu, _, _ = unstructured.NestedString(obj.Object, "spec", "resourceLimits", "cpu")
	memory, _, _ = unstructured.NestedString(obj.Object, "spec", "resourceLimits", "memory")
	return cpu, memory
}

// mergeTemplateEnv bakes the template env into the session env; an explicit
// caller env wins per key, so a caller can always override the template.
func mergeTemplateEnv(templateEnv, reqEnv map[string]string) map[string]string {
	if len(templateEnv) == 0 {
		return reqEnv
	}
	merged := make(map[string]string, len(templateEnv)+len(reqEnv))
	for k, v := range templateEnv {
		merged[k] = v
	}
	for k, v := range reqEnv {
		merged[k] = v
	}
	return merged
}
