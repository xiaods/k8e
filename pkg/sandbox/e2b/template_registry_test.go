package e2b

import (
	"context"
	"encoding/json"
	"net/http"
	"strings"
	"testing"
)

// fakeTemplateRegistry is an in-memory TemplateRegistry for the endpoint
// tests; it records the tenant it was asked about.
type fakeTemplateRegistry struct {
	templates []TemplateInfo
	byAlias   map[string]TemplateInfo
	tenants   []string
	listErr   error
	deleted   []string
}

func (f *fakeTemplateRegistry) ListTemplates(ctx context.Context, tenant string) ([]TemplateInfo, error) {
	f.tenants = append(f.tenants, tenant)
	if f.listErr != nil {
		return nil, f.listErr
	}
	return f.templates, nil
}

func (f *fakeTemplateRegistry) TemplateByAlias(ctx context.Context, alias, tenant string) (TemplateInfo, bool, error) {
	f.tenants = append(f.tenants, tenant)
	info, ok := f.byAlias[alias]
	return info, ok, nil
}

func (f *fakeTemplateRegistry) DeleteTemplate(ctx context.Context, alias, tenant string) (bool, error) {
	f.tenants = append(f.tenants, tenant)
	if _, ok := f.byAlias[alias]; !ok {
		return false, nil
	}
	delete(f.byAlias, alias)
	f.deleted = append(f.deleted, alias)
	return true, nil
}

// TestControlCreateForwardsTemplate pins the KIP-31 M0 forwarding: a
// non-alias templateID reaches the gateway as Template, a reserved
// runtime-class alias stays RuntimeClass, and unknown names keep the 404
// dialect.
func TestControlCreateForwardsTemplate(t *testing.T) {
	gw := newFakeGateway()
	gw.templates["my-template"] = true
	_, ts := testServer(t, gw)

	resp := controlReq(t, ts, "POST", "/sandboxes", map[string]any{"templateID": "my-template"})
	if resp.StatusCode != http.StatusCreated {
		t.Fatalf("template create: %d: %s", resp.StatusCode, readBody(t, resp))
	}
	if len(gw.created) != 1 || gw.created[0].GetTemplate() != "my-template" {
		t.Fatalf("template not forwarded: %+v", gw.created)
	}
	if gw.created[0].GetRuntimeClass() != "" {
		t.Fatalf("template create must not set RuntimeClass, got %q", gw.created[0].GetRuntimeClass())
	}

	// The create view reports the reference (KIP-31 §6.3).
	var view map[string]any
	_ = json.Unmarshal([]byte(readBody(t, resp)), &view)
	if view["templateID"] != "my-template" {
		t.Fatalf("create view templateID: got %v, want my-template", view["templateID"])
	}
}

func TestControlCreateAliasStaysRuntimeClass(t *testing.T) {
	gw := newFakeGateway()
	_, ts := testServer(t, gw)
	resp := controlReq(t, ts, "POST", "/sandboxes", map[string]any{"templateID": "gvisor"})
	if resp.StatusCode != http.StatusCreated {
		t.Fatalf("alias create: %d: %s", resp.StatusCode, readBody(t, resp))
	}
	if len(gw.created) != 1 || gw.created[0].GetRuntimeClass() != "gvisor" || gw.created[0].GetTemplate() != "" {
		t.Fatalf("alias must stay on RuntimeClass: %+v", gw.created)
	}
}

func TestControlCreateUnknownTemplate404(t *testing.T) {
	_, ts := testServer(t, newFakeGateway())
	resp := controlReq(t, ts, "POST", "/sandboxes", map[string]any{"templateID": "never-registered"})
	if resp.StatusCode != http.StatusNotFound {
		t.Fatalf("unknown template should 404, got %d: %s", resp.StatusCode, readBody(t, resp))
	}
	var errBody map[string]any
	_ = json.Unmarshal([]byte(readBody(t, resp)), &errBody)
	if errBody["message"] != "template 'never-registered' not found" {
		t.Fatalf("404 dialect changed: %v", errBody)
	}
}

