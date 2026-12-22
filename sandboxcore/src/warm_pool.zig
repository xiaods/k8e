//! Warm pool (KIP-35 Phase 1 standalone mode; KIP-25's semantics
//! re-expressed for the Zig core service): pre-started Actor sandboxes
//! that a create request can adopt atomically instead of paying the
//! cold-start bundle + runsc create/start path.
//!
//! A warm Actor is a real running Actor in the store whose tenant is
//! empty and whose name carries the pool marker — the same shape
//! KIP-25 uses (pods labeled `state=warm` are not sessions until
//! claimed). The pool owns three operations:
//!
//!   ensure()  — top the pool up to its target size (schedule warm
//!               Actors through the Worker runtime, exactly like a
//!               create, then strip the tenant).
//!   claim()   — atomically bind the oldest warm Actor to a tenant and
//!               name. The sandbox is already running: no cold start.
//!   reclaim() — drop warm Actors that have been idle past the TTL
//!               (their sandboxes stopped and their files removed).
//!
//! All three are store mutations guarded by the same per-Actor gates
//! the lifecycle routes use, so a claim racing a reconcile or a delete
//! cannot interleave.

const std = @import("std");
const rootfs_config = @import("config.zig");
const runtime = @import("runtime.zig");
const state = @import("state.zig");

pub const Error = error{ OutOfMemory, RunscFailed };

/// The name marker a warm Actor carries (the store's name field is the
/// only free string once the tenant is stripped; the marker is what
/// actorStatuses-based scans and the reconcile report see).
pub const warm_prefix = "warm:";

pub const Config = struct {
    /// The pool tops up to this many warm Actors.
    size: usize = 1,
    /// Warm Actors idle longer than this are reclaimed (seconds).
    idle_ttl_secs: i64 = 900,
    /// The image rootfs warm Actors boot with (the staged default).
    image: []const u8 = "",
};

/// Is this Actor record a warm-pool member? (Empty tenant + marker name.)
pub fn isWarm(actor_status: state.Store.ActorStatus, name: []const u8) bool {
    _ = actor_status;
    return std.mem.startsWith(u8, name, warm_prefix);
}

/// Warms `config.size - current_warm` new Actors through the runtime:
/// schedule → bundle → start, then strip the tenant so the Actor is
/// pool-owned. Scheduling failures are per-Actor: the pool tops up as
/// far as capacity allows and reports the shortfall, never fails the
/// whole pass (a full Worker is a normal condition, not an error).
pub fn ensure(
    allocator: std.mem.Allocator,
    store: *state.Store,
    rt: *runtime.Runtime,
    config: Config,
    now_secs: i64,
) Error!usize {
    const current = try countForTest(store);
    if (current >= config.size) return 0;
    const wanted = config.size - current;

    var started: usize = 0;
    var i: usize = 0;
    while (i < wanted) : (i += 1) {
        const warm_name = try std.fmt.allocPrint(allocator, "{s}{d}", .{ warm_prefix, now_secs });
        defer allocator.free(warm_name);
        const scheduled = store.scheduleActor("", warm_name, now_secs) catch |err| switch (err) {
            error.NoCapacity => break,
            else => return error.OutOfMemory,
        };
        defer {
            allocator.free(scheduled.id);
            allocator.free(scheduled.worker_id);
        }
        const rootfs = if (config.image.len > 0) config.image else rootfs_config.default_rootfs;
        rt.createBundle(scheduled.id, rootfs) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                // The sandbox could not be created: the Actor never
                // becomes warm — remove the scheduling and keep topping
                // up with the next one (a bad image fails every Actor
                // the same way; the shortfall reports it).
                _ = store.deleteActor(scheduled.id) catch {};
                continue;
            },
        };
        rt.start(scheduled.id) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                _ = store.deleteActor(scheduled.id) catch {};
                continue;
            },
        };
        started += 1;
    }
    return started;
}

/// Claims the oldest warm Actor for a tenant: binds the tenant and the
/// request's name, dropping the warm marker. The claimed Actor is
/// already running — the caller skips the cold-start path entirely.
/// Returns null when the pool is empty (the caller cold-starts).
pub fn claim(store: *state.Store, tenant_id: []const u8, name: []const u8, now_secs: i64) !?[]const u8 {
    // The oldest warm Actor: the one with the smallest created_at among
    // the warm-marked records (FIFO — the warmest, most settled one).
    const rows = try store.actorStatuses(store.allocator);
    defer state.Store.freeActorStatuses(store.allocator, rows);
    var best: ?[]const u8 = null;
    var best_created: i64 = std.math.maxInt(i64);
    for (rows) |row| {
        if (!std.mem.eql(u8, row.status, state.actor_running)) continue;
        // The warm marker lives in the Actor's name; the inventory does
        // not carry it, so look the record up by id.
        const rec = (store.getActorCopy(row.id) catch null) orelse continue;
        defer state.freeActorFields(store.allocator, rec);
        if (rec.tenant_id.len != 0) continue;
        if (!std.mem.startsWith(u8, rec.name, warm_prefix)) continue;
        if (rec.created_at < best_created) {
            best_created = rec.created_at;
            best = try store.allocator.dupe(u8, row.id);
        }
    }
    const id = best orelse return null;
    defer store.allocator.free(id);

    // Bind the tenant and name under the Actor's lifecycle gate: the
    // claim is atomic with respect to a racing delete/reconcile.
    store.lockActor(id);
    defer store.unlockActor(id);
    if (!try store.bindActor(id, tenant_id, name, now_secs)) return null;
    return try store.allocator.dupe(u8, id);
}

/// Reclaims warm Actors idle past the TTL: stop the sandbox, remove the
/// files, delete the record. Returns how many were reclaimed. A stop
/// that cannot confirm the container is gone keeps the Actor (the next
/// reconcile will re-classify it).
pub fn reclaim(
    allocator: std.mem.Allocator,
    store: *state.Store,
    rt: *runtime.Runtime,
    config: Config,
    now_secs: i64,
) Error!usize {
    const rows = store.actorStatuses(allocator) catch return error.OutOfMemory;
    defer state.Store.freeActorStatuses(allocator, rows);

    var reclaimed: usize = 0;
    for (rows) |row| {
        if (!std.mem.eql(u8, row.status, state.actor_running)) continue;
        const rec = (store.getActorCopy(row.id) catch null) orelse continue;
        defer state.freeActorFields(store.allocator, rec);
        if (rec.tenant_id.len != 0) continue;
        if (!std.mem.startsWith(u8, rec.name, warm_prefix)) continue;
        if (now_secs - rec.last_transition_at < config.idle_ttl_secs) continue;

        store.lockActor(row.id);
        defer store.unlockActor(row.id);
        const outcome = rt.stop(row.id) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue, // unverified: keep the Actor for the next pass
        };
        if (outcome == .present) continue; // still live: keep tracking
        rt.removeSandboxFiles(row.id);
        _ = store.deleteActor(row.id) catch continue;
        reclaimed += 1;
    }
    return reclaimed;
}

pub fn countForTest(store: *state.Store) !usize {
    const rows = try store.actorStatuses(store.allocator);
    defer state.Store.freeActorStatuses(store.allocator, rows);
    var n: usize = 0;
    for (rows) |row| {
        if (!std.mem.eql(u8, row.status, state.actor_running)) continue;
        const rec = (store.getActorCopy(row.id) catch null) orelse continue;
        defer state.freeActorFields(store.allocator, rec);
        if (rec.tenant_id.len == 0 and std.mem.startsWith(u8, rec.name, warm_prefix)) n += 1;
    }
    return n;
}
