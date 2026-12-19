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
//!   ANY    /w/{id}/...          workbench proxy seam — 501 until Spike B
//!
//! Route bodies are allocated with `allocator` and must be freed by the
//! caller (Response.owned marks the static ones that must not be freed).

const std = @import("std");
const config = @import("config.zig");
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
    method: []const u8,
    path: []const u8,
    body: []const u8,
    now_secs: i64,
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

    // Workbench proxy seam (KIP-35 D2): each sandbox's embedded LoopX
    // Workbench becomes reachable at /w/{id}/ once Spike B wires the
    // authenticated proxy through the core service.
    if (std.mem.startsWith(u8, path, "/w/")) {
        return errorResponse(
            allocator,
            "501 Not Implemented",
            "workbench proxy not wired yet; lands with KIP-35 Spike B",
        );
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
