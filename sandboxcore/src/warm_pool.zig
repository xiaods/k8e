//! Warm pool (KIP-35 Phase 1 standalone mode; KIP-25's semantics
//! re-expressed for the Zig core service): pre-started Actor sandboxes
//! that a create request can adopt atomically instead of paying the
//! cold-start bundle + runsc create/start path.
//!
//! A warm Actor is a real running Actor in the store whose tenant is
//! empty and whose name carries the pool marker — the same shape
//! KIP-25 uses (pods labeled `state=warm` are not sessions until
//! claimed). An Actor still starting carries the warming marker
//! instead: it occupies scheduling capacity but is invisible to
//! claim/count/reclaim until startup succeeds and it is published
//! under the ready marker. The pool owns three operations:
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
/// Marker for a scheduled Actor whose bundle/start has not succeeded
/// yet. Deliberately NOT a `warm:` prefix match, so claim, reclaim,
/// and the pool count all ignore it until ensure publishes it.
pub const warming_prefix = "warming:";
/// Marker for a startup failure whose container could not be
/// confirmed gone: the record stays tracked for Worker reconciliation
/// but is claimable by nobody and never reclaimed by the pool.
pub const recovery_prefix = "warm-recovery:"; // not a `warm:` match

/// Serializes concurrent ensure passes: the top-up decision (count,
/// then schedule the shortfall) must be one pool-wide critical
/// section or two racing passes both schedule against the same
/// missing slots and overshoot the target. A plain atomic spinlock
/// (std.Thread.Mutex is gone in the Zig versions built here, same
/// constraint as the store's StoreLock); held across runtime calls,
/// but it is the pool lock, never the store mutex.
var ensure_lock: std.atomic.Mutex = .unlocked;

fn lockEnsure() void {
    while (!ensure_lock.tryLock()) {
        std.Thread.yield() catch {};
    }
}

fn unlockEnsure() void {
    ensure_lock.unlock();
}

pub const Config = struct {
    /// The pool tops up to this many warm Actors.
    size: usize = 1,
    /// Warm Actors idle longer than this are reclaimed (seconds).
    idle_ttl_secs: i64 = 900,
    /// The image rootfs warm Actors boot with (the staged default).
    image: []const u8 = "",
};

/// Is this Actor a published warm-pool member? (Empty tenant + the
/// ready marker.) Tenant-ful records never match, so an ordinary
/// session that happens to carry the prefix is not pool-owned here;
/// the create route additionally reserves the prefix namespaces (see
/// isReservedName) so ordinary tenant-less Actors cannot collide.
pub fn isWarm(tenant_id: []const u8, name: []const u8) bool {
    return tenant_id.len == 0 and std.mem.startsWith(u8, name, warm_prefix);
}

/// Are these pool-owned name namespaces reserved against ordinary
/// Actor creation (ready, warming, and recovery markers)?
pub fn isReservedName(name: []const u8) bool {
    return std.mem.startsWith(u8, name, warm_prefix) or
        std.mem.startsWith(u8, name, warming_prefix) or
        std.mem.startsWith(u8, name, recovery_prefix);
}

