//! Cluster-mode node takeover (KIP-35 Phase 2 — Cluster GA: node
//! takeover, per-node capacity, gVisor scheduling).
//!
//! When a Kubernetes node disappears or goes NotReady, its Pods can
//! remain in the API's inventory with `spec.nodeName` pointing at a
//! node that can no longer run them. This module answers the policy
//! question — WHICH pods must leave a dead node, and WHICH of those
//! correspond to live Actors that should be rescheduled — as a pure
//! function over the API's node and Pod lists, so the decision is
//! testable without a cluster and the I/O layer (ClusterRuntime)
//! executes the resulting plan.
//!
//! Fail-closed: a node's readiness is decided ONLY by an explicit
//! `status.conditions[type=Ready].status == "True"` entry. A node with
//! missing or empty conditions is NOT treated as ready — scheduling a
//! new sandbox onto a node of unknown readiness is worse than failing
//! the operation loudly.

const std = @import("std");

pub const Error = error{
    /// /api/v1/nodes or /api/v1/pods was not a parseable list.
    InventoryMalformed,
    OutOfMemory,
};

/// A managed Pod's placement from the API's PodList.
pub const PodLocation = struct {
    name: []const u8,
    /// `spec.nodeName` — "" when the scheduler has not placed it yet.
    node: []const u8,
    /// `metadata.deletionTimestamp` present — the Pod is terminating.
    deleting: bool,
};

/// One Pod the takeover must remove (and, if an Actor is active,
/// reschedule on a Ready node).
pub const Takeover = struct {
    actor_id: []const u8,
    /// The node it was pinned to (diagnostics).
    dead_node: []const u8,
    /// True when the Actor is active in the core's ledger and a
    /// replacement Pod must be scheduled; false for an orphan Pod
    /// (deleted Actor) that is simply cleaned up.
    reschedule: bool,
};

/// The diff between the cluster's Pod inventory and the Ready node set.
pub const Plan = struct {
    ready_nodes: [][]const u8,
    takeovers: []Takeover,
    /// Count of managed Pods whose node is Ready (untouched).
    healthy: usize,
    /// Count of terminating Pods on dead nodes (untouched — Kubernetes
    /// is already deleting them; scheduling before they free the name
    /// would 409).
    draining: usize,

    pub fn deinit(self: *Plan, allocator: std.mem.Allocator) void {
        for (self.ready_nodes) |n| allocator.free(n);
        allocator.free(self.ready_nodes);
        for (self.takeovers) |t| {
            allocator.free(t.actor_id);
            allocator.free(t.dead_node);
        }
        allocator.free(self.takeovers);
    }
};

/// Parses `/api/v1/nodes` into the names of Ready nodes (input order).
/// Fail-closed: a node without an explicit Ready=True condition is
/// excluded, and a malformed document is InventoryMalformed — the
/// caller must never fall back to treating an empty list as "all ready".
pub fn parseReadyNodes(allocator: std.mem.Allocator, body: []const u8) Error![]const []const u8 {
    const Doc = struct {
        items: ?[]const struct {
            metadata: ?struct { name: ?[]const u8 = null } = null,
            status: ?struct {
                conditions: ?[]const struct {
                    type: ?[]const u8 = null,
                    status: ?[]const u8 = null,
                } = null,
            } = null,
        } = null,
    };
    var parsed = std.json.parseFromSlice(Doc, allocator, body, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InventoryMalformed,
    };
    defer parsed.deinit();
    const items = parsed.value.items orelse return error.InventoryMalformed;
    var out = std.ArrayList([]const u8).initCapacity(allocator, 0) catch return error.OutOfMemory;
    errdefer {
        for (out.items) |n| allocator.free(n);
        out.deinit(allocator);
    }
    for (items) |item| {
        const name = if (item.metadata) |m| (m.name orelse "") else "";
        if (name.len == 0) continue;
        const conditions = if (item.status) |s| (s.conditions orelse &.{}) else &.{};
        var ready = false;
        for (conditions) |c| {
            if (std.mem.eql(u8, c.type orelse "", "Ready") and
                std.mem.eql(u8, c.status orelse "", "True"))
            {
                ready = true;
                break;
            }
        }
        if (!ready) continue;
        const duped = try allocator.dupe(u8, name);
        try out.append(allocator, duped);
    }
    const slice = try out.toOwnedSlice(allocator);
    out.deinit(allocator);
    return slice;
}

/// Parses `/api/v1/pods?labelSelector=...` into placements. Only
/// metadata.name, metadata.deletionTimestamp, and spec.nodeName are
/// required; every other Pod field is ignored.
pub fn parsePodLocations(allocator: std.mem.Allocator, body: []const u8) Error![]PodLocation {
    const Doc = struct {
        items: ?[]const struct {
            metadata: ?struct {
                name: ?[]const u8 = null,
                deletionTimestamp: ?[]const u8 = null,
            } = null,
            spec: ?struct { nodeName: ?[]const u8 = null } = null,
        } = null,
    };
    var parsed = std.json.parseFromSlice(Doc, allocator, body, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InventoryMalformed,
    };
    defer parsed.deinit();
    const items = parsed.value.items orelse return error.InventoryMalformed;
    var out = std.ArrayList(PodLocation).initCapacity(allocator, 0) catch return error.OutOfMemory;
    errdefer out.deinit(allocator);
    for (items) |item| {
        const name: []const u8 = if (item.metadata) |m| (m.name orelse "") else "";
        if (name.len == 0) return error.InventoryMalformed;
        const node: []const u8 = if (item.spec) |s| (s.nodeName orelse "") else "";
        const deleting = if (item.metadata) |m| (m.deletionTimestamp orelse @as([]const u8, "")).len > 0 else false;
        try out.append(allocator, .{ .name = name, .node = node, .deleting = deleting });
    }
    return out.toOwnedSlice(allocator);
}

