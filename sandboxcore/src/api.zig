//! HTTP API router for the k8e-sandbox core service (KIP-35 Phase 0
//! skeleton).
//!
//! Pure logic: takes a parsed request plus the store, returns a Response.
//! No socket I/O, so the whole surface is unit-testable on any host (see
//! api_test.zig). main.zig owns framing (httpio.zig), the socket loop, and
//! response writing.
//!
//! Skeleton surface (the gRPC SandboxService contract stays the programmatic
//! surface per KIP-35; this HTTP API is the core service's own fleet plane):
//!
//!   GET    /                    fleet index (HTML, sandbox list + links)
//!   GET    /healthz             liveness + version
//!   POST   /v1/sandboxes        register a sandbox  {"name","tenantId"}
//!   GET    /v1/sandboxes        list sandboxes
//!   GET    /v1/sandboxes/{id}   one sandbox
//!   DELETE /v1/sandboxes/{id}   remove a sandbox
//!   POST   /v1/workers          register a Worker {"capacity":N}
//!   GET    /v1/workers          list Workers (with live utilization)
//!   GET    /v1/workers/{id}     one Worker
//!   DELETE /v1/workers/{id}     remove a Worker (409 while Actors assigned)
//!   POST   /v1/actors           schedule an Actor {"name","tenantId"}
//!   GET    /v1/actors           list Actors
//!   GET    /v1/actors/{id}      one Actor
//!   POST   /v1/actors/{id}/sleep  running -> sleeping (checkpoint recorded)
//!   POST   /v1/actors/{id}/wake   sleeping -> running (any Worker with room)
//!   DELETE /v1/actors/{id}      remove an Actor
//!   ANY    /w/{id}/...          workbench proxy (HTTP, unauthenticated —
//!                               per-Actor authorization is remaining work)
//!
//! Actor/Worker mutations set rollback = .none: on a persist failure the
//! client still gets a 500, and the in-memory state converges with the
//! next successful full-snapshot write. Strict per-record undo (like the
//! sandbox routes) is Phase 1 polish.
//!
//! Route bodies are allocated with `allocator` and must be freed by the
//! caller (Response.owned marks the static ones that must not be freed).

const std = @import("std");
const config = @import("config.zig");
const images = @import("images.zig");
const reconcile = @import("reconcile.zig");
const runtime = @import("runtime.zig");
const warm_pool = @import("warm_pool.zig");
const state = @import("state.zig");

/// Rollback payload for a mutating response: everything main.zig needs to
/// undo the in-memory mutation when persisting it fails, so a change is
/// only ever acknowledged after its snapshot is on disk. The payload is
/// owned by the Response; the caller releases it with releaseRollback
/// once the mutation is committed (or applies it to undo).
pub const Rollback = union(enum) {
    none,
    /// A create happened; deleting this id undoes it. Caller-owned copy.
    created_id: []const u8,
    /// A delete happened; re-inserting this record undoes it.
    deleted_record: state.Sandbox,
};

pub const Response = struct {
    status: []const u8,
    content_type: []const u8 = "application/json",
    body: []const u8,
    /// Mutating routes set this; main persists the store BEFORE sending
    /// a success response and rolls back via `rollback` on failure.
    mutated: bool = false,
    rollback: Rollback = .none,
    /// Whether `body` is an allocation the caller must free.
    owned: bool = true,
    /// Caller-owned allocations backing `status`/`content_type` when
    /// they are not static strings (the workbench proxy's unmapped
    /// status code and the upstream Content-Type); the caller frees
    /// them alongside an owned body.
    owned_status: ?[]u8 = null,
    owned_content_type: ?[]u8 = null,
    /// Upstream Content-Length for HEAD (body is empty, representation
    /// length is meaningful); null for ordinary responses.
    content_length: ?u64 = null,
    /// Proxy-relative Location for 3xx responses (caller-owned).
    owned_location: ?[]u8 = null,
    /// Set when a route performed an irreversible external side effect
    /// (the workbench accepted a goal) before main.handleRequest's final
    /// snapshot. Caller-owned copy (the store may delete the task record
    /// concurrently); main reports an explicit warning rather than a generic
    /// 500 if that final persist fails, and never rolls back the ledger
    /// record for a goal already accepted.
    delivered_task_id: ?[]u8 = null,

    /// Frees the rollback payload (if any) and resets it to .none.
    /// Call main.zig's rollback path instead when undoing: it consumes
    /// a deleted_record via Store.restore/clears created_id itself.
    pub fn releaseRollback(self: *Response, allocator: std.mem.Allocator) void {
        switch (self.rollback) {
            .none => {},
            .created_id => |id| allocator.free(id),
            .deleted_record => |rec| state.freeRecordFields(allocator, rec),
        }
        self.rollback = .none;
    }
};

const oom_body = "{\"error\":\"out of memory\"}";

/// Warm pool claim (standalone mode): binds the oldest warm Actor to
/// the request's tenant and name. The claimed sandbox is already
/// running — the caller skips the cold-start bundle+create+start path.
/// An empty pool answers 409 so the caller can cold-start (or retry
/// after the next ensure pass).
fn claimWarmActor(
    allocator: std.mem.Allocator,
    store: *state.Store,
    backend: ?runtime.Backend,
    body: []const u8,
    now_secs: i64,
) Response {
    _ = backend;
    const Parsed = struct { tenantId: []const u8 = "", name: []const u8 = "" };
    const parsed = std.json.parseFromSlice(Parsed, allocator, body, .{ .ignore_unknown_fields = true }) catch {
        return errorResponse(allocator, "400 Bad Request", "invalid JSON body");
    };
    defer parsed.deinit();
    if (parsed.value.tenantId.len == 0 or parsed.value.name.len == 0) {
        return errorResponse(allocator, "400 Bad Request", "tenantId and name are required");
    }
    const claimed = warm_pool.claim(store, parsed.value.tenantId, parsed.value.name, now_secs) catch return oom();
    if (claimed == null) {
        return errorResponse(allocator, "409 Conflict", "warm pool is empty; cold-start or retry after the next ensure pass");
    }
    defer allocator.free(claimed.?);
    // The claim already bound the Actor in the store: a rendering
    // failure after that point must still report the mutation so
    // main.zig persists the binding instead of resurrecting the
    // tenant-less warm record on restart.
    const rec = (store.getActorJSON(allocator, claimed.?) catch null) orelse {
        var resp = oom();
        resp.mutated = true;
        return resp;
    };
    var resp = json("200 OK", rec);
    resp.mutated = true;
    return resp;
}

/// Warm pool pass (standalone mode): reclaim warm Actors idle past
/// the TTL, then top the pool up to its target. Intended for the
/// daemon's periodic tick, not per-request.
fn warmPoolReconcile(
    allocator: std.mem.Allocator,
    store: *state.Store,
    backend: ?runtime.Backend,
    now_secs: i64,
) Response {
    const r = backend orelse return errorResponse(allocator, "503 Service Unavailable", "runtime not attached");
    const cfg = warm_pool.Config{};
    // Error responses after the pass may have partially mutated the
    // store (started some Actors, reclaimed others, rolled some
    // back): report mutated=true so main.zig persists whatever
    // partial progress stands, same as the create rollback paths.
    // Reclaim runs first so expired Actors free their scheduling
    // capacity before the top-up counts and schedules against it.
    const reclaimed = warm_pool.reclaim(allocator, store, r, cfg, now_secs) catch |err| switch (err) {
        error.OutOfMemory => {
            var resp = oom();
            resp.mutated = true;
            return resp;
        },
        error.RunscFailed => {
            var resp = errorResponse(allocator, "502 Bad Gateway", "runsc failed during reclaim");
            resp.mutated = true;
            return resp;
        },
    };
    const started = warm_pool.ensure(allocator, store, r, cfg, now_secs) catch |err| switch (err) {
        error.OutOfMemory => {
            var resp = oom();
            resp.mutated = true;
            return resp;
        },
        error.RunscFailed => {
            var resp = errorResponse(allocator, "502 Bad Gateway", "runsc failed during warm-up");
            resp.mutated = true;
            return resp;
        },
    };
    const body = std.fmt.allocPrint(allocator, "{{\"started\":{d},\"reclaimed\":{d},\"size\":{d}}}", .{ started, reclaimed, cfg.size }) catch {
        var resp = oom();
        resp.mutated = true;
        return resp;
    };
    var resp = json("200 OK", body);
    // The pool pass starts/stops sandboxes and mutates Actor records.
    resp.mutated = true;
    return resp;
}