/// Warms `config.size - current_warm` new Actors through the runtime:
/// schedule (under the warming marker) → bundle → start → publish
/// under the ready marker, all under the Actor's lifecycle gate.
/// Scheduling failures are per-Actor: the pool tops up as
/// far as capacity allows and reports the shortfall, never fails the
/// whole pass (a full Worker is a normal condition, not an error).
pub fn ensure(
    allocator: std.mem.Allocator,
    store: *state.Store,
    backend: runtime.Backend,
    config: Config,
    now_secs: i64,
) Error!usize {
    // One top-up decision at a time (see ensure_lock): count and
    // schedule-the-shortfall must not interleave with a racing pass.
    lockEnsure();
    defer unlockEnsure();
    const current = countForTest(store) catch return error.OutOfMemory;
    if (current >= config.size) return 0;
    const wanted = config.size - current;

    var started: usize = 0;
    var i: usize = 0;
    while (i < wanted) : (i += 1) {
        // Schedule under the warming marker: the record occupies
        // capacity immediately (scheduleActor registers it running)
        // but no scan can claim or reclaim it until startup succeeds
        // and it is renamed to the ready marker below.
        const warming_name = std.fmt.allocPrint(allocator, "{s}{d}", .{ warming_prefix, now_secs }) catch return error.OutOfMemory;
        defer allocator.free(warming_name);
        const scheduled = store.scheduleActor("", warming_name, now_secs) catch |err| switch (err) {
            error.NoCapacity => break,
            else => return error.OutOfMemory,
        };
        defer {
            allocator.free(scheduled.id);
            allocator.free(scheduled.worker_id);
        }
        // Same lifecycle coordination as the cold-create route: take
        // the Actor's gate right after scheduling, re-validate under
        // it, and hold it through startup and any cleanup.
        store.lockActor(scheduled.id);
        defer store.unlockActor(scheduled.id);
        if (store.actorState(scheduled.id) != .running) {
            // Concurrently deleted before the gate was acquired: the
            // sandbox must not start without its record.
            _ = store.deleteActor(scheduled.id) catch {};
            continue;
        }
        // Prepare the post-startup names BEFORE any runtime effect:
        // after a successful start, publication must not depend on a
        // fresh allocation succeeding, or an OOM there would strand
        // a running container under the warming marker forever
        // (invisible to claim, count, and reclaim alike).
        const ready_name = std.fmt.allocPrint(allocator, "{s}{d}", .{ warm_prefix, now_secs }) catch {
            backend.removeSandboxFiles(scheduled.id);
            _ = store.deleteActor(scheduled.id) catch {};
            return error.OutOfMemory;
        };
        defer allocator.free(ready_name);
        const recovery_name = std.fmt.allocPrint(allocator, "{s}{d}", .{ recovery_prefix, now_secs }) catch {
            backend.removeSandboxFiles(scheduled.id);
            _ = store.deleteActor(scheduled.id) catch {};
            return error.OutOfMemory;
        };
        defer allocator.free(recovery_name);
        const rootfs = if (config.image.len > 0) config.image else rootfs_config.default_rootfs;
        backend.createBundle(scheduled.id, rootfs) catch |err| {
            if (err == error.PodCleanupIncomplete) {
                // A Pod may still exist: keep the reservation under the
                // recovery marker — never claimable, never pool-reclaimed
                // — so reconciliation can reclaim it.
                _ = store.bindActor(scheduled.id, "", recovery_name, now_secs) catch {};
                continue;
            }
            // No container was created: remove partial bundle files
            // and the warming reservation (it must not linger as a
            // claimable-looking running record, and must not count
            // toward the pool target), then keep topping up — a bad
            // image fails every Actor the same way and the shortfall
            // reports it. OOM still cleans up before propagating.
            backend.removeSandboxFiles(scheduled.id);
            _ = store.deleteActor(scheduled.id) catch {};
            if (err == error.OutOfMemory) return error.OutOfMemory;
            continue;
        };
        backend.start(scheduled.id) catch |err| {
            // The container may exist: only release the scheduling
            // slot once its absence is confirmed gone. If it cannot
            // be confirmed, keep the record tracked for Worker
            // reconciliation under the recovery marker — never
            // claimable, never pool-reclaimed.
            const gone = (backend.stop(scheduled.id) catch null) == .gone;
            if (gone) {
                backend.removeSandboxFiles(scheduled.id);
                _ = store.deleteActor(scheduled.id) catch {};
            } else {
                _ = store.bindActor(scheduled.id, "", recovery_name, now_secs) catch {};
            }
            if (err == error.OutOfMemory) return error.OutOfMemory;
            continue;
        };
        // Startup succeeded: publish as ready warm membership under
        // the gate using the pre-allocated name. bindActor can still
        // fail allocating its internal copies; that failure gets the
        // same verified cleanup as a failed start (stop, delete only
        // once gone, else retain under the recovery marker) so a
        // running Actor is never stranded under the warming marker.
        if (!(store.bindActor(scheduled.id, "", ready_name, now_secs) catch false)) {
            const gone = (backend.stop(scheduled.id) catch null) == .gone;
            if (gone) {
                backend.removeSandboxFiles(scheduled.id);
                _ = store.deleteActor(scheduled.id) catch {};
            } else {
                _ = store.bindActor(scheduled.id, "", recovery_name, now_secs) catch {};
            }
            return error.OutOfMemory;
        }
        started += 1;
    }
    return started;
}

