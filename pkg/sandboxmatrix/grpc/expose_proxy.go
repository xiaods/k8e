package grpc

import (
	"context"
	"fmt"
	"net/http"
	"net/http/httputil"
	"net/url"
	"strconv"
	"strings"
	"time"

	"github.com/sirupsen/logrus"
	pb "github.com/xiaods/k8e/pkg/sandboxmatrix/grpc/pb/sandbox/v1"
)

// KIP-24 expose reverse proxy: the gateway process serves
// /k8e/expose/<session>/<port>[/path...] on its HTTP listener
// (--sandbox-http-listen, default 0.0.0.0:3676), fronted by the Cilium
// Gateway API (HTTPRoute :80/:443), so an exposed in-pod service is
// reachable at http(s)://<gateway>/k8e/expose/<session>/<port>/.
//
// The proxy calls this process's own gRPC methods in-process (ListExposed
// for authorization, GetSession for the pod IP) — no self-dial.
//
// Authorization: the port must be registered in the expose registry
// (populated by `k8e sandbox expose` / the dsh plugin). Only then is the
// request proxied to http://<podIP>:<port>.
func (s *Server) handleExposeProxy(w http.ResponseWriter, r *http.Request) {
	rest := strings.TrimPrefix(r.URL.Path, "/k8e/expose/")
	parts := strings.SplitN(rest, "/", 3)
	if len(parts) < 2 {
		http.Error(w, "usage: /k8e/expose/<session>/<port>[/path...]", http.StatusBadRequest)
		return
	}
	sessionID := parts[0]
	port, err := strconv.Atoi(parts[1])
	if err != nil || port <= 0 || port > 65535 {
		http.Error(w, "invalid port", http.StatusBadRequest)
		return
	}

	// Authorization: the port must be currently exposed for this session.
	ctx, cancel := context.WithTimeout(r.Context(), 10*time.Second)
	defer cancel()
	listed, err := s.ListExposed(ctx, &pb.ListExposedRequest{SessionId: sessionID})
	if err != nil {
		// Surface the real cause: this page is exactly where a stale gateway
		// or an auth failure shows up first.
		logrus.Warnf("k8e expose proxy %s/%d: ListExposed failed: %v", sessionID, port, err)
		http.Error(w, fmt.Sprintf("gateway unreachable: %v", err), http.StatusBadGateway)
		return
	}
	exposed := false
	for _, svc := range listed.Services {
		if int(svc.Port) == port {
			exposed = true
			break
		}
	}
	if !exposed {
		http.Error(w, fmt.Sprintf("port %d not exposed for session %s", port, sessionID), http.StatusNotFound)
		return
	}

	// Resolve the sandbox pod IP via the gateway (the same backfilling
	// GetSession the RPC surface serves).
	sess, err := s.GetSession(ctx, &pb.GetSessionRequest{SessionId: sessionID})
	if err != nil {
		logrus.Warnf("k8e expose proxy %s/%d: GetSession failed: %v", sessionID, port, err)
		http.Error(w, fmt.Sprintf("session unreachable: %v", err), http.StatusServiceUnavailable)
		return
	}
	if sess.PodIp == "" {
		http.Error(w, "session has no pod IP yet", http.StatusServiceUnavailable)
		return
	}

	target := &url.URL{Scheme: "http", Host: fmt.Sprintf("%s:%d", sess.PodIp, port)}
	suffix := "/"
	if len(parts) > 2 && parts[2] != "" {
		suffix = "/" + parts[2]
	}
	proxy := httputil.NewSingleHostReverseProxy(target)
	originalHost := r.Host
	proxy.Director = func(req *http.Request) {
		req.URL.Scheme = target.Scheme
		req.URL.Host = target.Host
		// The in-pod service sees only the suffix after /k8e/expose/<sid>/<port>.
		req.URL.Path = suffix
		req.URL.RawPath = ""
		// Preserve the original Host so in-pod services that route on
		// Host/SNI keep working; the proxy only rewrites the dial address.
		req.Host = originalHost
		req.Header.Set("X-K8E-Expose-Session", sessionID)
	}
	proxy.ErrorHandler = func(rw http.ResponseWriter, req *http.Request, proxyErr error) {
		// A 502 here means the reverse proxy could not reach the in-pod
		// service — in practice almost always "nothing is listening on <port>"
		// because the exposed process died or was never started. Name the
		// backend in the body and log it at a visible level: the previous
		// bodyless 502 at debug level made an exposed-but-dead service
		// indistinguishable from a gateway fault.
		logrus.Warnf("k8e expose proxy %s/%d: backend %s unreachable: %v", sessionID, port, target.Host, proxyErr)
		rw.Header().Set("Content-Type", "text/plain; charset=utf-8")
		rw.WriteHeader(http.StatusBadGateway)
		fmt.Fprintf(rw, "k8e expose proxy: cannot reach %s in session %s — is a process listening on port %d inside the sandbox? (%v)\n",
			target.Host, sessionID, port, proxyErr)
	}
	proxy.ServeHTTP(w, r)
}

// serveExposeHTTP runs the gateway's HTTP listener: the KIP-24 expose
// reverse proxy plus a health endpoint. It blocks until ctx is cancelled,
// then shuts the listener down gracefully.
func (s *Server) serveExposeHTTP(ctx context.Context) {
	if s.httpListen == "" {
		return
	}
	mux := http.NewServeMux()
	mux.HandleFunc("/k8e/expose/", s.handleExposeProxy)
	mux.HandleFunc("/health", func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("ok\n"))
	})
	srv := &http.Server{Addr: s.httpListen, Handler: mux, ReadHeaderTimeout: 10 * time.Second}
	go func() {
		<-ctx.Done()
		shutdownCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = srv.Shutdown(shutdownCtx)
	}()
	logrus.Infof("sandbox HTTP expose proxy listening on %s", s.httpListen)
	if err := srv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
		logrus.Errorf("sandbox HTTP expose proxy: %v", err)
	}
}