/// Image staging (standalone mode): unpacks an OCI rootfs into the
/// images directory so Actor bundles can use it as their rootfs. The
/// source is either a local tarball path or an OCI Distribution (Docker
/// Registry v2) reference — the image streaming MVP, roadmap Phase 1.
/// The stager is shared across handler threads (its calls are
/// serialized internally); staging failures answer 502/503 with the
/// last good image untouched.
fn stageImage(
    allocator: std.mem.Allocator,
    st: ?*images.Stager,
    body: []const u8,
) Response {
    const s = st orelse return errorResponse(allocator, "503 Service Unavailable", "image stager not attached");
    const Parsed = struct { name: []const u8 = "", tarball: []const u8 = "", reference: []const u8 = "" };
    const parsed = std.json.parseFromSlice(Parsed, allocator, body, .{ .ignore_unknown_fields = true }) catch {
        return errorResponse(allocator, "400 Bad Request", "invalid JSON body");
    };
    defer parsed.deinit();
    if (parsed.value.name.len == 0) {
        return errorResponse(allocator, "400 Bad Request", "name is required");
    }
    if (parsed.value.tarball.len > 0 and parsed.value.reference.len > 0) {
        return errorResponse(allocator, "400 Bad Request", "provide either tarball or reference, not both");
    }
    if (parsed.value.tarball.len == 0 and parsed.value.reference.len == 0) {
        return errorResponse(allocator, "400 Bad Request", "name and tarball or reference are required");
    }
    // Build the success body BEFORE staging: allocating it after a
    // successful publish could fail and report 500 for an image that
    // is already live (the name charset is validated, so embedding it
    // here is safe). It is freed on every staging-failure return below
    // and owned by the 201 Response on success.
    const body_ok = if (parsed.value.reference.len > 0)
        std.fmt.allocPrint(allocator, "{{\"staged\":true,\"name\":\"{s}\",\"pulled\":true}}", .{parsed.value.name}) catch return oom()
    else
        std.fmt.allocPrint(allocator, "{{\"staged\":true,\"name\":\"{s}\"}}", .{parsed.value.name}) catch return oom();
    if (parsed.value.reference.len > 0) {
        s.stagePull(parsed.value.name, parsed.value.reference) catch |err| {
            allocator.free(body_ok);
            return switch (err) {
                error.InvalidImageName => errorResponse(allocator, "400 Bad Request", "invalid image name"),
                error.RegistryNotAttached => errorResponse(allocator, "503 Service Unavailable", "registry transport not attached"),
                error.InvalidReference => errorResponse(allocator, "400 Bad Request", "invalid reference (expected [http(s)://]host[:port]/repo[:tag|@sha256:...])"),
                error.RegistryUnreachable => errorResponse(allocator, "502 Bad Gateway", "registry unreachable"),
                error.ManifestFailed => errorResponse(allocator, "502 Bad Gateway", "manifest fetch failed (unknown repository or tag?)"),
                error.ManifestMalformed => errorResponse(allocator, "502 Bad Gateway", "manifest is not a schema-2 document"),
                error.LayerFailed => errorResponse(allocator, "502 Bad Gateway", "layer fetch failed"),
                error.LayerMediaType => errorResponse(allocator, "502 Bad Gateway", "unsupported layer media type"),
                error.LayerTooBig => errorResponse(allocator, "502 Bad Gateway", "layer exceeds the in-memory pull cap"),
                error.DigestMismatch => errorResponse(allocator, "502 Bad Gateway", "registry content failed digest verification"),
                error.UnpackFailed, error.UnpackTimedOut => errorResponse(allocator, "502 Bad Gateway", "image unpack failed"),
                error.MergeFailed, error.StagingWriteFailed => errorResponse(allocator, "502 Bad Gateway", "staging write failed"),
                error.OutOfMemory => oom(),
            };
        };
        return json("201 Created", body_ok);
    }
    s.stage(parsed.value.name, parsed.value.tarball) catch |err| {
        allocator.free(body_ok);
        return switch (err) {
            error.InvalidImageName => errorResponse(allocator, "400 Bad Request", "invalid image name"),
            error.TarballUnreadable => errorResponse(allocator, "400 Bad Request", "tarball unreadable"),
            error.UnpackFailed, error.UnpackTimedOut => errorResponse(allocator, "502 Bad Gateway", "image unpack failed"),
            error.StagingWriteFailed => errorResponse(allocator, "502 Bad Gateway", "staging write failed"),
            error.OutOfMemory => oom(),
        };
    };
    return json("201 Created", body_ok);
}

/// Worker reconciliation (standalone mode): reports the drift between
/// the Actor state machine and `runsc list`. POST applies the safe
/// healings (containers no live Actor owns); the policy-needing kinds
/// (a running Actor whose sandbox is gone) are reported only. Healing
/// changes no Actor record, so the response is not a store mutation.
fn reconcileReport(
    allocator: std.mem.Allocator,
    store: *state.Store,
    backend: ?runtime.Backend,
    apply: bool,
) Response {
    const r = backend orelse return errorResponse(allocator, "503 Service Unavailable", "runtime not attached");
    var report = reconcile.collect(allocator, store, r) catch |err| switch (err) {
        error.OutOfMemory => return oom(),
        error.RunscFailed => return errorResponse(allocator, "502 Bad Gateway", "runsc list failed; reconciliation refused"),
    };
    defer report.deinit(allocator);
    if (apply) {
        const applied = reconcile.heal(r, store, report) catch return oom();
        // heal reuses the report's items slice; only the counts change.
        report.healed = applied.healed;
        report.unhealed = applied.unhealed;
    }
    const body = reconcile.reportJSON(allocator, report) catch return oom();
    return json("200 OK", body);
}

/// A runtime operation failed before the store changed: report it without
/// mutating anything.
fn actorRuntimeError(allocator: std.mem.Allocator, err: anyerror, op: []const u8) Response {
    const msg = std.fmt.allocPrint(allocator, "{{\"error\":\"{s} failed\",\"reason\":\"{s}\"}}", .{ op, @errorName(err) }) catch return oom();
    return json("502 Bad Gateway", msg);
}

/// Whether a failed Actor lifecycle operation may have left a container
/// behind: a bundle failure happens before any runsc invocation (nothing
/// was created), while a start failure may have a created container in
/// runsc (start's own compensating delete is best effort, unverified).
const ContainerEffect = enum { nothing_created, maybe_created };

/// A runtime operation failed after the Actor was scheduled: roll the
/// scheduling back (no sandbox runs, no record remains, no files stay)
/// and report the failure. The rollback is conditional on what the
/// operation could have created: only a sandbox that is confirmed gone
/// (or never created) licenses removing the record — when the container
/// cannot be confirmed gone the Actor is KEPT and persisted (rollback =
/// .none, the store's convention) so the live sandbox stays tracked for
/// recovery. A rollback that itself fails keeps the Actor and persists
/// rather than diverging.
fn actorRuntimeFailed(
    allocator: std.mem.Allocator,
    store: *state.Store,
    backend: ?runtime.Backend,
    id: []const u8,
    err: anyerror,
    op: []const u8,
    effect: ContainerEffect,
) Response {
    var resp = actorRuntimeError(allocator, err, op);
    switch (effect) {
        // Nothing was created: no runsc inventory is needed — and none
        // may be required, or a broken runsc would wedge the rollback of
        // a bundle that never ran. The partially-written bundle files
        // (if any) and the record are dropped directly.
        .nothing_created => {
            if (backend) |b| b.removeSandboxFiles(id);
            _ = store.deleteActor(id) catch {};
            resp.mutated = true;
            return resp;
        },
        // A container may exist: only a stop confirmed .gone (runsc list
        // shows nothing) licenses removing the record; the container
        // that survives keeps the Actor tracking it.
        .maybe_created => {
            if (backend) |b| {
                const outcome = b.stop(id) catch {
                    // stop could not verify the container: keep the Actor so the
                    // (unknown-state) sandbox stays tracked.
                    resp.mutated = true;
                    return resp;
                };
                switch (outcome) {
                    .present => {
                        // The container survived: the record must survive with it.
                        resp.mutated = true;
                        return resp;
                    },
                    .gone => b.removeSandboxFiles(id),
                }
            }
            _ = store.deleteActor(id) catch {};
            resp.mutated = true;
            return resp;
        },
    }
}

fn oom() Response {
    return .{ .status = "500 Internal Server Error", .body = oom_body, .owned = false };
}

fn json(status: []const u8, body: []const u8) Response {
    return .{ .status = status, .body = body };
}

fn errorResponse(allocator: std.mem.Allocator, status: []const u8, msg: []const u8) Response {
    var out = std.array_list.Managed(u8).init(allocator);
    defer out.deinit();
    out.appendSlice("{\"error\":\"") catch return oom();
    out.appendSlice(msg) catch return oom();
    out.appendSlice("\"}") catch return oom();
    return json(status, out.toOwnedSlice() catch return oom());
}

const CreateRequest = struct {
    name: []const u8 = "",
    tenantId: []const u8 = "",
};

