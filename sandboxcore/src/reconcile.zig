//! Worker reconciliation: converge the Actor state machine with what
//! `runsc list` actually reports (KIP-35 Phase 1 follow-up to the
//! standalone Worker).
//!
//! The Actor store and the runsc runtime are separate authorities, and
//! they can drift: the daemon crashed between a mutation and its
//! persist, a host lost its containers, an operator deleted a sandbox
//! by hand, a checkpoint left a stopped container behind. collect()
//! builds the difference; heal() applies only the changes that cannot
//! be wrong — dropping containers nothing owns or that a sleeping
//! Actor already checkpointed past. Everything whose recovery needs a
//! policy decision (restart the Actor? mark it lost? re-schedule?)
//! is reported, never auto-applied.
//!
//! Healing is runtime-side only: no Actor record changes, so a healed
//! reconcile needs no store persist (this is why the POST route answers
//! with mutated=false).

const std = @import("std");
const runtime = @import("runtime.zig");
const state = @import("state.zig");

pub const Error = error{ OutOfMemory, RunscFailed };

pub const Kind = enum {
    /// The Actor claims running but no container lists: a crash, a lost
    /// host, or a manual runsc delete. Not auto-healed (restart vs
    /// mark-lost is a policy decision).
    sandbox_missing,
    /// The Actor claims running and its container lists, but runsc's
    /// own state for it is not "running" (created/stopped/...). Not
    /// auto-healed (delete vs start is a policy decision).
    sandbox_not_running,
    /// A sleeping Actor (checkpoint saved) still has a container listed:
    /// the post-checkpoint container is stale. Healed by stopping it.
    unexpected_container,
    /// A container no Actor claims at all: a deleted Actor's leftover,
    /// or one that never got its record. Healed by stopping it and
    /// removing its files.
    orphan_container,
};

pub const Drift = struct {
    kind: Kind,
    /// The Actor involved ("" for orphan_container).
    actor_id: []const u8 = "",
    actor_status: []const u8 = "",
    /// The container id heal() must stop (for an Actor, its own id).
    container_id: []const u8 = "",
    /// runsc's own state word for the container ("" when absent).
    container_state: []const u8 = "",
};

pub const Report = struct {
    items: []Drift,
    /// How many drift items heal() applied.
    healed: usize = 0,
    /// How many were left for a policy decision.
    unhealed: usize = 0,

    pub fn deinit(self: Report, allocator: std.mem.Allocator) void {
        for (self.items) |item| freeDriftFields(allocator, item);
        allocator.free(self.items);
    }
};

/// Releases one drift item's owned (possibly empty) strings.
fn freeDriftFields(allocator: std.mem.Allocator, item: Drift) void {
    allocator.free(item.actor_id);
    allocator.free(item.actor_status);
    allocator.free(item.container_id);
    allocator.free(item.container_state);
}

