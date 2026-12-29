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

Pods are kept in memory keyed by (namespace, name). A POST body is validated
as JSON with .metadata.name; everything else about the Pod spec is stored
verbatim so the gate can assert on runtimeClassName and the workbench token
env. Equality labelSelector filters and namespace scoping match what
ClusterRuntime drives.

No auth: the gate points the core service at this server over loopback
(http://127.0.0.1:PORT) with no token and no CA — kube.zig's Config
treats a missing token as anonymous.
"""

import argparse
import json
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

pods = {}
lock = threading.Lock()
start = time.monotonic()


def pod_status(namespace, name):
    key = (namespace, name)
    with lock:
        pod = pods.get(key)
        if pod is None:
            return None
        # Hold the lock across the phase check and the IP assignment so two
        # concurrent requests cannot replace an already assigned Pod IP.
        if time.monotonic() - pod["created"] >= RUNNING_AFTER:
            if "status" not in pod or pod["status"]["phase"] != "Running":
                pod["status"] = {"phase": "Running", "podIP": next_pod_ip()}
    return pod


_next_ip = [0]


def next_pod_ip():
    _next_ip[0] += 1
    return "10.42.0.%d" % (100 + _next_ip[0])


def parse_pod_path(path):
    """Parse /api/v1/namespaces/{ns}/pods[/{name}][?query] → (ns, name, query)."""
    parsed = urlparse(path)
    parts = parsed.path.strip("/").split("/")
    if (len(parts) < 5 or len(parts) > 6 or parts[0] != "api" or parts[1] != "v1"
            or parts[2] != "namespaces" or parts[4] != "pods"):
        return None
    return parts[3], (parts[5] if len(parts) == 6 else None), parse_qs(parsed.query)


def label_selectors(query):
    """Parse equality selectors (k=v,k2=v2) used by kube.zig and the gate."""
    selectors = {}
    for item in query.get("labelSelector", [""])[0].split(","):
        if "=" in item:
            key, value = item.split("=", 1)
            selectors[key] = value
    return selectors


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
        parsed = parse_pod_path(self.path)
        if parsed is None or parsed[1] is not None:
            self._send(404, json.dumps({"kind": "Status", "reason": "NotFound"}))
            return
        namespace = parsed[0]
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length)
        try:
            body = json.loads(raw)
        except json.JSONDecodeError:
            self._send(400, json.dumps({"error": "invalid json"}))
            return
        metadata = body.get("metadata") or {}
        name = metadata.get("name")
        if not name:
            self._send(400, json.dumps({"error": "metadata.name required"}))
            return
        labels = metadata.get("labels")
        key = (namespace, name)
        with lock:
            if key in pods:
                self._send(409, json.dumps({"kind": "Status", "reason": "AlreadyExists"}))
                return
            pods[key] = {"spec": body.get("spec", {}),
                         "labels": labels if isinstance(labels, dict) else {},
                         "created": time.monotonic(),
                         "status": {"phase": "Pending"}}
        self._send(201, json.dumps({"kind": "Pod", "metadata": {"name": name, "namespace": namespace}}))

    def do_GET(self):
        parsed = parse_pod_path(self.path)
        if parsed is None:
            self._send(404, json.dumps({"kind": "Status", "reason": "NotFound"}))
            return
        namespace, name, query = parsed
        if name is not None:
            pod = pod_status(namespace, name)
            if pod is None:
                self._send(404, json.dumps({"kind": "Status", "reason": "NotFound"}))
                return
            with lock:
                out = {"kind": "Pod",
                       "metadata": {"name": name, "namespace": namespace},
                       "spec": pod["spec"],
                       "status": pod["status"]}
            self._send(200, json.dumps(out))
            return
        selectors = label_selectors(query)
        items = []
        with lock:
            names = [n for (p_ns, n), pod in pods.items()
                     if p_ns == namespace
                     and all(pod["labels"].get(k) == v for k, v in selectors.items())]
        for n in names:
            pod = pod_status(namespace, n)
            if pod is None:
                continue
            with lock:
                items.append({"metadata": {"name": n, "namespace": namespace},
                              "status": pod["status"]})
        self._send(200, json.dumps({"kind": "PodList", "items": items}))
        return

    def do_DELETE(self):
        parsed = parse_pod_path(self.path)
        if parsed is None or parsed[1] is None:
            self._send(404, json.dumps({"kind": "Status", "reason": "NotFound"}))
            return
        key = (parsed[0], parsed[1])
        with lock:
            existed = pods.pop(key, None) is not None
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
