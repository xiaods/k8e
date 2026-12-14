package e2b

import (
	"context"
	"encoding/json"
	"net/http"
	"strings"

	"github.com/gorilla/mux"

	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/client-go/dynamic"

	sandboxv1 "github.com/xiaods/k8e/pkg/sandboxmatrix/api/v1alpha1"
)

// templateGVR is the SandboxTemplate CRD the registry endpoints read
// (KIP-31 M0: GET /v2/templates, GET /templates/aliases/{alias}).
var templateGVR = schema.GroupVersionResource{
	Group:    "k8e.sh",
	Version:  "v1alpha1",
	Resource: "sandboxtemplates",
}

// TemplateInfo is the read view of a SandboxTemplate the registry endpoints
// serve. It is deliberately small: the fields an E2B client can act on.
type TemplateInfo struct {
	// Name is the template's E2B spelling (the alias annotation when set,
	// else the object name).
	Name string `json:"name"`
	// Image is the sandbox image sessions created from it run.
	Image string `json:"image,omitempty"`
	// RuntimeClass is the pinned runtime (gvisor / kata / firecracker).
	RuntimeClass string `json:"runtimeClass,omitempty"`
	// Tags are the version labels ("name:tag" references match them).
	Tags []string `json:"tags,omitempty"`
	// Phase mirrors status.phase (Ready | Building | Error; empty for
	// hand-written M0 templates).
	Phase string `json:"phase,omitempty"`
}

// TemplateRegistry is the template registry the E2B registry endpoints
// serve. It is tenant-scoped like every other E2B surface.
type TemplateRegistry interface {
	// ListTemplates lists the templates visible to the tenant.
	ListTemplates(ctx context.Context, tenant string) ([]TemplateInfo, error)
	// TemplateByAlias reports the template an alias (E2B template name)
	// resolves to, whether it exists, and any error.
	TemplateByAlias(ctx context.Context, alias, tenant string) (TemplateInfo, bool, error)
	// DeleteTemplate removes the template an alias names (KIP-31 M4
	// lifecycle slice) and reports whether it existed. Build records are
	// historical and survive the delete.
	DeleteTemplate(ctx context.Context, alias, tenant string) (bool, error)
}

// crdTemplateRegistry reads SandboxTemplate CRDs through the dynamic client.
// The CRD is the single source of truth, so every control-plane node answers
// identically — the same multi-node consistency rule as the CRD state store.
type crdTemplateRegistry struct {
	dyn       dynamic.Interface
	namespace string
}

// NewTemplateRegistry builds a CRD-backed template registry (exported for
// the embedded k8e-server and the e2b-server CLI). namespace defaults to
// sandbox-matrix.
func NewTemplateRegistry(dyn dynamic.Interface, namespace string) TemplateRegistry {
	if namespace == "" {
		namespace = "sandbox-matrix"
	}
	return &crdTemplateRegistry{dyn: dyn, namespace: namespace}
}

// TemplateRegistryOptions describes how to build the template registry.
type TemplateRegistryOptions struct {
	// Kubeconfig is the path to the kubeconfig used to reach the cluster.
	// Empty means the in-cluster config or the default resolution rules.
	Kubeconfig string
	// Namespace is the namespace holding the SandboxTemplate CRDs. Empty
	// means DefaultNamespace.
	Namespace string
}

// NewTemplateRegistryFromConfig builds a template registry from a kubeconfig.
func NewTemplateRegistryFromConfig(opts TemplateRegistryOptions) (TemplateRegistry, error) {
	restConfig, err := restConfigFromKubeconfig(opts.Kubeconfig)
	if err != nil {
		return nil, err
	}
	dyn, err := dynamic.NewForConfig(restConfig)
	if err != nil {
		return nil, err
	}
	return NewTemplateRegistry(dyn, opts.Namespace), nil
}

// ListTemplates lists the templates visible to the tenant. Scoping mirrors
// the Secret convention: a labelled template is visible to its own tenant,
// an unlabelled one to the default tenant only.
func (r *crdTemplateRegistry) ListTemplates(ctx context.Context, tenant string) ([]TemplateInfo, error) {
	if tenant == "" {
		tenant = "default"
	}
	list, err := r.dyn.Resource(templateGVR).Namespace(r.namespace).List(ctx, metav1.ListOptions{})
	if err != nil {
		if apierrors.IsNotFound(err) {
			return nil, nil
		}
		return nil, err
	}
	out := make([]TemplateInfo, 0, len(list.Items))
	for i := range list.Items {
		obj := &list.Items[i]
		if templateTenantOf(obj) != tenant {
			continue
		}
		out = append(out, templateInfoOf(obj))
	}
	return out, nil
}

// TemplateByAlias resolves an alias (E2B template name) to its template,
// normalizing like the gateway resolver does (trim, lowercase, `_` → `-`),
// matching the object name or the e2b-alias annotation.
func (r *crdTemplateRegistry) TemplateByAlias(ctx context.Context, alias, tenant string) (TemplateInfo, bool, error) {
	if tenant == "" {
		tenant = "default"
	}
	normalized := normalizeAlias(alias)
	list, err := r.dyn.Resource(templateGVR).Namespace(r.namespace).List(ctx, metav1.ListOptions{})
	if err != nil {
		if apierrors.IsNotFound(err) {
			return TemplateInfo{}, false, nil
		}
		return TemplateInfo{}, false, err
	}
	for i := range list.Items {
		obj := &list.Items[i]
		if templateTenantOf(obj) != tenant {
			continue
		}
		if obj.GetName() == normalized || normalizeAlias(templateAliasOf(obj)) == normalized {
			return templateInfoOf(obj), true, nil
		}
	}
	return TemplateInfo{}, false, nil
}

