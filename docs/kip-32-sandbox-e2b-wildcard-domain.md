# KIP-32: E2B access modes — wildcard-domain routing and legacy explicit URLs

| Author | Updated | Status |
|--------|---------|--------|
| @xiaods | 2026-12-12 | Accepted — revised scope: Mode A wildcard Host routing + Mode B1 explicit URLs. B2/root-mounted envd and the random-token design are closed. Implementation pending. **Errata (2026-12-18):** removed in Sandbox 2.0 ([roadmap](roadmap-sandbox-2.0.md)) together with the whole E2B surface — no E2B protocol/SDK support. |

## Summary

Make the official E2B Python / TypeScript SDK work against K8E with **only two
environment variables**:

```bash
export E2B_DOMAIN=example.com
export E2B_API_KEY=e2b_<hex>
```

- **Control plane**: `api.<E2B_DOMAIN>` — existing KIP-18 REST routes.
- **Data plane**: `<envd-port>-<sandboxID>.<E2B_DOMAIN>` — the SDK's envd
  host. K8E parses the `Host` header in the e2b server and internally rewrites
  the request to the existing `/e2b/envd` surface.

This KIP is deliberately narrow. It reuses KIP-18's protocol layer, auth
dialect and HMAC `envdAccessToken`; it does **not** add a new token store, a
root-mounted envd surface, or a wildcard user-port proxy. The explicit-URL
mode from KIP-18 (`apiUrl` + `sandboxUrl=/e2b/envd`) stays as the legacy/compat
path.

## Motivation

The official self-hosted E2B topology is hostname-based:

1. `E2B_DOMAIN` makes the SDK resolve the control plane to
   `api.<E2B_DOMAIN>`.
2. The SDK derives envd URLs as
   `<port>-<sandboxID>.<E2B_DOMAIN>` (`getHost()` in TS,
   `Sandbox._get_sandbox_host()` in Python).
3. Operators already run wildcard DNS + wildcard TLS; K8E should fit that
   shape rather than asking users to override `sandboxUrl` in code.

KIP-18 already speaks the protocol but addresses envd by path prefix
(`/e2b/envd`) plus an `E2b-Sandbox-Id` header. This KIP closes only the
addressing/auth gap.

### Verified SDK behavior that shapes this design

- The SDK always sends `E2b-Sandbox-Id` on envd requests and sends
  `X-Access-Token` whenever the control plane returned `envdAccessToken`.
  **Identification remains header/token-based; the Host only decides
  reachability and routing.**
- KIP-18's `sessionView()` already returns `envdAccessToken` on create and
  connect. The gap is that `infoView()` (get/list) does not. This KIP fixes
  that rather than inventing a new token.
- `E2B_API_URL` / `E2B_SANDBOX_URL` are supported but deprecated upstream.
  Keep them for compatibility; do not design new capabilities around them.
- Client-side `e2b_<hex>` validation is gone in recent SDKs. Relaxing K8E's
  API-key format is out of scope.

## Closed design decisions

The earlier draft of this KIP proposed two mechanisms that are now
**closed** and must not be implemented as part of this KIP:

1. **B2 — bare-origin / root-mounted envd.** `E2B_SANDBOX_URL` is deprecated
   upstream, and root-mounting `/files`, `/health` and `process.*` next to the
   control plane creates route collisions for little benefit. B1
   (`sandboxUrl=/e2b/envd`) is sufficient for local/CI use.
2. **Random, persisted `envdAccessToken`.** The existing HMAC token is
   already stable across restarts when `K8E_E2B_SIGNING_SECRET` is set and is
   accepted by the official SDK. Adding a second token format would increase
   state-store coupling without improving security.
3. **Wildcard user-port proxy.** Non-envd ports under
   `<port>-<sandboxID>.<domain>` must not be silently mapped to `/e2b/envd`.
   They return an honest `501` with a pointer to KIP-24. A thin adapter to
   KIP-24 may be a follow-up KIP, not part of this one.

## Design

### 1. Host-header routing contract