pub fn route(
    allocator: std.mem.Allocator,
    store: *state.Store,
    backend: ?runtime.Backend,
    st: ?*images.Stager,
    method: []const u8,
    path: []const u8,
    body: []const u8,
    now_secs: i64,
) Response {
    return routeWithOrigin(allocator, store, backend, st, method, path, body, false, now_secs);
}

/// route() with whether the request carried an Origin header at all
/// (presence, not value: even an empty Origin header counts, as
/// browsers send one on POSTs; headerless non-browser clients pass).
/// main.zig passes the parsed presence so the router itself can
/// refuse browser-mediated writes: see /v1/images.
pub fn routeWithOrigin(
    allocator: std.mem.Allocator,
    store: *state.Store,
    backend: ?runtime.Backend,
    st: ?*images.Stager,
    method: []const u8,
    path: []const u8,
    body: []const u8,
    origin_present: bool,
    now_secs: i64,
) Response {
    return routeWithQuery(allocator, store, backend, st, method, path, body, origin_present, "", now_secs);
}

/// Optional pre-delivery persistence gate: main passes its snapshot
/// publisher so a route with an irreversible external side effect (a goal
/// accepted by the workbench) can make its ledger record durable before
/// invoking that effect. Returns true when durable or already current.
pub const PersistFn = *const fn (std.mem.Allocator, *state.Store) bool;

/// routeWithQuery plus an optional pre-delivery persistence gate.
pub fn routeWithPersist(
    allocator: std.mem.Allocator,
    store: *state.Store,
    backend: ?runtime.Backend,
    st: ?*images.Stager,
    method: []const u8,
    path: []const u8,
    body: []const u8,
    origin_present: bool,
    query: []const u8,
    now_secs: i64,
    persist: ?PersistFn,
) Response {
    return routeWithQueryImpl(allocator, store, backend, st, method, path, body, origin_present, query, now_secs, persist);
}

/// routeWithOrigin plus the parsed query string ("" when the request
/// target carried none): the workbench proxy forwards it, every other
/// route matches on the path alone as before.
pub fn routeWithQuery(
    allocator: std.mem.Allocator,
    store: *state.Store,
    backend: ?runtime.Backend,
    st: ?*images.Stager,
    method: []const u8,
    path: []const u8,
    body: []const u8,
    origin_present: bool,
    query: []const u8,
    now_secs: i64,
) Response {
    return routeWithQueryImpl(allocator, store, backend, st, method, path, body, origin_present, query, now_secs, null);
}

/// Percent-decodes a query parameter name or value (%XX hex escapes).
/// Invalid escapes are kept verbatim so they cannot match a valid key or id.
fn percentDecode(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    const out = try allocator.alloc(u8, s.len);
    errdefer allocator.free(out);
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '%' and i + 2 < s.len) {
            const hi = hexValue(s[i + 1]);
            const lo = hexValue(s[i + 2]);
            if (hi != null and lo != null) {
                out[n] = (hi.? << 4) | lo.?;
                n += 1;
                i += 3;
                continue;
            }
        }
        out[n] = s[i];
        n += 1;
        i += 1;
    }
    return allocator.realloc(out, n);
}