/// Collects the drift between the store's Actor inventory and runsc's
/// container list. Both authorities are read once each, so the report is
/// a consistent pair of snapshots rather than a mid-flight interleaving.
pub fn collect(allocator: std.mem.Allocator, store: *state.Store, backend: runtime.Backend) Error!Report {
    const actors = store.actorStatuses(allocator) catch return error.OutOfMemory;
    defer state.Store.freeActorStatuses(allocator, actors);
    const containers = backend.listSandboxes(allocator) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.RunscFailed,
    };
    defer runtime.Runtime.freeContainersAlloc(allocator, containers);

    var items = std.ArrayList(Drift).initCapacity(allocator, 0) catch return error.OutOfMemory;
    errdefer {
        for (items.items) |item| freeDriftFields(allocator, item);
        items.deinit(allocator);
    }

    // Actor → container cross-check.
    for (actors) |actor| {
        const row = findContainer(containers, actor.id);
        if (std.mem.eql(u8, actor.status, state.actor_running)) {
            if (row == null) {
                const item = blk: {
                    const actor_id = try allocator.dupe(u8, actor.id);
                    errdefer allocator.free(actor_id);
                    const actor_status = try allocator.dupe(u8, actor.status);
                    errdefer allocator.free(actor_status);
                    const container_id = try allocator.dupe(u8, actor.id);
                    break :blk Drift{
                        .kind = .sandbox_missing,
                        .actor_id = actor_id,
                        .actor_status = actor_status,
                        .container_id = container_id,
                    };
                };
                errdefer freeDriftFields(allocator, item);
                items.append(allocator, item) catch return error.OutOfMemory;
            } else if (!std.mem.eql(u8, row.?.state, "running")) {
                const item = blk: {
                    const actor_id = try allocator.dupe(u8, actor.id);
                    errdefer allocator.free(actor_id);
                    const actor_status = try allocator.dupe(u8, actor.status);
                    errdefer allocator.free(actor_status);
                    const container_id = try allocator.dupe(u8, actor.id);
                    errdefer allocator.free(container_id);
                    const container_state = try allocator.dupe(u8, row.?.state);
                    break :blk Drift{
                        .kind = .sandbox_not_running,
                        .actor_id = actor_id,
                        .actor_status = actor_status,
                        .container_id = container_id,
                        .container_state = container_state,
                    };
                };
                errdefer freeDriftFields(allocator, item);
                items.append(allocator, item) catch return error.OutOfMemory;
            }
        } else if (std.mem.eql(u8, actor.status, state.actor_sleeping)) {
            // A checkpoint already saved the sandbox's state: anything
            // still listing is stale.
            if (row != null) {
                const item = blk: {
                    const actor_id = try allocator.dupe(u8, actor.id);
                    errdefer allocator.free(actor_id);
                    const actor_status = try allocator.dupe(u8, actor.status);
                    errdefer allocator.free(actor_status);
                    const container_id = try allocator.dupe(u8, actor.id);
                    errdefer allocator.free(container_id);
                    const container_state = try allocator.dupe(u8, row.?.state);
                    break :blk Drift{
                        .kind = .unexpected_container,
                        .actor_id = actor_id,
                        .actor_status = actor_status,
                        .container_id = container_id,
                        .container_state = container_state,
                    };
                };
                errdefer freeDriftFields(allocator, item);
                items.append(allocator, item) catch return error.OutOfMemory;
            }
        }
        // waking is transient and protected by the lifecycle gate; a
        // wedge there is the gate's recovery problem, not drift.
    }

    // Container → Actor cross-check: containers nothing claims.
    for (containers) |container| {
        if (findActor(actors, container.id) != null) continue;
        const item = blk: {
            const actor_id = try allocator.dupe(u8, "");
            errdefer allocator.free(actor_id);
            const actor_status = try allocator.dupe(u8, "");
            errdefer allocator.free(actor_status);
            const container_id = try allocator.dupe(u8, container.id);
            errdefer allocator.free(container_id);
            const container_state = try allocator.dupe(u8, container.state);
            break :blk Drift{
                .kind = .orphan_container,
                .actor_id = actor_id,
                .actor_status = actor_status,
                .container_id = container_id,
                .container_state = container_state,
            };
        };
        errdefer freeDriftFields(allocator, item);
        items.append(allocator, item) catch return error.OutOfMemory;
    }

    const owned = items.toOwnedSlice(allocator) catch return error.OutOfMemory;
    // collect reports drift without classifying it: heal() owns the
    // healed/unhealed accounting (which items its policy could apply).
    return .{ .items = owned };
}

