#!/usr/bin/env python3
"""A minimal fake Kubernetes API server for the cluster-mode Worker gate
(sandbox/cluster-gate-e2e.sh).

Implements just enough of the Pod API surface for sandboxcore's
ClusterRuntime (kube.zig + cluster_runtime.zig):

  POST   /api/v1/namespaces/{ns}/pods          → 201, Pod starts Pending
  GET    /api/v1/namespaces/{ns}/pods/{name}   → Pod JSON (Pending →
                                                  Running after --running-after
                                                  seconds, with a podIP)
  DELETE /api/v1/namespaces/{ns}/pods/{name}   → 200 (Pod gone)
  GET    /api/v1/namespaces/{ns}/pods?labelSelector=... → {"items":[...]}

Pods are kept in memory. A POST body is validated as JSON with
.metadata.name; everything else about the Pod spec is stored verbatim so
the gate can assert on runtimeClassName and the workbench token env.

No auth: the gate points the core service at this server over loopback
(http://127.0.0.1:PORT) with no token and no CA — kube.zig's Config
treats a missing token as anonymous.
"""

import argparse
import json
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

pods = {}
lock = threading.Lock()
start = time.monotonic()


def pod_status(name):
    with lock:
        pod = pods.get(name)
    if pod is None:
        return None
    if time.monotonic() - pod["created"] >= RUNNING_AFTER:
        if "status" not in pod or pod["status"]["phase"] != "Running":
            with lock:
                pod["status"] = {"phase": "Running", "podIP": next_pod_ip()}
    return pod


_next_ip = [0]


def next_pod_ip():
    _next_ip[0] += 1
    return "10.42.0.%d" % (100 + _next_ip[0])


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass  # the gate's output stays clean

    def _send(self, code, body, content_type="application/json"):
        payload = body.encode()
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length)
        try:
            body = json.loads(raw)
        except json.JSONDecodeError:
            self._send(400, json.dumps({"error": "invalid json"}))
            return
        name = (body.get("metadata") or {}).get("name")
        if not name:
            self._send(400, json.dumps({"error": "metadata.name required"}))
            return
        with lock:
            if name in pods:
                self._send(409, json.dumps({"kind": "Status", "reason": "AlreadyExists"}))
                return
            pods[name] = {"spec": body.get("spec", {}), "created": time.monotonic(),
                          "status": {"phase": "Pending"}}
        self._send(201, json.dumps({"kind": "Pod", "metadata": {"name": name}}))

    def do_GET(self):
        path = self.path
        if "/pods/" in path:
            name = path.rsplit("/", 1)[1]
            pod = pod_status(name)
            if pod is None:
                self._send(404, json.dumps({"kind": "Status", "reason": "NotFound"}))
                return
            with lock:
                out = {"kind": "Pod",
                       "metadata": {"name": name},
                       "spec": pod["spec"],
                       "status": pod["status"]}
            self._send(200, json.dumps(out))
            return
        if path.startswith("/api/") and path.endswith("/pods") or "labelSelector" in path:
            items = []
            with lock:
                names = list(pods.keys())
            for n in names:
                pod = pod_status(n)
                if pod is None:
                    continue
                with lock:
                    items.append({"metadata": {"name": n},
                                  "status": pod["status"]})
            self._send(200, json.dumps({"kind": "PodList", "items": items}))
            return
        self._send(404, json.dumps({"kind": "Status", "reason": "NotFound"}))

    def do_DELETE(self):
        name = self.path.rsplit("/", 1)[1]
        with lock:
            existed = pods.pop(name, None) is not None
        if existed:
            self._send(200, json.dumps({"kind": "Status"}))
        else:
            self._send(404, json.dumps({"kind": "Status", "reason": "NotFound"}))


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=7643)
    ap.add_argument("--running-after", type=float, default=1.0,
                    help="seconds after create when a Pod flips to Running")
    args = ap.parse_args()
    global RUNNING_AFTER
    RUNNING_AFTER = args.running_after
    port = args.port
    srv = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    print("fake kube API on 127.0.0.1:%d" % port, flush=True)
    srv.serve_forever()
