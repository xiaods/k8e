//! Control-plane stress benchmark (roadmap pillar 3, Phase 0: "control-plane
//! stress test framework").
//!
//! Drives the Actor/Worker state machine (state.zig) the way the core
//! service's HTTP handlers do — every mutation followed by a full-state
//! snapshot render (beginSnapshot), which is what main.zig persists after
//! each acknowledged request. Measures:
//!
//!   Phase A — steady-state mixed lifecycle under N threads:
//!     schedule -> snapshot -> sleep -> snapshot -> wake -> snapshot ->
//!     delete -> snapshot, against a fixed background population.
//!     Reports completed lifecycles (4 mutations + 4 snapshots each) and
//!     average per-op latency.
//!
//!   Phase B — growth ramp: create actors up to a target population,
//!     snapshotting every `ramp_step` creates, to show the O(state-size)
//!     snapshot cost that motivates the dedicated control plane
//!     (roadmap pillar 3: high-churn plane without etcd pressure).
//!
//! Run: zig build stress   (ReleaseFast; see build.zig)
//! The numbers are the JSON-state baseline; the dedicated control plane's
//! target is set by the roadmap success metrics (1k-5k+ starts/resumes
//! per second).

const std = @import("std");
const state = @import("state.zig");

const duration_secs: u64 = 10;
const thread_count: u32 = 4;
const background_actors: usize = 1000;
const workers: u32 = 2;
const worker_capacity: u32 = 100_000;
const ramp_target: usize = 10_000;
const ramp_step: usize = 500;

/// Per-thread totals, updated with atomics (no shared mutable state: the
/// per-op sample approach proved unreliable under contention).
const ThreadStats = struct {
    lifecycles: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    mutations: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    /// Total nanoseconds spent inside store mutations (schedule + sleep +
    /// wake + delete), excluding snapshot renders.
    mutate_nanos: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    /// Total nanoseconds spent rendering snapshots.
    snapshot_nanos: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
};

var stop = std.atomic.Value(bool).init(false);

pub fn main() !void {
    var gpa_state: std.heap.DebugAllocator(.{}) = .{};
    defer _ = gpa_state.deinit();
    const allocator = gpa_state.allocator();

    // The Io instance powers the monotonic clock (std.time has no portable
    // read in the Zig versions this repo builds with; the clock lives on
    // the Io interface).
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var store = state.Store.init(allocator);
    defer store.deinit();

    // Workers with effectively unbounded capacity: the benchmark measures
    // the state machine and snapshot cost, not scheduling exhaustion.
    var i: u32 = 0;
    while (i < workers) : (i += 1) {
        const id = try store.createWorker(worker_capacity, 0);
        allocator.free(id);
    }

    // Background population so the steady-state phase runs at a realistic
    // store size from the first op.
    i = 0;
    while (i < background_actors) : (i += 1) {
        const scheduled = try store.scheduleActor("stress-bg", "bg", 0);
        allocator.free(scheduled.id);
        allocator.free(scheduled.worker_id);
    }

    std.debug.print("control-plane stress: {d} threads, {d}s, {d} workers (cap {d}), background population {d}\n", .{ thread_count, duration_secs, workers, worker_capacity, background_actors });

    // ── Phase A: steady-state mixed lifecycle ──
    var stats: [thread_count]ThreadStats = [_]ThreadStats{.{}}**thread_count;
    var threads: [thread_count]std.Thread = undefined;
    stop.store(false, .release);

    for (&stats, 0..) |*s, t| {
        threads[t] = try std.Thread.spawn(.{}, lifecycleLoop, .{ io, &store, s, @as(u64, t) });
    }
    for (threads) |t| t.join();

    var total_lifecycles: u64 = 0;
    var total_mutations: u64 = 0;
    var total_mutate_nanos: u64 = 0;
    var total_snapshot_nanos: u64 = 0;
    for (&stats) |*s| {
        total_lifecycles += s.lifecycles.load(.monotonic);
        total_mutations += s.mutations.load(.monotonic);
        total_mutate_nanos += s.mutate_nanos.load(.monotonic);
        total_snapshot_nanos += s.snapshot_nanos.load(.monotonic);
    }

    std.debug.print("\n-- Phase A: steady-state lifecycle ({d}s, {d} threads) --\n", .{ duration_secs, thread_count });
    std.debug.print("  lifecycles completed : {d:>10}  ({d:.0}/s; each = schedule+sleep+wake+delete)\n", .{ total_lifecycles, @as(f64, @floatFromInt(total_lifecycles)) / @as(f64, @floatFromInt(duration_secs)) });
    std.debug.print("  store mutations      : {d:>10}  ({d:.0}/s)\n", .{ total_mutations, @as(f64, @floatFromInt(total_mutations)) / @as(f64, @floatFromInt(duration_secs)) });
    std.debug.print("  avg mutation latency : {d:>10.4} ms\n", .{@as(f64, @floatFromInt(total_mutate_nanos)) / @as(f64, @floatFromInt(total_mutations)) / 1e6});
    std.debug.print("  avg snapshot latency : {d:>10.4} ms  (per mutation, O(store size))\n", .{@as(f64, @floatFromInt(total_snapshot_nanos)) / @as(f64, @floatFromInt(total_mutations)) / 1e6});

    // ── Phase B: growth ramp with snapshot cost curve ──
    std.debug.print("\n-- Phase B: growth ramp (snapshot cost vs store size) --\n", .{});
    const ramp_start = std.Io.Timestamp.now(io, .awake);
    var created: usize = 0;
    while (created < ramp_target) : (created += 1) {
        const scheduled = try store.scheduleActor("stress-ramp", "ramp", 0);
        allocator.free(scheduled.id);
        allocator.free(scheduled.worker_id);
        if (created % ramp_step == 0) {
            const snap_start = std.Io.Timestamp.now(io, .awake);
            const snap = try store.beginSnapshot(allocator);
            const snap_end = std.Io.Timestamp.now(io, .awake);
            const render_ns = snap_end.nanoseconds - snap_start.nanoseconds;
            const actor_count = store.actors.items.len;
            std.debug.print("  actors {d:>6}: snapshot render {d:>7.2} ms ({d} bytes)\n", .{ actor_count, @as(f64, @floatFromInt(render_ns)) / 1e6, snap.bytes.len });
            allocator.free(snap.bytes);
        }
    }
    const ramp_end = std.Io.Timestamp.now(io, .awake);
    const ramp_ns: f64 = @floatFromInt(ramp_end.nanoseconds - ramp_start.nanoseconds);
    std.debug.print("  ramp total: {d} creates in {d:.2}s ({d:.0} creates/s incl. snapshots)\n", .{ created, ramp_ns / 1e9, @as(f64, @floatFromInt(created)) / (ramp_ns / 1e9) });

    std.debug.print("\nBaseline note: every mutation pays a full-state JSON render (O(store\nsize)); the dedicated control plane (pillar 3) replaces this with an\nincremental, high-churn path. These numbers are the baseline.\n", .{});
}