fn hexValue(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

fn routeWithQueryImpl(
    allocator: std.mem.Allocator,
    store: *state.Store,
    backend: ?runtime.Backend,
    st: ?*images.Stager,
    method: []const u8,
    path: []const u8,
    body: []const u8,
    origin_present: bool,
    query: []const u8,
    now_secs: i64,
    persist: ?PersistFn,
) Response {
    if (std.mem.eql(u8, path, "/healthz") and std.mem.eql(u8, method, "GET")) {
        const health = std.fmt.allocPrint(
            allocator,
            "{{\"status\":\"ok\",\"service\":\"k8e-sandbox-core\",\"version\":\"{s}\"}}",
            .{config.version},
        ) catch return oom();
        return json("200 OK", health);
    }

    if (std.mem.eql(u8, path, "/") and std.mem.eql(u8, method, "GET")) {
        const html = store.listHTML(allocator) catch return oom();
        return .{ .status = "200 OK", .content_type = "text/html; charset=utf-8", .body = html };
    }

    if (std.mem.eql(u8, path, "/v1/sandboxes")) {
        if (std.mem.eql(u8, method, "POST")) return createSandbox(allocator, store, body, now_secs);
        if (std.mem.eql(u8, method, "GET")) {
            const list = store.listJSON(allocator) catch return oom();
            return json("200 OK", list);
        }
        return errorResponse(allocator, "405 Method Not Allowed", "method not allowed");
    }

    if (std.mem.startsWith(u8, path, "/v1/sandboxes/")) {
        const id = path["/v1/sandboxes/".len..];
        if (id.len == 0 or std.mem.indexOfScalar(u8, id, '/') != null) return notFound(allocator);
        if (std.mem.eql(u8, method, "GET")) {
            if (store.getJSON(allocator, id) catch return oom()) |record| return json("200 OK", record);
            return notFound(allocator);
        }
        if (std.mem.eql(u8, method, "DELETE")) {
            // Snapshot first, then prepare the (fallible) response body,
            // and only then commit the delete. An allocation failure
            // before the commit returns oom() with mutated=false and
            // nothing to persist — previously the record was already
            // gone in memory while disk still held it, so a restart
            // resurrected an acknowledged deletion.
            const snapshot = (store.getCopy(id) catch return oom()) orelse return notFound(allocator);
            const msg = std.fmt.allocPrint(allocator, "{{\"deleted\":true,\"id\":\"{s}\"}}", .{id}) catch {
                state.freeRecordFields(allocator, snapshot);
                return oom();
            };
            const deleted = store.delete(id) catch {
                allocator.free(msg);
                state.freeRecordFields(allocator, snapshot);
                return oom();
            };
            if (!deleted) {
                // Lost a race with a concurrent delete after getCopy.
                allocator.free(msg);
                state.freeRecordFields(allocator, snapshot);
                return notFound(allocator);
            }
            var resp = json("200 OK", msg);
            resp.mutated = true;
            resp.rollback = .{ .deleted_record = snapshot };
            return resp;
        }
        return errorResponse(allocator, "405 Method Not Allowed", "method not allowed");
    }

    if (std.mem.eql(u8, path, "/v1/workers")) {
        if (std.mem.eql(u8, method, "POST")) return createWorker(allocator, store, body, now_secs);
        if (std.mem.eql(u8, method, "GET")) {
            const list = store.listWorkersJSON(allocator) catch return oom();
            return json("200 OK", list);
        }
        return errorResponse(allocator, "405 Method Not Allowed", "method not allowed");
    }

    if (std.mem.startsWith(u8, path, "/v1/workers/")) {
        const id = path["/v1/workers/".len..];
        if (id.len == 0 or std.mem.indexOfScalar(u8, id, '/') != null) return notFound(allocator);
        if (std.mem.eql(u8, method, "GET")) {
            if (store.getWorkerJSON(allocator, id) catch return oom()) |record| return json("200 OK", record);
            return notFound(allocator);
        }
        if (std.mem.eql(u8, method, "DELETE")) {
            // Render the response body BEFORE the delete: an allocation
            // failure must leave the Worker in place with nothing to
            // persist, instead of deleting it in memory while the caller
            // skips persistence (same ordering as the sandbox DELETE).
            const msg = std.fmt.allocPrint(allocator, "{{\"deleted\":true,\"id\":\"{s}\"}}", .{id}) catch return oom();
            const deleted = store.deleteWorker(id) catch |err| switch (err) {
                error.WorkerHasActors => {
                    allocator.free(msg);
                    return errorResponse(allocator, "409 Conflict", "worker has running actors; sleep or delete them first");
                },
            };
            if (!deleted) {
                allocator.free(msg);
                return notFound(allocator);
            }
            var resp = json("200 OK", msg);
            resp.mutated = true;
            return resp;
        }
        return errorResponse(allocator, "405 Method Not Allowed", "method not allowed");
    }

    if (std.mem.eql(u8, path, "/v1/actors")) {
        if (std.mem.eql(u8, method, "POST")) return createActor(allocator, store, backend, body, now_secs);
        if (std.mem.eql(u8, method, "GET")) {
            const list = store.listActorsJSON(allocator) catch return oom();
            return json("200 OK", list);
        }
        return errorResponse(allocator, "405 Method Not Allowed", "method not allowed");
    }

    // Fleet-level task index (the operator's cross-Actor view of the
    // ledger). An optional ?actorId= filters to one Actor — the same
    // rendering as the Actor-scoped list.
    if (std.mem.eql(u8, path, "/v1/tasks")) {
        if (!std.mem.eql(u8, method, "GET")) return errorResponse(allocator, "405 Method Not Allowed", "method not allowed");
        if (query.len > 0) {
            var it = std.mem.splitScalar(u8, query, '&');
            while (it.next()) |pair| {
                const eq = std.mem.indexOfScalar(u8, pair, '=') orelse
                    return errorResponse(allocator, "400 Bad Request", "malformed query parameter");
                const key = percentDecode(allocator, pair[0..eq]) catch return oom();
                defer allocator.free(key);
                if (std.mem.eql(u8, key, "actorId")) {
                    const actor_id = percentDecode(allocator, pair[eq + 1 ..]) catch return oom();
                    defer allocator.free(actor_id);
                    if (store.actorState(actor_id) == .missing) return notFound(allocator);
                    const list = store.tasksForActorJSON(allocator, actor_id) catch return oom();
                    return json("200 OK", list);
                }
            }
        }
        const list = store.listTasksJSON(allocator) catch return oom();
        return json("200 OK", list);
    }

    if (std.mem.startsWith(u8, path, "/v1/actors/")) {
        const sub = path["/v1/actors/".len..];
        if (sub.len == 0) return notFound(allocator);
        if (std.mem.endsWith(u8, sub, "/sleep") and std.mem.eql(u8, method, "POST")) {
            return sleepActor(allocator, store, backend, sub[0 .. sub.len - "/sleep".len], now_secs);
        }
        if (std.mem.endsWith(u8, sub, "/wake") and std.mem.eql(u8, method, "POST")) {
            return wakeActor(allocator, store, backend, sub[0 .. sub.len - "/wake".len], now_secs);
        }
        // Task assignment (KIP-35 Phase 1): the ledger records the goal,
        // then the /w/{id}/ proxy attempts delivery to the embedded
        // workbench. The ledger is the core service's record; the
        // workbench's goal state is the execution source of truth.
        // Clone (RL primitive, KIP-35 Phase 1): branch a new running
        // Actor from a sleeping one's checkpoint. The checkpoint files
        // are copied to the clone's own directory first (the clone's
        // restore must not race the source's next wake), then the
        // ledger records the clone with the copy as its checkpoint.
        if (std.mem.endsWith(u8, sub, "/clone") and std.mem.eql(u8, method, "POST")) {
            return cloneActorRoute(allocator, store, backend, sub[0 .. sub.len - "/clone".len], body, now_secs);
        }
        // Bulk reset (RL primitive, KIP-35 Phase 1): restore a batch of
        // Actors to their checkpoints — each id runs its own
        // sleep-then-wake cycle. Per-item outcomes; one failure does
        // not stop the batch.
        if (std.mem.eql(u8, sub, "bulk-reset") and std.mem.eql(u8, method, "POST")) {
            return bulkResetRoute(allocator, store, backend, body, now_secs);
        }
        if (std.mem.endsWith(u8, sub, "/tasks") and std.mem.eql(u8, method, "POST")) {
            return createTaskRoute(allocator, store, backend, sub[0 .. sub.len - "/tasks".len], body, now_secs, persist);
        }
        if (std.mem.endsWith(u8, sub, "/tasks") and std.mem.eql(u8, method, "GET")) {
            if (store.actorState(sub[0 .. sub.len - "/tasks".len]) == .missing) return notFound(allocator);
            const list = store.tasksForActorJSON(allocator, sub[0 .. sub.len - "/tasks".len]) catch return oom();
            return json("200 OK", list);
        }
        if (std.mem.indexOfScalar(u8, sub, '/') != null) {
            // /v1/actors/<id>/tasks/<taskId>: a single task's record.
            const slash = std.mem.indexOfScalar(u8, sub, '/').?;
            const actor_id = sub[0..slash];
            const rest = sub[slash + 1 ..];
            if (std.mem.eql(u8, rest, "tasks")) return notFound(allocator);
            if (std.mem.startsWith(u8, rest, "tasks/")) {
                if (!std.mem.eql(u8, method, "GET")) return errorResponse(allocator, "405 Method Not Allowed", "method not allowed");
                const task_id = rest["tasks/".len..];
                if (std.mem.indexOfScalar(u8, task_id, '/') != null) return notFound(allocator);
                if (store.actorState(actor_id) == .missing) return notFound(allocator);
                if (store.getTaskJSON(allocator, actor_id, task_id) catch return oom()) |record| return json("200 OK", record);
                return notFound(allocator);
            }
            return notFound(allocator);
        }
        if (std.mem.indexOfScalar(u8, sub, '/') != null) return notFound(allocator);
        if (std.mem.eql(u8, method, "GET")) {
            if (store.getActorJSON(allocator, sub) catch return oom()) |record| return json("200 OK", record);
            return notFound(allocator);
        }
        if (std.mem.eql(u8, method, "DELETE")) {
            // One lifecycle operation per Actor at a time: the gate is
            // held across validation, the runsc stop, and the store
            // commit, so a racing create/sleep/wake cannot interleave a
            // started sandbox past its own delete.
            store.lockActor(sub);
            defer store.unlockActor(sub);
            // The record must exist before the sandbox is touched: a
            // missing Actor answers 404 without ever invoking runsc.
            if (store.actorState(sub) == .missing) return notFound(allocator);
            // Render the response body BEFORE any side effect (same
            // ordering rule as the other mutating routes): an allocation
            // failure must leave the sandbox running and the record in
            // place, so the caller can retry the whole deletion.
            const msg = std.fmt.allocPrint(allocator, "{{\"deleted\":true,\"id\":\"{s}\"}}", .{sub}) catch return oom();
            // Standalone mode: stop the gVisor sandbox. .gone (runsc list
            // confirms no container remains) licenses the record removal;
            // .present keeps the Actor so a live sandbox never goes
            // untracked; an error stops the deletion outright.
            if (backend) |b| {
                const outcome = b.stop(sub) catch |err| {
                    allocator.free(msg);
                    return actorRuntimeError(allocator, err, "stop");
                };
                if (outcome == .present) {
                    allocator.free(msg);
                    return errorResponse(allocator, "409 Conflict", "sandbox still present; actor record kept");
                }
            }
            const deleted = store.deleteActor(sub) catch {
                allocator.free(msg);
                return oom();
            };
            if (!deleted) {
                allocator.free(msg);
                return notFound(allocator);
            }
            var resp = json("200 OK", msg);
            resp.mutated = true;
            return resp;
        }
        return errorResponse(allocator, "405 Method Not Allowed", "method not allowed");
    }

    if (std.mem.eql(u8, path, "/v1/warm-pool/claim")) {
        if (std.mem.eql(u8, method, "POST")) return claimWarmActor(allocator, store, backend, body, now_secs);
        return errorResponse(allocator, "405 Method Not Allowed", "method not allowed");
    }
    if (std.mem.eql(u8, path, "/v1/warm-pool/reconcile")) {
        if (std.mem.eql(u8, method, "POST")) return warmPoolReconcile(allocator, store, backend, now_secs);
        return errorResponse(allocator, "405 Method Not Allowed", "method not allowed");
    }

    if (std.mem.eql(u8, path, "/v1/images")) {
        if (std.mem.eql(u8, method, "POST")) {
            // Staging replaces the rootfs future Actors boot by default,
            // so a browser page must never drive it — not even a
            // loopback one the user happens to visit: a malicious page
            // could otherwise POST here (the request parses as JSON
            // without a preflight-triggering Content-Type) and point
            // the stager at a daemon-readable tarball. Browsers always
            // send Origin on POSTs and no browser client of this route
            // exists, so any present Origin is refused; requests
            // without one (curl, the control plane) are unaffected.
            if (origin_present) {
                return errorResponse(allocator, "403 Forbidden", "cross-origin browser requests are not accepted");
            }
            return stageImage(allocator, st, body);
        }
        return errorResponse(allocator, "405 Method Not Allowed", "method not allowed");
    }

    if (std.mem.eql(u8, path, "/v1/reconcile")) {
        if (std.mem.eql(u8, method, "GET")) return reconcileReport(allocator, store, backend, false);
        if (std.mem.eql(u8, method, "POST")) return reconcileReport(allocator, store, backend, true);
        return errorResponse(allocator, "405 Method Not Allowed", "method not allowed");
    }

    // Workbench proxy (KIP-35 D2): /w/{id}/... proxies into the
    // sandbox's embedded LoopX Workbench (:8796, supervised by sandboxd)
    // through the Worker runtime's exec path. The proxy is transparent
    // — the workbench's status and body pass through; transport failures
    // (unknown Actor, dead sandbox) answer 502.
    if (std.mem.startsWith(u8, path, "/w/")) {
        const rest = path["/w/".len..];
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return notFound(allocator);
        const id = rest[0..slash];
        const wb_path = rest[slash..];
        const rt_v = backend orelse return errorResponse(allocator, "503 Service Unavailable", "runtime not attached");
        // An Actor state check before the exec: a missing Actor answers
        // 404 without invoking runsc.
        if (store.actorState(id) == .missing) return notFound(allocator);
        // Hold the Actor's lifecycle gate across the proxy call so a
        // claim/sleep/wake/delete cannot interleave with an admitted
        // request, and refuse tenantless warm-pool Actors: no tenant
        // owns them yet, and work admitted before a claim binds would
        // be inherited by the claiming tenant.
        store.lockActor(id);
        defer store.unlockActor(id);
        // Re-check existence under the gate: the Actor may have been
        // deleted between the pre-gate check and this lock, and 404 must
        // beat the assignment refusal for a record that is already gone.
        if (store.actorState(id) == .missing) return notFound(allocator);
        if (!store.actorAssigned(id)) {
            return errorResponse(allocator, "403 Forbidden", "actor is not assigned to a tenant");
        }
        // The workbench receives the full request target: the path
        // after /w/{id} plus "?query" only when a query was present
        // (a path-only target stays path-only).
        var target_buf: ?[]u8 = null;
        defer if (target_buf) |t| allocator.free(t);
        const wb_target: []const u8 = blk: {
            if (query.len == 0) break :blk wb_path;
            target_buf = std.fmt.allocPrint(allocator, "{s}?{s}", .{ wb_path, query }) catch return oom();
            break :blk target_buf.?;
        };
        const wb = rt_v.workbenchRequest(allocator, id, method, wb_target, body) catch |err| switch (err) {
            error.OutOfMemory => return oom(),
            else => return errorResponse(allocator, "502 Bad Gateway", "workbench request failed"),
        };
        // Ownership of wb.body (and any status/content-type allocations)
        // transfers to the Response; main.handleRequest is the sole
        // owner that releases them after writing.
        var resp = json(wb.status, wb.body);
        resp.owned = true;
        resp.owned_status = wb.status_alloc;
        resp.owned_content_type = wb.content_type_alloc;
        resp.owned_location = wb.location;
        resp.content_length = wb.content_length;
        if (wb.content_type.len > 0) resp.content_type = wb.content_type;
        return resp;
    }

    return notFound(allocator);
}

fn notFound(allocator: std.mem.Allocator) Response {
    return errorResponse(allocator, "404 Not Found", "not found");
}

fn createSandbox(
    allocator: std.mem.Allocator,
    store: *state.Store,
    body: []const u8,
    now_secs: i64,
) Response {
    var req: CreateRequest = .{};
    // Keep the parsed value alive until store.create has copied the
    // fields: escaped JSON strings (\u0062 etc.) are arena-owned by the
    // parse result, and freeing it first made create() duplicate freed
    // memory.
    var parsed_owner: ?std.json.Parsed(CreateRequest) = null;
    defer if (parsed_owner) |p| p.deinit();
    if (body.len > 0) {
        parsed_owner = std.json.parseFromSlice(CreateRequest, allocator, body, .{ .ignore_unknown_fields = true }) catch {
            return errorResponse(allocator, "400 Bad Request", "invalid JSON body");
        };
        req = parsed_owner.?.value;
    }
    if (req.name.len == 0) {
        return errorResponse(allocator, "400 Bad Request", "name is required");
    }

    const id = store.create(req.name, req.tenantId, now_secs) catch return oom();
    // From here `id` is transferred to the response rollback (or freed
    // on the error paths below). If rendering the created record
    // fails, delete the just-created record again so the failed call
    // leaves no hidden mutation behind for a retry to duplicate.
    const record = blk: {
        const rendered = store.getJSON(allocator, id) catch {
            _ = store.delete(id) catch {};
            allocator.free(id);
            return oom();
        };
        if (rendered == null) {
            _ = store.delete(id) catch {};
            allocator.free(id);
            return oom();
        }
        break :blk rendered.?;
    };
    var resp = json("201 Created", record);
    resp.mutated = true;
    resp.rollback = .{ .created_id = id };
    return resp;
}

const WorkerRequest = struct {
    capacity: u32 = 1,
};

fn createWorker(
    allocator: std.mem.Allocator,
    store: *state.Store,
    body: []const u8,
    now_secs: i64,
) Response {
    var req: WorkerRequest = .{};
    if (body.len > 0) {
        const parsed = std.json.parseFromSlice(WorkerRequest, allocator, body, .{ .ignore_unknown_fields = true }) catch {
            return errorResponse(allocator, "400 Bad Request", "invalid JSON body");
        };
        defer parsed.deinit();
        req = parsed.value;
    }
    if (req.capacity == 0) {
        return errorResponse(allocator, "400 Bad Request", "capacity must be >= 1");
    }

    const id = store.createWorker(req.capacity, now_secs) catch return oom();
    defer allocator.free(id);
    const record = (store.getWorkerJSON(allocator, id) catch null) orelse {
        var resp = oom();
        // Cleanup can fail if an Actor was assigned before we could undo
        // the create. Persist the Worker that remains in the store.
        _ = store.deleteWorker(id) catch {
            resp.mutated = true;
        };
        return resp;
    };
    var resp = json("201 Created", record);
    resp.mutated = true;
    return resp;
}

const ActorRequest = struct {
    name: []const u8 = "",
    tenantId: []const u8 = "",
    /// Optional sandbox image rootfs (standalone mode); defaults to the
    /// shipped sandbox image.
    image: []const u8 = "",
};

fn createActor(
    allocator: std.mem.Allocator,
    store: *state.Store,
    backend: ?runtime.Backend,
    body: []const u8,
    now_secs: i64,
) Response {
    var req: ActorRequest = .{};
    // Keep the parsed value alive until scheduleActor has copied the
    // fields: escaped JSON strings (\u0061 etc.) are arena-owned by the
    // parse result, and a block-scoped defer freed the arena before
    // scheduleActor duplicated req.name/req.tenantId (same ownership
    // rule as createSandbox above).
    var parsed_owner: ?std.json.Parsed(ActorRequest) = null;
    defer if (parsed_owner) |p| p.deinit();
    if (body.len > 0) {
        parsed_owner = std.json.parseFromSlice(ActorRequest, allocator, body, .{ .ignore_unknown_fields = true }) catch {
            return errorResponse(allocator, "400 Bad Request", "invalid JSON body");
        };
        req = parsed_owner.?.value;
    }
    if (req.name.len == 0) {
        return errorResponse(allocator, "400 Bad Request", "name is required");
    }
    // The warm-pool name namespaces are reserved: an ordinary
    // tenant-less Actor carrying one would be indistinguishable from
    // pool membership and could be claimed or TTL-reclaimed.
    if (warm_pool.isReservedName(req.name)) {
        return errorResponse(allocator, "400 Bad Request", "name is reserved for warm pool actors");
    }

    const scheduled = store.scheduleActor(req.tenantId, req.name, now_secs) catch |err| switch (err) {
        error.NoCapacity => return errorResponse(allocator, "503 Service Unavailable", "no worker capacity available"),
        else => return oom(),
    };
    defer {
        allocator.free(scheduled.id);
        allocator.free(scheduled.worker_id);
    }
    // One lifecycle operation per Actor at a time (see the DELETE route):
    // the gate is taken right after scheduling so the runtime phase
    // (createBundle + start) cannot interleave with a concurrent DELETE
    // of the just-scheduled id.
    store.lockActor(scheduled.id);
    defer store.unlockActor(scheduled.id);
    // Re-validate under the gate: a DELETE that acquired the gate first
    // already removed the record, and the sandbox must not start without
    // it. The scheduling is rolled back (never persisted, so nothing to
    // undo on disk).
    if (store.actorState(scheduled.id) != .running) {
        _ = store.deleteActor(scheduled.id) catch {};
        return errorResponse(allocator, "409 Conflict", "actor was concurrently deleted");
    }
    // With a runtime attached (standalone mode), start the gVisor
    // sandbox for the new Actor. A failed start rolls the scheduling
    // back: the Actor never exists with a sandbox that is not running.
    if (backend) |b| {
        const rootfs = if (req.image.len > 0) req.image else config.default_rootfs;
        b.createBundle(scheduled.id, rootfs) catch |err| {
            // Cluster create can fail after scheduling a Pod: if its
            // cleanup cannot confirm absence, keep the Actor tracked
            // (.maybe_created) so reconciliation can reclaim the
            // surviving Pod instead of orphaning it.
            const effect: ContainerEffect = if (err == error.PodCleanupIncomplete) .maybe_created else .nothing_created;
            return actorRuntimeFailed(allocator, store, backend, scheduled.id, err, "create bundle", effect);
        };
        b.start(scheduled.id) catch |err|
            return actorRuntimeFailed(allocator, store, backend, scheduled.id, err, "start", .maybe_created);
    }
    const record = (store.getActorJSON(allocator, scheduled.id) catch null) orelse {
        var resp = oom();
        // The render failed after the sandbox started. The sandbox must
        // not outlive its record: stop it first, and only a confirmed-gone
        // stop licenses removing the record — otherwise the Actor is kept
        // (persisted, rollback = .none) so the live sandbox stays tracked
        // instead of going untracked to satisfy a 500.
        if (backend) |b| {
            const outcome = b.stop(scheduled.id) catch {
                resp.mutated = true;
                return resp;
            };
            switch (outcome) {
                .present => {
                    resp.mutated = true;
                    return resp;
                },
                .gone => b.removeSandboxFiles(scheduled.id),
            }
        }
        _ = store.deleteActor(scheduled.id) catch {
            resp.mutated = true;
        };
        return resp;
    };
    var resp = json("201 Created", record);
    resp.mutated = true;
    return resp;
}

/// Every error exit after createTask has already mutated the store: report
/// mutated=true so main.handleRequest persists the task ledger record
/// (and any status update) instead of letting memory and disk diverge.
fn mutated(resp: Response) Response {
    var r = resp;
    r.mutated = true;
    return r;
}

/// Response for a goal the workbench already accepted but whose ledger
/// response could not be completed. Identifies the task and warns against
/// resubmission; `body` is caller-owned and transfers to the Response.
fn acceptedWarningResponse(body: []u8, task_id: []u8) Response {
    var resp = json("500 Internal Server Error", body);
    resp.mutated = true;
    resp.delivered_task_id = task_id;
    return resp;
}

/// Transfers ownership of the prepared task-id copy out of its local slot.
fn takeDeliveredId(slot: *?[]u8) []u8 {
    const id = slot.*.?;
    slot.* = null;
    return id;
}

/// libc-backed file helpers for the clone route (the repo's std.c
/// convention — stable across both supported Zig versions).
fn dirExists(path: []const u8) bool {
    var buf: [512]u8 = undefined;
    const c = runtime.cstr(&buf, path) orelse return false;
    const dir = std.c.opendir(c) orelse return false;
    _ = std.c.closedir(dir);
    return true;
}

/// Recursively copies a directory tree (files and subdirectories; the
/// checkpoint image is a CRIU file tree). Best effort per entry: a
/// failed copy aborts the whole clone (the caller rolls back).
pub fn copyDir(allocator: std.mem.Allocator, src: []const u8, dst: []const u8) !void {
    // mkdir -p for the destination (the clone's checkpoint parent does
    // not exist yet — the Actor id was just allocated).
    try runtime.mkdirp(dst);
    var s_buf: [512]u8 = undefined;
    const s_c = runtime.cstr(&s_buf, src) orelse return error.InvalidPath;
    const dir = std.c.opendir(s_c) orelse return error.CopyFailed;
    defer _ = std.c.closedir(dir);
    while (std.c.readdir(dir)) |entry_ptr| {
        const entry: *std.c.dirent = @ptrCast(entry_ptr);
        const name = std.mem.sliceTo(&entry.name, 0);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        const child_src = std.fmt.allocPrint(allocator, "{s}/{s}", .{ src, name }) catch return error.OutOfMemory;
        defer allocator.free(child_src);
        const child_dst = std.fmt.allocPrint(allocator, "{s}/{s}", .{ dst, name }) catch return error.OutOfMemory;
        defer allocator.free(child_dst);
        var cs_buf: [512]u8 = undefined;
        var cd_buf: [512]u8 = undefined;
        const cs = runtime.cstr(&cs_buf, child_src) orelse return error.InvalidPath;
        const cd = runtime.cstr(&cd_buf, child_dst) orelse return error.InvalidPath;
        // The dirent's type byte (both platforms spell it `type`;
        // DT_DIR = 0x4) avoids a stat call — the macOS std.c Stat shape
        // differs between the two supported versions.
        if (entry.type == 0x4) {
            try copyDir(allocator, child_src, child_dst);
        } else {
            // Regular file: copy the bytes.
            const in = std.c.fopen(cs, "rb") orelse return error.CopyFailed;
            defer _ = std.c.fclose(in);
            const out = std.c.fopen(cd, "wb") orelse return error.CopyFailed;
            defer _ = std.c.fclose(out);
            var buf: [16384]u8 = undefined;
            while (true) {
                // fread answers 0 on EOF *and* on a read error (the
                // exact trap kube.zig documents): distinguish them with
                // ferror, and check fwrite — a disk-full or short write
                // must fail the copy, not silently truncate the
                // checkpoint.
                const n = std.c.fread(&buf, 1, buf.len, in);
                if (n == 0) break;
                if (std.c.fwrite(&buf, 1, n, out) != n) return error.CopyFailed;
            }
        }
    }
}

/// POST /v1/actors/{id}/clone: branches a new sleeping Actor from a
/// sleeping one's checkpoint (the RL clone primitive). The clone is
/// recorded as SLEEPING with its own checkpoint copy — it has no
/// sandbox yet, so the reconcile invariant (a sleeping Actor owns no
/// container) holds; the caller wakes it like any other checkpointed
/// Actor, and that wake's restore starts the clone's sandbox from the
/// copied checkpoint.
///
/// Ordering: the source's lifecycle gate is held across the whole
/// operation (the copy must not race a concurrent wake, which would
/// invalidate the checkpoint being read); the checkpoint files land
/// before the ledger commits; and any failure after the ledger
/// reservation rolls the record back AND removes the partially copied
/// directory — "the clone was rolled back" then means both.
fn cloneActorRoute(
    allocator: std.mem.Allocator,
    store: *state.Store,
    backend: ?runtime.Backend,
    source_id: []const u8,
    body: []const u8,
    now_secs: i64,
) Response {
    const b = backend orelse return errorResponse(allocator, "503 Service Unavailable", "runtime not attached");
    // The lifecycle gate: the copy must not race a concurrent wake
    // (which re-reads the checkpoint) or delete (which removes it).
    store.lockActor(source_id);
    defer store.unlockActor(source_id);
    if (store.actorState(source_id) == .missing) return notFound(allocator);
    const Parsed = struct { name: []const u8 = "", tenantId: []const u8 = "" };
    const parsed = std.json.parseFromSlice(Parsed, allocator, body, .{ .ignore_unknown_fields = true }) catch {
        return errorResponse(allocator, "400 Bad Request", "invalid JSON body");
    };
    defer parsed.deinit();
    if (parsed.value.name.len == 0) {
        return errorResponse(allocator, "400 Bad Request", "name is required");
    }
    // Only a checkpointed Actor can be cloned.
    if (store.actorState(source_id) != .sleeping) {
        return errorResponse(allocator, "409 Conflict", "actor is not sleeping; only a checkpointed Actor can be cloned");
    }
    const src_ckpt = b.checkpointDir(allocator, source_id) catch |err| switch (err) {
        error.OutOfMemory => return oom(),
        else => return errorResponse(allocator, "502 Bad Gateway", "checkpoint path unavailable"),
    };
    defer allocator.free(src_ckpt);
    if (!dirExists(src_ckpt)) {
        return errorResponse(allocator, "409 Conflict", "source checkpoint directory is missing; the Actor cannot be cloned");
    }
    const source = (store.getActorCopy(source_id) catch return oom()) orelse return notFound(allocator);
    defer state.freeActorFields(allocator, source);
    const tenant = if (parsed.value.tenantId.len > 0) parsed.value.tenantId else source.tenant_id;

    // Reserve the clone (a sleeping Actor with a placeholder ref; the
    // real ref is the clone's own directory, known only after the id
    // is allocated).
    const cloned = store.cloneActor(source_id, tenant, parsed.value.name, "pending", now_secs) catch |err| switch (err) {
        error.UnknownActor => return notFound(allocator),
        error.WrongState => return errorResponse(allocator, "409 Conflict", "actor is not sleeping; only a checkpointed Actor can be cloned"),
        error.NoCapacity => return errorResponse(allocator, "409 Conflict", "no Worker capacity for the clone"),
        error.OutOfMemory => return oom(),
    };
    defer allocator.free(cloned.id);
    defer allocator.free(cloned.worker_id);

    // The clone's checkpoint copy. Any failure from here rolls the
    // ledger record back AND removes the partially copied directory.
    const clone_ckpt = b.checkpointDir(allocator, cloned.id) catch |err| switch (err) {
        error.OutOfMemory => return oom(),
        else => return errorResponse(allocator, "502 Bad Gateway", "checkpoint path unavailable"),
    };
    defer allocator.free(clone_ckpt);
    copyDir(allocator, src_ckpt, clone_ckpt) catch |err| switch (err) {
        error.OutOfMemory => return oom(),
        else => {
            _ = store.deleteActor(cloned.id) catch {};
            removeTree(clone_ckpt);
            return errorResponse(allocator, "502 Bad Gateway", "checkpoint copy failed; the clone was rolled back");
        },
    };
    // The checkpoint_ref is the clone's own copy — a failure here is
    // fatal to the clone (a sleeping Actor without a restorable
    // checkpoint must not persist).
    const ref_ok = store.setCheckpointRef(cloned.id, clone_ckpt, now_secs) catch false;
    if (!ref_ok) {
        _ = store.deleteActor(cloned.id) catch {};
        removeTree(clone_ckpt);
        return errorResponse(allocator, "502 Bad Gateway", "clone checkpoint reference failed; the clone was rolled back");
    }
    const record = (store.getActorJSON(allocator, cloned.id) catch return oom()) orelse return oom();
    var resp = json("201 Created", record);
    resp.mutated = true;
    return resp;
}

/// removeTree deletes a directory tree (the clone rollback's file
/// half). Best effort: a failure leaves the directory for the
/// operator, but the ledger record is already gone.
fn removeTree(path: []const u8) void {
    var buf: [512]u8 = undefined;
    const c = runtime.cstr(&buf, path) orelse return;
    const dir = std.c.opendir(c) orelse return;
    defer _ = std.c.closedir(dir);
    while (std.c.readdir(dir)) |entry_ptr| {
        const entry: *std.c.dirent = @ptrCast(entry_ptr);
        const name = std.mem.sliceTo(&entry.name, 0);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        var child_buf: [512]u8 = undefined;
        const child = std.fmt.bufPrint(&child_buf, "{s}/{s}", .{ path, name }) catch continue;
        var child_c_buf: [512]u8 = undefined;
        const child_c = runtime.cstr(&child_c_buf, child) orelse continue;
        if (entry.type == 0x4) {
            removeTree(child);
        } else {
            _ = std.c.unlink(child_c);
        }
    }
    _ = std.c.rmdir(c);
}

/// POST /v1/actors/{id}/tasks: records the goal in the ledger, then/// POST /v1/actors/{id}/tasks: records the goal in the ledger, then
/// attempts delivery through the workbench proxy (a fixed seam path —
/// the workbench's goal API is loopx's to evolve; the ledger is the
/// core service's contract). The ledger records `dispatched` before the
/// attempt and `accepted`/`failed` after it, so a proxy failure is
/// visible without losing the assignment.
fn createTaskRoute(
    allocator: std.mem.Allocator,
    store: *state.Store,
    backend: ?runtime.Backend,
    actor_id: []const u8,
    body: []const u8,
    now_secs: i64,
    persist: ?PersistFn,
) Response {
    if (store.actorState(actor_id) == .missing) return notFound(allocator);
    // One lifecycle operation per Actor at a time (see the /w/ route):
    // hold the gate across admission, task creation, and delivery so a
    // claim/sleep/wake/delete cannot interleave with an admitted goal.
    store.lockActor(actor_id);
    defer store.unlockActor(actor_id);
    // Re-check existence under the gate, then refuse tenantless warm-pool
    // Actors: a goal admitted before a claim binds would be inherited by
    // the claiming tenant (same boundary as the /w/ proxy).
    if (store.actorState(actor_id) == .missing) return notFound(allocator);
    if (!store.actorAssigned(actor_id)) {
        return errorResponse(allocator, "403 Forbidden", "actor is not assigned to a tenant");
    }
    const Parsed = struct { goalText: []const u8 = "" };
    const parsed = std.json.parseFromSlice(Parsed, allocator, body, .{ .ignore_unknown_fields = true }) catch {
        return errorResponse(allocator, "400 Bad Request", "invalid JSON body");
    };
    defer parsed.deinit();
    if (parsed.value.goalText.len == 0) {
        return errorResponse(allocator, "400 Bad Request", "goalText is required");
    }
    // Only a running Actor can take work: a sleeping Actor's workbench
    // is not reachable (the sandbox is stopped).
    if (store.actorState(actor_id) != .running) {
        return errorResponse(allocator, "409 Conflict", "actor is not running; wake it before assigning work");
    }
    // The returned Task's fields are store-owned (the ledger holds
    // them; store.deinit frees them) — the route must not free them.
    const task = store.createTask(actor_id, parsed.value.goalText, now_secs) catch |err| switch (err) {
        error.UnknownActor => return notFound(allocator),
        error.Overflow => return errorResponse(allocator, "500 Internal Server Error", "task id counter exhausted"),
        error.OutOfMemory => return oom(),
    };
    _ = task.id;
    // Prepared before delivery: if the workbench accepts the goal, every
    // subsequent error exit can identify the task and warn against
    // resubmission without allocating.
    var accepted_warning: ?[]u8 = null;
    defer if (accepted_warning) |w| allocator.free(w);
    // Own a copy of the task id: deleteActor can reclaim the task record
    // once the lifecycle gate is released, before main finishes writing.
    var delivered_id: ?[]u8 = null;
    defer if (delivered_id) |id| allocator.free(id);

    // Delivery attempt through the proxy. The workbench's goal-draft
    // seam is the alpha's fixed path; a transport failure marks the
    // task failed (the ledger keeps it — retry is a new POST).
    if (backend) |b| {
        // Prepare both terminal-status buffers and the post-acceptance
        // warning body before delivery so no allocation can fail after
        // the workbench has acted on the goal. The store takes ownership
        // of the installed status buffer (rec.status is freed on later
        // updates and store.deinit).
        const accepted_buf = allocator.dupe(u8, state.task_accepted) catch return mutated(oom());
        var accepted_used = false;
        defer if (!accepted_used) allocator.free(accepted_buf);
        const failed_buf = allocator.dupe(u8, state.task_failed) catch return mutated(oom());
        var failed_used = false;
        defer if (!failed_used) allocator.free(failed_buf);
        accepted_warning = std.fmt.allocPrint(allocator, "{{\"error\":\"workbench accepted the goal; task response could not be completed; do not resubmit\",\"taskId\":\"{s}\"}}", .{task.id}) catch return mutated(oom());
        delivered_id = allocator.dupe(u8, task.id) catch return mutated(oom());

        // Make the `dispatched` ledger record durable BEFORE the
        // irreversible workbench delivery: a persist failure must not
        // leave a goal delivered with no recoverable record. Mark the
        // record `failed` when the gate refuses delivery, so a later
        // snapshot cannot publish an unsent task as `dispatched`.
        if (persist) |p| {
            if (!p(allocator, store)) {
                if (store.setPreparedTaskStatus(task.id, failed_buf, now_secs)) failed_used = true;
                return mutated(errorResponse(allocator, "500 Internal Server Error", "state persist failed; task not delivered"));
            }
        }

        // Serialize the decoded goal, never interpolate it raw between
        // JSON quotes: quotes, backslashes and newlines must reach the
        // workbench as the same string.
        var fwd = std.array_list.Managed(u8).init(allocator);
        defer fwd.deinit();
        fwd.appendSlice("{\"goalText\":\"") catch return mutated(oom());
        state.appendEscapedJSON(&fwd, parsed.value.goalText) catch return mutated(oom());
        fwd.appendSlice("\"}") catch return mutated(oom());
        const wb_path = "/api/loopx/goal-draft";
        var observed_code: u16 = 0;
        const wb = b.workbenchRequestObserved(allocator, actor_id, "POST", wb_path, fwd.items, &observed_code) catch {
            if (observed_code >= 200 and observed_code < 300) {
                // The workbench accepted the goal; only copying its
                // response failed. Do not record a confirmed failure.
                if (store.setPreparedTaskStatus(task.id, accepted_buf, now_secs)) accepted_used = true;
                const warn = accepted_warning.?;
                accepted_warning = null;
                return acceptedWarningResponse(warn, takeDeliveredId(&delivered_id));
            }
            if (!store.setPreparedTaskStatus(task.id, failed_buf, now_secs)) return mutated(oom());
            failed_used = true;
            return mutated(errorResponse(allocator, "502 Bad Gateway", "workbench delivery failed; the task is recorded as failed"));
        };
        defer wb.deinit(allocator);
        const status_is_2xx = wb.status.len >= 3 and std.mem.startsWith(u8, wb.status, "2");
        // A nonzero curl exit or a post-head cluster failure can leave
        // wb.status at the local "502 Bad Gateway" fallback even though a
        // 2xx status line was observed. Never record that as failed.
        if (status_is_2xx or (observed_code >= 200 and observed_code < 300)) {
            const recorded = store.setPreparedTaskStatus(task.id, accepted_buf, now_secs);
            if (recorded) accepted_used = true;
            if (!status_is_2xx or !recorded) {
                const warn = accepted_warning.?;
                accepted_warning = null;
                return acceptedWarningResponse(warn, takeDeliveredId(&delivered_id));
            }
        } else {
            // The workbench answered but not with success: the ledger
            // keeps the task as failed, and the caller sees the delivery
            // failure (retry is a new POST).
            if (!store.setPreparedTaskStatus(task.id, failed_buf, now_secs)) return mutated(oom());
            failed_used = true;
            return mutated(errorResponse(allocator, "502 Bad Gateway", "workbench delivery failed; the task is recorded as failed"));
        }
    }

    const maybe_record = store.getTaskJSON(allocator, actor_id, task.id) catch null;
    const record = maybe_record orelse {
        if (accepted_warning) |warn| {
            accepted_warning = null;
            return acceptedWarningResponse(warn, takeDeliveredId(&delivered_id));
        }
        return mutated(oom());
    };
    var resp = json("201 Created", record);
    resp.mutated = true;
    // The workbench has accepted this goal; main.handleRequest must keep
    // the ledger record and warn against resubmission if its final
    // snapshot fails.
    if (backend != null) resp.delivered_task_id = takeDeliveredId(&delivered_id);
    return resp;
}

/// POST /v1/actors/bulk-reset: restores a batch of Actors to their
/// checkpoints (the RL bulk-reset primitive). Each id runs
/// sleep-then-wake (running: checkpoint + restore; sleeping: restore
/// only). The batch is sequential — one Actor's lifecycle gate
/// serializes its own cycle, and a failed item is reported and skipped,
/// never aborting the rest. The response lists per-item outcomes so the
/// caller can retry exactly the failures.
fn bulkResetRoute(
    allocator: std.mem.Allocator,
    store: *state.Store,
    backend: ?runtime.Backend,
    body: []const u8,
    now_secs: i64,
) Response {
    const Parsed = struct { ids: []const []const u8 = &.{} };
    const parsed = std.json.parseFromSlice(Parsed, allocator, body, .{ .ignore_unknown_fields = true }) catch {
        return errorResponse(allocator, "400 Bad Request", "invalid JSON body");
    };
    defer parsed.deinit();
    if (parsed.value.ids.len == 0) {
        return errorResponse(allocator, "400 Bad Request", "ids is required (non-empty)");
    }
    var out = std.array_list.Managed(u8).init(allocator);
    var reset: usize = 0;
    var failed: usize = 0;
    // Any sub-handler that already mutated the store (a committed
    // sleep is an irreversible runsc checkpoint + stop). A batch whose
    // sleeps all committed but whose wakes all failed has reset == 0,
    // and main.zig only persists mutated responses — reporting
    // mutated=false there would ack a store the state file cannot
    // recover (on restart the Actor is resurrected running with no
    // sandbox).
    var any_mutated = false;
    out.appendSlice("{\"results\":[") catch return oom();
    for (parsed.value.ids, 0..) |id, i| {
        if (i > 0) out.append(',') catch return oom();
        // sleep (skipped for already-sleeping Actors — its 409 counts
        // as progress) + wake, reusing the single-Actor handlers' gates
        // and rollbacks.
        const sleep_resp = sleepActor(allocator, store, backend, id, now_secs);
        any_mutated = any_mutated or sleep_resp.mutated;
        const sleep_ok = std.mem.startsWith(u8, sleep_resp.status, "2") or
            std.mem.eql(u8, sleep_resp.status, "409 Conflict");
        if (!sleep_ok) {
            failed += 1;
            appendResetResult(&out, id, false, "sleep", sleep_resp.status) catch return oom();
            if (sleep_resp.owned) allocator.free(sleep_resp.body);
            continue;
        }
        if (sleep_resp.owned) allocator.free(sleep_resp.body);
        const wake_resp = wakeActor(allocator, store, backend, id, now_secs);
        any_mutated = any_mutated or wake_resp.mutated;
        const wake_ok = std.mem.startsWith(u8, wake_resp.status, "2");
        if (wake_ok) {
            reset += 1;
            appendResetResult(&out, id, true, "", "") catch return oom();
        } else {
            failed += 1;
            appendResetResult(&out, id, false, "wake", wake_resp.status) catch return oom();
        }
        if (wake_resp.owned) allocator.free(wake_resp.body);
    }
    out.appendSlice("],\"reset\":") catch return oom();
    var num_buf: [32]u8 = undefined;
    out.appendSlice(std.fmt.bufPrint(&num_buf, "{d}", .{reset}) catch return oom()) catch return oom();
    out.appendSlice(",\"failed\":") catch return oom();
    out.appendSlice(std.fmt.bufPrint(&num_buf, "{d}", .{failed}) catch return oom()) catch return oom();
    out.appendSlice("}") catch return oom();
    // The response body owns the buffer (the api convention: the
    // array_list is drained into the slice, the caller frees it).
    var resp = json("200 OK", out.toOwnedSlice() catch return oom());
    resp.mutated = reset > 0 or any_mutated;
    return resp;
}

/// Appends one bulk-reset per-item result object. The batch reports
/// every item, so a failure is a result, not an error.
fn appendResetResult(out: *std.array_list.Managed(u8), id: []const u8, ok: bool, stage: []const u8, err: []const u8) !void {
    try out.appendSlice("{\"id\":\"");
    try state.appendEscapedJSON(out, id);
    if (ok) {
        try out.appendSlice("\",\"reset\":true}");
        return;
    }
    try out.appendSlice("\",\"reset\":false,\"stage\":\"");
    try state.appendEscapedJSON(out, stage);
    try out.appendSlice("\",\"error\":\"");
    try state.appendEscapedJSON(out, err);
    try out.appendSlice("\"}");
}

fn sleepActor(
    allocator: std.mem.Allocator,
    store: *state.Store,
    backend: ?runtime.Backend,
    id: []const u8,
    now_secs: i64,
) Response {
    if (id.len == 0) return notFound(allocator);
    // One lifecycle operation per Actor at a time (see the DELETE route).
    store.lockActor(id);
    defer store.unlockActor(id);
    // Reserve the store transition first: it validates the Actor's state
    // and prepares every replacement field, so absent and already-sleeping
    // Actors never reach runsc, and no allocation is left for after the
    // checkpoint.
    var res = switch (store.reserveSleep(id) catch return oom()) {
        .missing => return notFound(allocator),
        .wrong_state => return errorResponse(allocator, "409 Conflict", "actor is not running"),
        .reserved => |r| r,
    };
    defer res.deinit(store.allocator);
    // Checkpoint stops the sandbox; only then does the Actor claim its
    // sleeping state. A failed checkpoint releases the reservation and
    // leaves the Actor running — the correct user-visible outcome.
    if (backend) |b| b.checkpoint(id) catch |err| return actorRuntimeError(allocator, err, "checkpoint");
    // Commit is allocation-free: a stopped sandbox can never be left
    // marked running by a late allocation failure.
    if (!store.commitSleep(id, &res, now_secs)) return notFound(allocator);
    const maybe_record = store.getActorJSON(allocator, id) catch {
        // The sleep committed but rendering failed: report it as mutated
        // so the caller still persists the successful transition instead
        // of letting memory and disk diverge (rollback = .none).
        var resp = oom();
        resp.mutated = true;
        return resp;
    };
    const record = maybe_record orelse return notFound(allocator);
    var resp = json("200 OK", record);
    resp.mutated = true;
    return resp;
}

fn wakeActor(
    allocator: std.mem.Allocator,
    store: *state.Store,
    backend: ?runtime.Backend,
    id: []const u8,
    now_secs: i64,
) Response {
    if (id.len == 0) return notFound(allocator);
    // One lifecycle operation per Actor at a time (see the DELETE route).
    store.lockActor(id);
    defer store.unlockActor(id);
    // Reserve Worker capacity and prepare the transition BEFORE any
    // runsc invocation: an absent/running Actor and a full cluster answer
    // 404/409/503 without invoking runsc, and the reserved slot is held
    // (the transient waking status occupies capacity) so no other Actor
    // can take it while the sandbox is being restored.
    var res = switch (store.beginWake(id, now_secs) catch |err| switch (err) {
        error.NoCapacity => return errorResponse(allocator, "503 Service Unavailable", "no worker capacity available"),
        else => return oom(),
    }) {
        .missing => return notFound(allocator),
        .wrong_state => return errorResponse(allocator, "409 Conflict", "actor is not sleeping"),
        .reserved => |r| r,
    };
    defer res.deinit(store.allocator);
    // Restore resumes the sandbox from its checkpoint; failure rolls the
    // reservation back so the Actor stays sleeping on its original Worker
    // with its checkpoint intact (the slot is released with it). The
    // rollback is a store mutation: the response carries mutated so the
    // rolled-back sleeping state persists — otherwise a crash before the
    // next mutation would leave the transient waking status on disk.
    if (backend) |b| {
        b.restore(id) catch |err| {
            store.rollbackWake(id, &res);
            var resp = actorRuntimeError(allocator, err, "restore");
            resp.mutated = true;
            return resp;
        };
    }
    if (!store.commitWake(id, &res)) return notFound(allocator);
    const maybe_record = store.getActorJSON(allocator, id) catch {
        // The wake committed but rendering failed: report it as mutated
        // so the caller still persists the successful transition.
        var resp = oom();
        resp.mutated = true;
        return resp;
    };
    const record = maybe_record orelse return notFound(allocator);
    var resp = json("200 OK", record);
    resp.mutated = true;
    return resp;
}