// DeleteTemplate removes the SandboxTemplate an alias names, scoped to the
// tenant (KIP-31 M4 lifecycle slice). Resolution matches the read path:
// normalized object name or the e2b-alias annotation. Build records are
// historical and survive the delete.
func (r *crdTemplateRegistry) DeleteTemplate(ctx context.Context, alias, tenant string) (bool, error) {
	if tenant == "" {
		tenant = "default"
	}
	normalized := normalizeAlias(alias)
	list, err := r.dyn.Resource(templateGVR).Namespace(r.namespace).List(ctx, metav1.ListOptions{})
	if err != nil {
		if apierrors.IsNotFound(err) {
			return false, nil
		}
		return false, err
	}
	for i := range list.Items {
		obj := &list.Items[i]
		if templateTenantOf(obj) != tenant {
			continue
		}
		if obj.GetName() == normalized || normalizeAlias(templateAliasOf(obj)) == normalized {
			if err := r.dyn.Resource(templateGVR).Namespace(r.namespace).Delete(ctx, obj.GetName(), metav1.DeleteOptions{}); err != nil {
				return false, err
			}
			return true, nil
		}
	}
	return false, nil
}

func templateInfoOf(obj *unstructured.Unstructured) TemplateInfo {
	info := TemplateInfo{
		Name:  obj.GetName(),
		Phase: str(obj, "status", "phase"),
	}
	if alias := templateAliasOf(obj); alias != "" {
		info.Name = alias
	}
	info.Image = str(obj, "spec", "image")
	info.RuntimeClass = str(obj, "spec", "runtimeClass")
	if tags, found, _ := unstructured.NestedStringSlice(obj.Object, "spec", "tags"); found {
		info.Tags = tags
	}
	return info
}

func str(obj *unstructured.Unstructured, fields ...string) string {
	s, _, _ := unstructured.NestedString(obj.Object, fields...)
	return s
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

// templateTenantOf returns the tenant a template is scoped to; an unlabelled
// template belongs to the default tenant.
func templateTenantOf(obj *unstructured.Unstructured) string {
	labels := obj.GetLabels()
	if labels == nil {
		return "default"
	}
	if t := strings.TrimSpace(labels[sandboxv1.TemplateTenantLabel]); t != "" {
		return t
	}
	return "default"
}

func normalizeAlias(alias string) string {
	return strings.ReplaceAll(strings.ToLower(strings.TrimSpace(alias)), "_", "-")
}

// normalizeTemplateID normalizes a template reference for the
// same-template comparison behind template replacement (KIP-31 replacement
// addendum): trim, lowercase, `_` → `-`, tag stripped — "my-template:v1"
// names the same template as "my-template".
func normalizeTemplateID(ref string) string {
	name, _, _ := strings.Cut(strings.TrimSpace(ref), ":")
	return normalizeAlias(name)
}

// handleListTemplates implements GET /v2/templates (KIP-31 M0): the
// templates visible to the authenticated tenant, in the control plane's
// {code, message} error dialect.
func (s *Server) handleListTemplates(w http.ResponseWriter, r *http.Request) {
	if s.templates == nil {
		s.writeControlError(w, apiError(http.StatusServiceUnavailable, "template registry unavailable"))
		return
	}
	templates, err := s.templates.ListTemplates(r.Context(), tenantFromContext(r.Context()))
	if err != nil {
		s.writeControlError(w, apiError(http.StatusInternalServerError, "list templates: "+err.Error()))
		return
	}
	if templates == nil {
		templates = []TemplateInfo{}
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusOK)
	_ = json.NewEncoder(w).Encode(templates)
}

// handleTemplateAlias implements GET /templates/aliases/{alias} — E2B's
// Template.exists: 200 when the name is taken, 404 when it is free.
func (s *Server) handleTemplateAlias(w http.ResponseWriter, r *http.Request) {
	alias := mux.Vars(r)["alias"]
	if s.templates == nil {
		s.writeControlError(w, apiError(http.StatusServiceUnavailable, "template registry unavailable"))
		return
	}
	info, taken, err := s.templates.TemplateByAlias(r.Context(), alias, tenantFromContext(r.Context()))
	if err != nil {
		s.writeControlError(w, apiError(http.StatusInternalServerError, "template alias lookup: "+err.Error()))
		return
	}
	if !taken {
		s.writeControlError(w, apiError(http.StatusNotFound, "template alias '"+alias+"' is available"))
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusOK)
	_ = json.NewEncoder(w).Encode(info)
}

// handleDeleteTemplate implements DELETE /v2/templates/{templateID} — the
// KIP-31 M4 lifecycle slice the `k8e-sandbox-cli template rm` command
// drives. Tenant-scoped like every other template surface: a template that
// belongs to another tenant is indistinguishable from a missing one (404).
func (s *Server) handleDeleteTemplate(w http.ResponseWriter, r *http.Request) {
	templateID := mux.Vars(r)["templateID"]
	if s.templates == nil {
		s.writeControlError(w, apiError(http.StatusServiceUnavailable, "template registry unavailable"))
		return
	}
	deleted, err := s.templates.DeleteTemplate(r.Context(), templateID, tenantFromContext(r.Context()))
	if err != nil {
		s.writeControlError(w, apiError(http.StatusInternalServerError, "delete template: "+err.Error()))
		return
	}
	if !deleted {
		s.writeControlError(w, apiError(http.StatusNotFound, "template '"+templateID+"' not found"))
		return
	}
	w.WriteHeader(http.StatusNoContent)
}