/// Builds the takeover plan: a non-terminating Pod pinned to a node
/// that is NOT in `ready_nodes` is orphaned (delete) or taken over
/// (delete + reschedule) depending on `active_ids`. An unscheduled Pod
/// (node == "") has no dead node to recover from and is left alone;
/// a terminating Pod on a dead node is counted as draining, never
/// recreated while its name is still held.
pub fn plan(
    allocator: std.mem.Allocator,
    ready_nodes: []const []const u8,
    pods: []const PodLocation,
    active_ids: *const std.StringHashMap(void),
) Error!Plan {
    var ready_set = std.StringHashMap(void).init(allocator);
    defer ready_set.deinit();
    for (ready_nodes) |n| try ready_set.put(n, {});

    const out_ready = try allocator.alloc([]const u8, ready_nodes.len);
    var ready_filled: usize = 0;
    errdefer {
        for (out_ready[0..ready_filled]) |n| allocator.free(n);
        allocator.free(out_ready);
    }
    for (ready_nodes) |n| {
        out_ready[ready_filled] = try allocator.dupe(u8, n);
        ready_filled += 1;
    }

    var takeovers = std.ArrayList(Takeover).initCapacity(allocator, 0) catch return error.OutOfMemory;
    errdefer {
        for (takeovers.items) |t| {
            allocator.free(t.actor_id);
            allocator.free(t.dead_node);
        }
        takeovers.deinit(allocator);
    }
    var healthy: usize = 0;
    var draining: usize = 0;
    for (pods) |pod| {
        if (pod.node.len == 0) continue; // not scheduled yet
        if (ready_set.contains(pod.node)) {
            healthy += 1;
            continue;
        }
        if (pod.deleting) {
            draining += 1;
            continue;
        }
        const actor_id = try allocator.dupe(u8, pod.name);
        const dead_node = try allocator.dupe(u8, pod.node);
        try takeovers.append(allocator, .{
            .actor_id = actor_id,
            .dead_node = dead_node,
            .reschedule = active_ids.contains(pod.name),
        });
    }
    return .{
        .ready_nodes = out_ready,
        .takeovers = try takeovers.toOwnedSlice(allocator),
        .healthy = healthy,
        .draining = draining,
    };
}

/// The execution report handed back to the HTTP layer (JSON body
/// owned by the caller).
pub const Report = struct {
    body: []u8,
};

/// One item's outcome in a takeover execution.
pub const Outcome = struct {
    actor_id: []const u8,
    /// "taken_over", "deleted_orphan", or "failed".
    result: []const u8,
    /// Failure stage ("delete" / "reschedule") when result == "failed".
    stage: []const u8 = "",
    /// Error name when result == "failed".
    err: []const u8 = "",
};

/// Formats a takeover report as JSON. Every string is passed through
/// appendEscapedJSON (state.zig's escaping convention) so an actor id
/// or error name from the API cannot break the response document.
/// Formats a takeover report as JSON. Every string is passed through
/// state.appendEscapedJSON (the repo's escaping convention) so an
/// actor id or error name from the API cannot break the response.
pub fn reportJSON(allocator: std.mem.Allocator, outcomes: []const Outcome, ready_count: usize, healthy: usize, draining: usize) ![]u8 {
    var out = std.array_list.Managed(u8).init(allocator);
    errdefer out.deinit();
    var taken_over: usize = 0;
    var failed: usize = 0;
    for (outcomes) |o| {
        if (std.mem.eql(u8, o.result, "taken_over")) taken_over += 1;
        if (std.mem.eql(u8, o.result, "failed")) failed += 1;
    }
    try out.appendSlice("{\"readyNodes\":");
    try appendUsize(&out, ready_count);
    try out.appendSlice(",\"healthy\":");
    try appendUsize(&out, healthy);
    try out.appendSlice(",\"draining\":");
    try appendUsize(&out, draining);
    try out.appendSlice(",\"takenOver\":");
    try appendUsize(&out, taken_over);
    try out.appendSlice(",\"failed\":");
    try appendUsize(&out, failed);
    try out.appendSlice(",\"results\":[");
    for (outcomes, 0..) |o, i| {
        if (i > 0) try out.append(',');
        try out.appendSlice("{\"id\":");
        try appendQuoted(&out, o.actor_id);
        try out.appendSlice(",\"result\":");
        try appendQuoted(&out, o.result);
        if (o.stage.len > 0) {
            try out.appendSlice(",\"stage\":");
            try appendQuoted(&out, o.stage);
        }
        if (o.err.len > 0) {
            try out.appendSlice(",\"error\":");
            try appendQuoted(&out, o.err);
        }
        try out.append('}');
    }
    try out.appendSlice("]}");
    return out.toOwnedSlice();
}

fn appendQuoted(out: *std.array_list.Managed(u8), s: []const u8) !void {
    try out.append('"');
    try @import("state.zig").appendEscapedJSON(out, s);
    try out.append('"');
}

fn appendUsize(out: *std.array_list.Managed(u8), value: usize) !void {
    var buf: [32]u8 = undefined;
    try out.appendSlice(std.fmt.bufPrint(&buf, "{d}", .{value}) catch return error.OutOfMemory);
}