The e2b server wraps its existing mux with a Host parser. Three shapes are
recognized:

| Host shape | Meaning | Handling |
|------------|---------|----------|
| `api.<domain>` | control plane | existing root REST routes, unchanged |
| `<envd-port>-<sandboxID>.<domain>` | envd data plane | internal rewrite to `/e2b/envd` + original path |
| bare domain / no recognized label | KIP-18 compatibility | current path-prefix routing |

Parsing rules:

- The envd port comes from configuration (`--e2b-envd-port`, default the SDK's
  envd port). Only that port selects envd routing; the number is **not** a
  general port-routing key.
- The sandbox-ID segment must satisfy `^[a-zA-Z0-9_-]{1,128}$`.
- `api.<domain>` is checked before the numeric-prefix pattern.
- When a Host-derived sandbox ID is present it is authoritative. If
  `E2b-Sandbox-Id` disagrees, answer `403` with the standard error dialect.
- The trailing domain suffix is not validated in-process. Gateway API
  `hostname` fields are the enforcement point.
- The rewrite must preserve query strings and streaming semantics; never
  gzip/intercept Connect streams (KIP-18 §B7).

### 2. Where parsing lives: server, not gateway

Gateway API has no standard filter for rewriting a hostname into a path plus
header, and a custom Envoy filter would fork the "one binary" story. The
parser therefore lives in the e2b server, which is already the protocol
translation layer. The Gateway HTTPRoute simply forwards `Host` verbatim to
`:3676`.

This also makes Host routing testable through `kubectl port-forward` by
setting a synthetic `Host`, without wildcard DNS.

### 3. Data-plane authentication

Keep KIP-18's stateless token:

```text
X-Access-Token = HMAC(signingSecret, "envd:"+sandboxID)
```

Changes:

1. `sessionView()` (create/connect) keeps returning `envdAccessToken`.
2. `infoView()` (get/list) also returns `envdAccessToken`.
3. `sessionView()` and `infoView()` return `domain` when `E2B_DOMAIN` is
   configured; omitted otherwise (SDK tolerates absence).
4. The envd middleware verifies the token against the Host-derived ID (or the
   header ID in path mode). A missing/invalid token is `401`.
5. No rotation in this KIP. Pause keeps the session and its token; kill
   deletes the session, after which no handler can resolve a pod IP.

### 4. TLS + DNS (deployment shape)

- Wildcard DNS: `*.<E2B_DOMAIN>` → ingress/LB address.
- Wildcard certificate for `*.E2B_DOMAIN` (covers `api.E2B_DOMAIN`). A
  bundled self-signed CA can issue this; a public ACME CA requires DNS-01,
  which remains an operator decision.
- HTTPRoutes on the Gateway:
  - control plane hostname `api.<E2B_DOMAIN>`;
  - data plane hostname `*.<E2B_DOMAIN>`;
  - both route to the `e2b-server` Service on `:3676`.
- No URLRewrite filter: `Host` must arrive unchanged at the e2b server.

### 5. What does NOT change

- KIP-18 envelope/protocol layer, error dialect, deadline registry and
  sandboxd translation.
- KIP-19 PTY bridge, KIP-24 `/k8e/expose/<session>/<port>/` and KIP-18
  signed-file door.
- Warm-pool reconciliation, GC, auto-pause and mTLS gRPC gateway.
- KIP-31 template semantics. Template resolution remains a separate concern.

### 6. Mode B — explicit URLs (legacy/compat)

For local development and CI without wildcard DNS:

```bash
export E2B_API_URL="http://127.0.0.1:3676"
export E2B_SANDBOX_URL="http://127.0.0.1:3676/e2b/envd"
export E2B_API_KEY="e2b_<key>"
```

This is exactly KIP-18's path-prefix mode (B1) and needs no server change.
It stays supported indefinitely but is not the primary contract. Mode B2 is
closed by the decision above.

### 7. Non-envd ports

A Host such as `3000-<sandboxID>.<domain>` is syntactically valid but is
**not** envd. This KIP answers:

