package grpc

import (
	"context"
	"fmt"
	"strconv"
	"strings"
	"time"

	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	unstructured "k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"

	sandboxv1 "github.com/xiaods/k8e/pkg/sandboxmatrix/api/v1alpha1"
	pb "github.com/xiaods/k8e/pkg/sandboxmatrix/grpc/pb/sandbox/v1"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

// KIP-24 service exposure via the k8e API Gateway: an in-pod service port is
// made reachable through the Cilium Gateway API (HTTPRoute :80/:443 → the
// gateway's HTTP expose proxy → http://<podIP>:<port>). No inbound exposure
// of the pod: the expose proxy (same process as the gRPC gateway) proxies to
// the pod's cluster IP, and the per-session CNP gains an ingress rule
// allowing the gateway/sandbox-http to the exposed port.
//
// Design: docs/kip-24-sandbox-service-exposure.md

// ExposedEntry is one live gateway-proxied exposure for a session.
type ExposedEntry struct {
	Port      int
	Host      string // in-pod listen address recorded at expose time (informational)
	URL       string // public gateway URL
	StartedAt time.Time
}

// exposeURLPath is the gateway HTTP reverse-proxy route prefix (Gateway-API
// fronted). Full URL: <gateway-base>/k8e/expose/<session>/<port>/
const exposeURLPath = "/k8e/expose/%s/%d/"

// exposedPortsAnnotation persists the exposed port list on the session CRD
// so exposures survive a gateway restart (same recovery model as the
// background-runs annotation, KIP-16 M6).
const exposedPortsAnnotation = "sandbox.k8e.io/exposed-ports"

// ExposeService registers an in-pod service port for gateway proxying and
// re-applies the session CNP so the gateway/sandbox-http may reach the port.
// Idempotent: exposing the same port twice returns the existing URL.
//
// baseURL is the public gateway base (e.g. http://gw.example.com) the caller
// will use to reach the exposed service; the server supplies it from its
// advertised hostname.
func (o *Orchestrator) ExposeService(ctx context.Context, sessionID string, port int32, host, baseURL string) (*pb.ExposeServiceResponse, error) {
	if port <= 0 || port > 65535 {
		return nil, status.Errorf(codes.InvalidArgument, "port must be in [1, 65535]")
	}
	if host == "" {
		host = "127.0.0.1"
	}

	// Authorize before the idempotent fast path: without this, a caller from
	// another tenant could retrieve an existing exposure URL by session ID and
	// port. getSession enforces the tenant binding (and returns NotFound for a
	// session the caller may not see).
	session, err := o.getSession(ctx, sessionID)
	if err != nil {
		return nil, status.Errorf(codes.NotFound, "session %s not found", sessionID)
	}

	// Idempotent fast path: the port is already exposed for this session.
	o.exposeMu.Lock()
	for _, e := range o.exposed[sessionID] {
		if e.Port == int(port) {
			resp := &pb.ExposeServiceResponse{Url: e.URL}
			o.exposeMu.Unlock()
			return resp, nil
		}
	}
	o.exposeMu.Unlock()

	url := fmt.Sprintf("%s%s", baseURL, fmt.Sprintf(exposeURLPath, sessionID, port))
	entry := &ExposedEntry{Port: int(port), Host: host, URL: url, StartedAt: time.Now()}
	o.exposeMu.Lock()
	o.exposed[sessionID] = append(o.exposed[sessionID], entry)
	o.exposeMu.Unlock()

	// Allow gateway/sandbox-http ingress to the exposed port on the CNP.
	if err := o.applySessionCNP(ctx, session); err != nil {
		// Roll the registry entry back so a failed CNP apply never leaves a
		// half-exposed port that the proxy route will 404 on.
		o.removeExposed(sessionID, int(port))
		return nil, status.Errorf(codes.Internal, "expose: apply CNP: %v", err)
	}
	o.persistExposedPorts(ctx, session)
	return &pb.ExposeServiceResponse{Url: url}, nil
}

// removeExposed deletes one port from a session's registry (no-op when absent).
func (o *Orchestrator) removeExposed(sessionID string, port int) {
	o.exposeMu.Lock()
	defer o.exposeMu.Unlock()
	entries := o.exposed[sessionID]
	rest := entries[:0]
	for _, e := range entries {
		if e.Port != port {
			rest = append(rest, e)
		}
	}
	if len(rest) == 0 {
		delete(o.exposed, sessionID)
	} else {
		o.exposed[sessionID] = rest
	}
}

// UnexposeService removes the gateway proxy registration for a port and
// re-applies the CNP without it. Idempotent: unexposing a port that is not
// exposed returns ok=false without error.
func (o *Orchestrator) UnexposeService(ctx context.Context, sessionID string, port int32) (*pb.UnexposeServiceResponse, error) {
	// Authorize before touching the registry: a caller from another tenant must
	// not be able to clear that tenant's exposure. A session the caller may not
	// see reports ok=false, indistinguishable from "not exposed".
	if _, err := o.getSession(ctx, sessionID); err != nil {
		return &pb.UnexposeServiceResponse{Ok: false}, nil
	}
	o.exposeMu.Lock()
	_, found := o.findExposedLocked(sessionID, int(port))
	o.exposeMu.Unlock()
	if !found {
		return &pb.UnexposeServiceResponse{Ok: false}, nil
	}
	o.removeExposed(sessionID, int(port))

	if session, err := o.getSession(ctx, sessionID); err == nil {
		if err := o.applySessionCNP(ctx, session); err != nil {
			return nil, status.Errorf(codes.Internal, "unexpose: apply CNP: %v", err)
		}
		o.persistExposedPorts(ctx, session)
	}
	return &pb.UnexposeServiceResponse{Ok: true}, nil
}

func (o *Orchestrator) findExposedLocked(sessionID string, port int) (*ExposedEntry, bool) {
	for _, e := range o.exposed[sessionID] {
		if e.Port == port {
			return e, true
		}
	}
	return nil, false
}

// ListExposed returns the current exposures for a session. Entries whose
// session is gone are pruned.
func (o *Orchestrator) ListExposed(ctx context.Context, sessionID string) (*pb.ListExposedResponse, error) {
	// Authorize before reading the registry: a caller from another tenant must
	// not be able to observe (or clear) that tenant's exposures.
	if _, err := o.getSession(ctx, sessionID); err != nil {
		// Prune only when the session is truly gone. A cross-tenant caller must
		// not be able to clear another tenant's exposure, so check existence
		// without the tenant gate before deleting.
		if _, rawErr := o.getSessionRaw(ctx, sessionID); rawErr != nil {
			o.exposeMu.Lock()
			delete(o.exposed, sessionID)
			o.exposeMu.Unlock()
		}
		return &pb.ListExposedResponse{}, nil
	}

	o.exposeMu.Lock()
	entries := append([]*ExposedEntry(nil), o.exposed[sessionID]...)
	o.exposeMu.Unlock()

	services := make([]*pb.ExposedService, 0, len(entries))
	for _, e := range entries {
		services = append(services, &pb.ExposedService{
			Port:      int32(e.Port),
			Url:       e.URL,
			Host:      e.Host,
			StartedAt: e.StartedAt.Unix(),
		})
	}
	return &pb.ListExposedResponse{Services: services}, nil
}

// UpdateAllowedHosts replaces the session's egress allowlist and re-applies
// the per-session CNP so the change is live (FQDN mode) / declared (default
// world-443 mode). Empty list clears the override (falls back to matrix
// defaults on the next create). Existing exposed ports are preserved.
func (o *Orchestrator) UpdateAllowedHosts(ctx context.Context, sessionID string, hosts []string) ([]string, error) {
	session, err := o.getSession(ctx, sessionID)
	if err != nil {
		return nil, err
	}
	session.Spec.AllowedHosts = hosts
	o.updateSession(ctx, session)
	if err := o.applySessionCNP(ctx, session); err != nil {
		return nil, status.Errorf(codes.Internal, "update allowed hosts: apply CNP: %v", err)
	}
	return hosts, nil
}

// persistExposedPorts writes the current exposed-port list to the session
// annotation so a gateway restart can restore the registry.
func (o *Orchestrator) persistExposedPorts(ctx context.Context, session *sandboxv1.SandboxSession) {
	o.exposeMu.Lock()
	var ports []string
	for _, e := range o.exposed[session.Name] {
		ports = append(ports, fmt.Sprintf("%d", e.Port))
	}
	o.exposeMu.Unlock()

	if session.Annotations == nil {
		session.Annotations = map[string]string{}
	}
	session.Annotations[exposedPortsAnnotation] = strings.Join(ports, ",")
	o.updateSession(ctx, session)
}

// RestoreExposedRegistry rebuilds the in-memory expose registry from the
// exposed-ports annotations at gateway startup (call once before serving).
func (o *Orchestrator) RestoreExposedRegistry(ctx context.Context, namespace string) {
	sessions, err := o.dynamic.Resource(sessionGVR).Namespace(namespace).List(ctx, metav1.ListOptions{})
	if err != nil || len(sessions.Items) == 0 {
		return
	}
	for _, item := range sessions.Items {
		raw, _, _ := unstructured.NestedString(item.Object, "metadata", "annotations", exposedPortsAnnotation)
		if raw == "" {
			continue
		}
		var ports []int32
		for _, p := range strings.Split(raw, ",") {
			// ParseUint(…, 16) bounds the value to [0, 65535], so the int32
			// conversion is lossless (no signedness truncation).
			if v, err := strconv.ParseUint(strings.TrimSpace(p), 10, 16); err == nil && v > 0 {
				ports = append(ports, int32(v))
			}
		}
		if len(ports) == 0 {
			continue
		}
		sid := item.GetName()
		base := o.exposeURLBase
		if base == "" {
			base = "http://localhost"
		}
		entries := make([]*ExposedEntry, 0, len(ports))
		for _, p := range ports {
			entries = append(entries, &ExposedEntry{
				Port:      int(p),
				URL:       fmt.Sprintf("%s%s", base, fmt.Sprintf(exposeURLPath, sid, p)),
				StartedAt: time.Now(),
			})
		}
		o.exposeMu.Lock()
		o.exposed[sid] = entries
		o.exposeMu.Unlock()
	}
}

// applySessionCNP rebuilds and applies the session CNP including any exposed
// service ports (gateway/sandbox-http ingress) plus the session's allowedHosts
// egress. Central chokepoint so expose/unexpose/allow-hosts never clobber
// each other.
func (o *Orchestrator) applySessionCNP(ctx context.Context, session *sandboxv1.SandboxSession) error {
	o.exposeMu.Lock()
	var ports []int32
	for _, e := range o.exposed[session.Name] {
		ports = append(ports, int32(e.Port))
	}
	o.exposeMu.Unlock()

	obj := buildSessionCNPExposed(session, o.fqdnEnabled(), ports)
	name := fmt.Sprintf("sandbox-session-%s", session.Name)
	existing, err := o.dynamic.Resource(cnpGVR).Namespace(session.Namespace).Get(ctx, name, metav1.GetOptions{})
	if apierrors.IsNotFound(err) {
		_, err = o.dynamic.Resource(cnpGVR).Namespace(session.Namespace).Create(ctx, obj, metav1.CreateOptions{})
		return err
	}
	if err != nil {
		return err
	}
	// The live API server enforces optimistic concurrency: an Update must
	// carry the resourceVersion of the object it replaces (E2E regression:
	// "metadata.resourceVersion: Invalid value: 0").
	obj.SetResourceVersion(existing.GetResourceVersion())
	_, err = o.dynamic.Resource(cnpGVR).Namespace(session.Namespace).Update(ctx, obj, metav1.UpdateOptions{})
	return err
}