/// Applies the safe healings to a collected report (which it takes by
/// value and returns with healed/unhealed filled in). Healing never
/// touches Actor records: it stops containers that no live Actor owns
/// and removes their files when runsc confirms they are gone. A stop
/// that cannot confirm (.present) keeps the item unhealed rather than
/// dropping a possibly-live container.
///
/// Stopping is destructive, so each healable item's premise is
/// re-verified under the Actor's lifecycle gate against a fresh status
/// snapshot before acting: collect's snapshot predates its runsc list,
/// and a lifecycle transition landing in between (a create whose record
/// append missed the snapshot but whose container made the list, or a
/// wake restoring a container under the gate) would otherwise read as an
/// orphan/stale container and kill a live, owned sandbox. Items whose
/// premise no longer holds stay unhealed with no runsc call issued.
pub fn heal(backend: runtime.Backend, store: *state.Store, report: Report) Error!Report {
    var healed: usize = 0;
    var unhealed: usize = 0;
    for (report.items) |item| switch (item.kind) {
        .sandbox_missing, .sandbox_not_running => unhealed += 1,
        .unexpected_container, .orphan_container => {
            // Re-check the premise under the Actor's lifecycle gate:
            // wake holds the same gate while restoring a container, so
            // a stop between a pre-loop snapshot and the heal could
            // kill a live restored sandbox. Taking a fresh status
            // snapshot inside the gate for each item also closes the
            // window created by earlier items' stops.
            store.lockActor(item.container_id);
            defer store.unlockActor(item.container_id);
            const current = store.actorStatuses(store.allocator) catch return error.OutOfMemory;
            defer state.Store.freeActorStatuses(store.allocator, current);
            if (!premiseHolds(current, item)) {
                unhealed += 1;
                continue;
            }
            const outcome = backend.stop(item.container_id) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    // runsc list failed mid-heal: cannot prove the
                    // container is gone, so leave it counted as
                    // unhealed rather than assuming.
                    unhealed += 1;
                    continue;
                },
            };
            switch (outcome) {
                .gone => {
                    backend.removeSandboxFiles(item.container_id);
                    healed += 1;
                },
                // The container still lists: the stop did not land, and
                // a live sandbox must not be counted as cleaned up.
                .present => unhealed += 1,
            }
        },
    };
    return .{ .items = report.items, .healed = healed, .unhealed = unhealed };
}

/// Whether a healable item's premise still holds against a fresh
/// inventory snapshot: an orphan must still have no owning Actor, and
/// an unexpected container's Actor must still be sleeping (a woken
/// Actor legitimately owns its restored container).
fn premiseHolds(fresh: []state.Store.ActorStatus, item: Drift) bool {
    return switch (item.kind) {
        .orphan_container => findActor(fresh, item.container_id) == null,
        .unexpected_container => blk: {
            const owner = findActor(fresh, item.actor_id) orelse break :blk false;
            break :blk std.mem.eql(u8, owner.status, state.actor_sleeping);
        },
        else => false,
    };
}

fn findContainer(containers: []runtime.Container, id: []const u8) ?*const runtime.Container {
    for (containers) |*row| {
        if (std.mem.eql(u8, row.id, id)) return row;
    }
    return null;
}

fn findActor(actors: []state.Store.ActorStatus, id: []const u8) ?*const state.Store.ActorStatus {
    for (actors) |*actor| {
        if (std.mem.eql(u8, actor.id, id)) return actor;
    }
    return null;
}

/// Renders a report as JSON for the reconcile routes.
pub fn reportJSON(allocator: std.mem.Allocator, report: Report) ![]u8 {
    var out = std.array_list.Managed(u8).init(allocator);
    defer out.deinit();
    try out.appendSlice("{\"items\":[");
    for (report.items, 0..) |item, i| {
        if (i > 0) try out.append(',');
        try out.appendSlice("{\"kind\":\"");
        try out.appendSlice(@tagName(item.kind));
        try out.appendSlice("\",\"actorId\":\"");
        try out.appendSlice(item.actor_id);
        try out.appendSlice("\",\"actorStatus\":\"");
        try out.appendSlice(item.actor_status);
        try out.appendSlice("\",\"containerId\":\"");
        try out.appendSlice(item.container_id);
        try out.appendSlice("\",\"containerState\":\"");
        try out.appendSlice(item.container_state);
        try out.appendSlice("\"}");
    }
    try out.appendSlice("],\"healed\":");
    var num_buf: [24]u8 = undefined;
    try out.appendSlice(std.fmt.bufPrint(&num_buf, "{d}", .{report.healed}) catch return error.OutOfMemory);
    try out.appendSlice(",\"unhealed\":");
    var num_buf2: [24]u8 = undefined;
    try out.appendSlice(std.fmt.bufPrint(&num_buf2, "{d}", .{report.unhealed}) catch return error.OutOfMemory);
    try out.append('}');
    return out.toOwnedSlice();
}