```json
{ "code": "unimplemented", "message": "wildcard user-port routing is not supported; use /k8e/expose/<session>/<port>/" }
```

This keeps KIP-18's honest-501 philosophy and avoids conflating the E2B envd
surface with KIP-24's exposed-service surface.

## Non-goals / follow-ups

Recorded, explicitly not designed here:

- WebSocket data plane (the stack is Connect-over-HTTP).
- Wildcard user-port proxy to KIP-24 (separate follow-up).
- E2B template semantics — KIP-31 owns this; `templateID` stays as resolved
  by KIP-31.
- Metrics endpoint wiring.
- `stdin` on first `Start`.
- API-key format relaxation.
- Random token persistence/rotation.
- Root-mounted envd (B2).

## Acceptance criteria — definition of done

This KIP is complete when all of the following hold:

1. The unmodified official SDK, configured with **only** `E2B_DOMAIN` and
   `E2B_API_KEY`, completes `create → run → files → PTY → pause → resume →
   kill` against K8E.
2. `api.<domain>` reaches the control-plane handlers, and
   `<envd-port>-<sandboxID>.<domain>` reaches the envd handlers. The Host
   rewrite does not alter query strings or break Connect streams.
3. A Host-derived sandbox ID that disagrees with `E2b-Sandbox-Id` returns
   `403`; malformed port/ID segments return `400 invalid_request`.
4. `envdAccessToken` is returned on create, connect, get and list, and the
   same HMAC verifies Host-routed envd requests. No new token store exists.
5. A non-envd port on a sandbox Host returns `501 unimplemented` with the
   KIP-24 hint; it is never treated as an envd request.
6. Existing path-prefix mode (`/e2b/envd`), signed `/files`, and explicit
   `apiUrl`/`sandboxUrl` mode pass their full regression suite.
7. The live-cluster e2e test asserts that the SDK actually uses subdomain
   URLs (not a fallback to explicit `sandboxUrl`).

## Milestones

- **M0 — Host routing.** Host parser middleware, envd-port configuration,
  internal rewrite to `/e2b/envd`, ID-conflict `403`, malformed-input `400`,
  unit tests. No flag: parsing is always on; bare domains fall through.
- **M1 — View + token completeness.** Add `envdAccessToken` to `infoView()`;
  return `domain` in views when `E2B_DOMAIN` is configured; authz tests for
  Host-derived IDs.
- **M2 — Manifests + e2e.** Wildcard DNS/cert guidance, HTTPRoute hostnames,
  and an official-SDK e2e test for the acceptance criteria above.
- **M3 — Docs.** KIP-18 errata, quick-start update (two exports), and a
  migration note that explicit URL users need no change.

## Security considerations

- **Cross-tenant confusion:** Host-derived IDs go through the same sandbox
  lookup as header IDs; control-plane API-key tenant binding is unchanged.
- **ID guessing:** unchanged; sandbox IDs stay high-entropy and the HMAC token
  is still required.
- **Host injection:** strict port/ID validation before any lookup; the domain
  suffix is not trusted by the server. Enforcement belongs to HTTPRoute
  `hostname` and wildcard TLS config.
- **Route collision:** `api.<domain>` is checked before the numeric-prefix
  pattern; `*` routing is not root-mounted.

## Compatibility

| Client | Before (KIP-18) | After (KIP-32) |
|--------|-----------------|----------------|
| Official SDK + explicit `apiUrl`/`sandboxUrl=/e2b/envd` | works | works unchanged |
| Official SDK + only `E2B_DOMAIN`/`E2B_API_KEY` | broken (envd unreachable) | works |
| Official SDK + bare-origin `E2B_SANDBOX_URL` | broken | unsupported by design (B2 closed) |
| Custom HTTP clients on `/e2b/envd` paths | works | works unchanged |
| KIP-24 expose proxy | works | works unchanged |
| Template registry / build API | KIP-31 | unaffected; tracked in KIP-31 |