/// Claims the oldest warm Actor for a tenant: binds the tenant and the
/// request's name, dropping the warm marker. The claimed Actor is
/// already running — the caller skips the cold-start path entirely.
/// Returns null when the pool is empty (the caller cold-starts).
pub fn claim(store: *state.Store, tenant_id: []const u8, name: []const u8, now_secs: i64) !?[]const u8 {
    // Scan for the oldest warm Actor (FIFO — smallest created_at),
    // re-validate it under its lifecycle gate, and only then bind.
    // The re-validation is what makes the claim atomic: a candidate
    // claimed, slept, or deleted between scan and gate is dropped
    // and the scan restarts instead of rebinding another tenant's
    // (or a dead) Actor. Each restart follows a state change that
    // excludes the dropped candidate, so the loop terminates.
    while (true) {
        const rows = try store.actorStatuses(store.allocator);
        defer state.Store.freeActorStatuses(store.allocator, rows);
        var best: ?[]const u8 = null;
        // The scan must release the current candidate on every error
        // exit (a later getActorCopy or replacement allocation can
        // fail after best was set). Ownership moves to `id` below:
        // best is nulled there so this errdefer cannot double-free.
        errdefer if (best) |b| store.allocator.free(b);
        var best_created: i64 = std.math.maxInt(i64);
        for (rows) |row| {
            if (!std.mem.eql(u8, row.status, state.actor_running)) continue;
            // The warm marker lives in the Actor's name; the inventory
            // does not carry it, so look the record up by id. Missing
            // records (deleted mid-scan) are skipped; allocation
            // failure propagates instead of silently dropping a
            // candidate.
            const rec = (try store.getActorCopy(row.id)) orelse continue;
            defer state.freeActorFields(store.allocator, rec);
            if (!isWarm(rec.tenant_id, rec.name)) continue;
            if (rec.created_at < best_created) {
                // Allocate the replacement BEFORE freeing the current
                // candidate: on allocation failure the errdefer above
                // releases the still-valid best exactly once.
                const replacement = try store.allocator.dupe(u8, row.id);
                if (best) |prev| store.allocator.free(prev);
                best = replacement;
                best_created = rec.created_at;
            }
        }
        const id = best orelse return null;
        best = null;
        defer store.allocator.free(id);

        store.lockActor(id);
        defer store.unlockActor(id);
        const rec = (try store.getActorCopy(id)) orelse continue;
        defer state.freeActorFields(store.allocator, rec);
        if (!std.mem.eql(u8, rec.status, state.actor_running) or !isWarm(rec.tenant_id, rec.name)) continue;
        // Allocate the returned id BEFORE the bind commits, so no
        // allocation failure can strand a bound Actor behind an
        // error the caller cannot attribute or persist.
        const result = try store.allocator.dupe(u8, id);
        errdefer store.allocator.free(result);
        if (!try store.bindActor(id, tenant_id, name, now_secs)) {
            store.allocator.free(result);
            continue;
        }
        return result;
    }
}

/// Reclaims warm Actors idle past the TTL: stop the sandbox, remove the
/// files, delete the record. Returns how many were reclaimed. A stop
/// that cannot confirm the container is gone keeps the Actor (the next
/// reconcile will re-classify it).
pub fn reclaim(
    allocator: std.mem.Allocator,
    store: *state.Store,
    backend: runtime.Backend,
    config: Config,
    now_secs: i64,
) Error!usize {
    const rows = store.actorStatuses(allocator) catch return error.OutOfMemory;
    defer state.Store.freeActorStatuses(allocator, rows);

    var reclaimed: usize = 0;
    for (rows) |row| {
        if (!std.mem.eql(u8, row.status, state.actor_running)) continue;
        const rec = (store.getActorCopy(row.id) catch return error.OutOfMemory) orelse continue;
        defer state.freeActorFields(store.allocator, rec);
        if (!isWarm(rec.tenant_id, rec.name)) continue;
        if (now_secs - rec.last_transition_at < config.idle_ttl_secs) continue;

        store.lockActor(row.id);
        defer store.unlockActor(row.id);
        // Re-validate under the gate (same rule as claim): an Actor
        // claimed or transitioned since the scan must not be stopped
        // and deleted from under its tenant.
        const cur = (store.getActorCopy(row.id) catch return error.OutOfMemory) orelse continue;
        defer state.freeActorFields(store.allocator, cur);
        if (!std.mem.eql(u8, cur.status, state.actor_running) or !isWarm(cur.tenant_id, cur.name)) continue;
        if (now_secs - cur.last_transition_at < config.idle_ttl_secs) continue;
        const outcome = backend.stop(row.id) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue, // unverified: keep the Actor for the next pass
        };
        if (outcome == .present) continue; // still live: keep tracking
        backend.removeSandboxFiles(row.id);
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
        const rec = (try store.getActorCopy(row.id)) orelse continue;
        defer state.freeActorFields(store.allocator, rec);
        if (isWarm(rec.tenant_id, rec.name)) n += 1;
    }
    return n;
}