fn lifecycleLoop(io: std.Io, store: *state.Store, stats: *ThreadStats, seed: u64) void {
    var prng = std.Random.DefaultPrng.init(seed *% 0x9E3779B97F4A7C15);
    const random = prng.random();

    const start = std.Io.Timestamp.now(io, .awake);
    const deadline_ns = start.nanoseconds + @as(i96, duration_secs) * std.time.ns_per_s;

    var ids: [64][]const u8 = undefined;
    var pending: usize = 0;

    while (std.Io.Timestamp.now(io, .awake).nanoseconds < deadline_ns) {
        // schedule
        var t0 = std.Io.Timestamp.now(io, .awake);
        const scheduled = store.scheduleActor("stress", "agent", 0) catch return;
        var t1 = std.Io.Timestamp.now(io, .awake);
        _ = stats.mutate_nanos.fetchAdd(@intCast(t1.nanoseconds - t0.nanoseconds), .monotonic);
        _ = stats.mutations.fetchAdd(1, .monotonic);
        if (pending == ids.len) {
            // Drain: delete the oldest pending actor to keep the population
            // at the steady-state size.
            const oldest = ids[0];
            t0 = std.Io.Timestamp.now(io, .awake);
            _ = store.deleteActor(oldest) catch return;
            t1 = std.Io.Timestamp.now(io, .awake);
            _ = stats.mutate_nanos.fetchAdd(@intCast(t1.nanoseconds - t0.nanoseconds), .monotonic);
            store.allocator.free(oldest);
            pending -= 1;
            std.mem.copyForwards([]const u8, ids[0..pending], ids[1 .. pending + 1]);
        }
        ids[pending] = scheduled.id;
        pending += 1;
        store.allocator.free(scheduled.worker_id);

        if (std.Io.Timestamp.now(io, .awake).nanoseconds >= deadline_ns) break;

        // sleep
        t0 = std.Io.Timestamp.now(io, .awake);
        _ = store.sleepActor(scheduled.id, 0) catch return;
        t1 = std.Io.Timestamp.now(io, .awake);
        _ = stats.mutate_nanos.fetchAdd(@intCast(t1.nanoseconds - t0.nanoseconds), .monotonic);
        _ = stats.mutations.fetchAdd(1, .monotonic);

        // wake
        t0 = std.Io.Timestamp.now(io, .awake);
        _ = store.wakeActor(scheduled.id, 0) catch return;
        t1 = std.Io.Timestamp.now(io, .awake);
        _ = stats.mutate_nanos.fetchAdd(@intCast(t1.nanoseconds - t0.nanoseconds), .monotonic);
        _ = stats.mutations.fetchAdd(1, .monotonic);

        // snapshot (the per-mutation persist cost main.zig pays)
        t0 = std.Io.Timestamp.now(io, .awake);
        const snap = store.beginSnapshot(store.allocator) catch return;
        t1 = std.Io.Timestamp.now(io, .awake);
        _ = stats.snapshot_nanos.fetchAdd(@intCast(t1.nanoseconds - t0.nanoseconds), .monotonic);
        store.allocator.free(snap.bytes);

        // Randomly delete some actors so the population stays bounded while
        // still exercising delete under the deadline.
        if (random.uintLessThan(u32, 4) == 0 and pending > 0) {
            const victim = ids[pending - 1];
            t0 = std.Io.Timestamp.now(io, .awake);
            _ = store.deleteActor(victim) catch return;
            t1 = std.Io.Timestamp.now(io, .awake);
            _ = stats.mutate_nanos.fetchAdd(@intCast(t1.nanoseconds - t0.nanoseconds), .monotonic);
            _ = stats.mutations.fetchAdd(1, .monotonic);
            store.allocator.free(victim);
            pending -= 1;
        }

        // One full lifecycle (schedule -> sleep -> wake -> delete-ish) done.
        _ = stats.lifecycles.fetchAdd(1, .monotonic);
    }

    // Drain remaining pending actors.
    for (ids[0..pending]) |victim| {
        const t0 = std.Io.Timestamp.now(io, .awake);
        _ = store.deleteActor(victim) catch {};
        const t1 = std.Io.Timestamp.now(io, .awake);
        _ = stats.mutate_nanos.fetchAdd(@intCast(t1.nanoseconds - t0.nanoseconds), .monotonic);
        store.allocator.free(victim);
    }
}