func TestTemplatesList(t *testing.T) {
	reg := &fakeTemplateRegistry{templates: []TemplateInfo{
		{Name: "my-template", Image: "reg.example.com/tpl:2", RuntimeClass: "kata", Tags: []string{"v1"}},
	}}
	gw := newFakeGateway()
	s, ts := testServer(t, gw)
	s.templates = reg

	resp := controlReq(t, ts, "GET", "/v2/templates", nil)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("list: %d: %s", resp.StatusCode, readBody(t, resp))
	}
	var out []map[string]any
	_ = json.Unmarshal([]byte(readBody(t, resp)), &out)
	if len(out) != 1 || out[0]["name"] != "my-template" || out[0]["runtimeClass"] != "kata" {
		t.Fatalf("list body: %v", out)
	}
	if len(reg.tenants) != 1 || reg.tenants[0] != "" {
		t.Fatalf("list must be tenant-scoped, got %v", reg.tenants)
	}
}

func TestTemplatesListTenantScoped(t *testing.T) {
	reg := &fakeTemplateRegistry{}
	s, ts := testServer(t, newFakeGateway())
	s.templates = reg
	s.ReplaceAPIKeysWithTenants([]string{"test-key"}, map[string]string{"test-key": "tenant-a"})

	controlReq(t, ts, "GET", "/v2/templates", nil)
	if len(reg.tenants) != 1 || reg.tenants[0] != "tenant-a" {
		t.Fatalf("tenant-bound key must scope the list, got %v", reg.tenants)
	}
}

func TestTemplatesListNoRegistry(t *testing.T) {
	_, ts := testServer(t, newFakeGateway())
	resp := controlReq(t, ts, "GET", "/v2/templates", nil)
	if resp.StatusCode != http.StatusServiceUnavailable {
		t.Fatalf("nil registry should 503, got %d: %s", resp.StatusCode, readBody(t, resp))
	}
}

func TestTemplateAlias(t *testing.T) {
	reg := &fakeTemplateRegistry{byAlias: map[string]TemplateInfo{
		"my-template": {Name: "my-template", Image: "reg.example.com/tpl:2"},
	}}
	s, ts := testServer(t, newFakeGateway())
	s.templates = reg

	taken := controlReq(t, ts, "GET", "/templates/aliases/my-template", nil)
	if taken.StatusCode != http.StatusOK {
		t.Fatalf("taken alias should 200, got %d: %s", taken.StatusCode, readBody(t, taken))
	}
	free := controlReq(t, ts, "GET", "/templates/aliases/never-used", nil)
	if free.StatusCode != http.StatusNotFound {
		t.Fatalf("free alias should 404, got %d: %s", free.StatusCode, readBody(t, free))
	}
	var errBody map[string]any
	_ = json.Unmarshal([]byte(readBody(t, free)), &errBody)
	if !strings.Contains(errBody["message"].(string), "available") {
		t.Fatalf("free-alias message: %v", errBody)
	}
}

// TestTemplateDelete tables the KIP-31 M4 delete endpoint: an existing
// template is removed (204), a missing one is 404, and the delete is
// tenant-scoped (the registry sees the caller's tenant).
func TestTemplateDelete(t *testing.T) {
	reg := &fakeTemplateRegistry{byAlias: map[string]TemplateInfo{
		"my-template": {Name: "my-template"},
	}}
	s, ts := testServer(t, newFakeGateway())
	s.templates = reg
	s.ReplaceAPIKeysWithTenants([]string{"test-key"}, map[string]string{"test-key": "tenant-a"})

	gone := controlReq(t, ts, "DELETE", "/v2/templates/my-template", nil)
	if gone.StatusCode != http.StatusNoContent {
		t.Fatalf("delete existing should 204, got %d: %s", gone.StatusCode, readBody(t, gone))
	}
	if len(reg.deleted) != 1 || reg.deleted[0] != "my-template" {
		t.Fatalf("registry deleted = %v", reg.deleted)
	}
	if len(reg.tenants) != 1 || reg.tenants[0] != "tenant-a" {
		t.Fatalf("delete must be tenant-scoped, got %v", reg.tenants)
	}

	missing := controlReq(t, ts, "DELETE", "/v2/templates/my-template", nil)
	if missing.StatusCode != http.StatusNotFound {
		t.Fatalf("delete missing should 404, got %d: %s", missing.StatusCode, readBody(t, missing))
	}
}

func TestTemplateDeleteNoRegistry(t *testing.T) {
	_, ts := testServer(t, newFakeGateway())
	resp := controlReq(t, ts, "DELETE", "/v2/templates/my-template", nil)
	if resp.StatusCode != http.StatusServiceUnavailable {
		t.Fatalf("nil registry should 503, got %d: %s", resp.StatusCode, readBody(t, resp))
	}
}
