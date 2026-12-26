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
//!     (random delete -> snapshot), against a fixed background population.
//!     Every successful mutation — including drain deletes — is followed
//!     by a snapshot render, as in main.zig. Reports completed
//!     lifecycles and average per-op latency.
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
const ramp_target: usize = 50_000;
const ramp_step: usize = 500;

/// Per-thread totals, updated with atomics (no shared mutable state: the
/// per-op sample approach proved unreliable under contention).
/// Histogram buckets in nanoseconds (upper bounds). Suspend/resume
/// latency is pillar 2's sub-second target, so the resolution is dense
/// below 1 ms and coarse above it.
const hist_buckets = [_]u64{
    25_000,    50_000,    100_000,   250_000,
    500_000,   750_000,   1_000_000, 1_500_000,
    2_000_000, 3_000_000, 5_000_000, 10_000_000,
};
const hist_len = hist_buckets.len + 1; // +1 for the overflow bucket

/// Per-thread totals, updated with atomics (no shared mutable state: the
/// per-op sample approach proved unreliable under contention).
const ThreadStats = struct {
    lifecycles: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    mutations: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    /// sleep/wake latency histograms (nanosecond buckets above): the
    /// pillar-2 distribution, not just the average.
    sleep_hist: [hist_len]std.atomic.Value(u64) = blk: {
        var init: [hist_len]std.atomic.Value(u64) = undefined;
        for (&init) |*b| b.* = std.atomic.Value(u64).init(0);
        break :blk init;
    },
    wake_hist: [hist_len]std.atomic.Value(u64) = blk: {
        var init: [hist_len]std.atomic.Value(u64) = undefined;
        for (&init) |*b| b.* = std.atomic.Value(u64).init(0);
        break :blk init;
    },
    /// Total nanoseconds spent inside store mutations (schedule + sleep +
    /// wake + delete, including drain deletes), excluding snapshot renders.
    mutate_nanos: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    /// Total nanoseconds spent rendering snapshots (one per mutation).
    snapshot_nanos: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    /// Set when the worker hits a store failure; main rejects the run's
    /// results instead of reporting numbers from incomplete work.
    failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Worker wall-clock span (start through the final drain), written
    /// once by the owning thread before it exits and read by main after
    /// the join. Rates divide by the longest worker span so drain work
    /// counted in the numerator is inside the measured interval.
    elapsed_nanos: u64 = 0,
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
    var stats: [thread_count]ThreadStats = undefined;
    for (&stats) |*s| s.* = .{};
    var threads: [thread_count]std.Thread = undefined;
    stop.store(false, .release);

    // Track how many threads actually started: if a later spawn fails,
    // the already-running prefix must be joined before the deferred
    // store/allocator cleanup below can destroy the state they use.
    var started: usize = 0;
    for (&stats, 0..) |*s, t| {
        threads[t] = std.Thread.spawn(.{}, lifecycleLoop, .{ io, &store, s, @as(u64, t) }) catch {
            stop.store(true, .release);
            for (threads[0..started]) |th| th.join();
            return error.ThreadSpawnFailed;
        };
        started += 1;
    }
    for (threads) |t| t.join();

    // A failed worker's numbers are incomplete (its in-flight lifecycle
    // was aborted); refuse to report them as a successful run.
    for (&stats) |*s| {
        if (s.failed.load(.acquire)) {
            std.debug.print("error: a stress worker failed; benchmark results are incomplete\n", .{});
            return error.StressWorkerFailed;
        }
    }

    var total_lifecycles: u64 = 0;
    var total_mutations: u64 = 0;
    var total_mutate_nanos: u64 = 0;
    var total_snapshot_nanos: u64 = 0;
    // Loop-initialized: the array-repeat operator's spacing rules
    // differ between the two supported Zig versions (the repo's gates
    // use the same shape).
    var total_sleep_hist: [hist_len]u64 = undefined;
    var total_wake_hist: [hist_len]u64 = undefined;
    for (&total_sleep_hist) |*b| b.* = 0;
    for (&total_wake_hist) |*b| b.* = 0;
    var longest_worker_ns: u64 = 0;
    for (&stats) |*s| {
        total_lifecycles += s.lifecycles.load(.monotonic);
        total_mutations += s.mutations.load(.monotonic);
        total_mutate_nanos += s.mutate_nanos.load(.monotonic);
        total_snapshot_nanos += s.snapshot_nanos.load(.monotonic);
        for (&total_sleep_hist, &s.sleep_hist) |*t, *h| t.* += h.load(.monotonic);
        for (&total_wake_hist, &s.wake_hist) |*t, *h| t.* += h.load(.monotonic);
        longest_worker_ns = @max(longest_worker_ns, s.elapsed_nanos);
    }
    // Rates divide by the longest worker span (start through its final
    // drain), not the nominal duration: drain mutations counted in the
    // numerators happen after the deadline loop exits.
    const wall_secs: f64 = @as(f64, @floatFromInt(longest_worker_ns)) / 1e9;

    std.debug.print("\n-- Phase A: steady-state lifecycle ({d}s, {d} threads) --\n", .{ duration_secs, thread_count });
    std.debug.print("  lifecycles completed : {d:>10}  ({d:.0}/s; each = schedule+sleep+wake+delete)\n", .{ total_lifecycles, @as(f64, @floatFromInt(total_lifecycles)) / wall_secs });
    std.debug.print("  store mutations      : {d:>10}  ({d:.0}/s)\n", .{ total_mutations, @as(f64, @floatFromInt(total_mutations)) / wall_secs });
    std.debug.print("  avg mutation latency : {d:>10.4} ms\n", .{@as(f64, @floatFromInt(total_mutate_nanos)) / @as(f64, @floatFromInt(total_mutations)) / 1e6});
    std.debug.print("  avg snapshot latency : {d:>10.4} ms  (per mutation, O(store size))\n", .{@as(f64, @floatFromInt(total_snapshot_nanos)) / @as(f64, @floatFromInt(total_mutations)) / 1e6});
    // The pillar-2 distribution: the store-side suspend/resume latency
    // (the runsc checkpoint/restore itself is Spike C's measurement).
    std.debug.print("\nsuspend/resume latency (store-side; runsc itself measured in Spike C):\n", .{});
    printHist("  sleep P50/P95/P99", &total_sleep_hist);
    printHist("  wake  P50/P95/P99", &total_wake_hist);

    // ── Phase B: growth ramp with snapshot cost curve ──
    std.debug.print("\n-- Phase B: growth ramp (snapshot cost vs store size) --\n", .{});
    const ramp_start = std.Io.Timestamp.now(io, .awake);
    var created: usize = 0;
    while (created < ramp_target) : (created += 1) {
        const scheduled = try store.scheduleActor("stress-ramp", "ramp", 0);
        allocator.free(scheduled.id);
        allocator.free(scheduled.worker_id);
        // `created` is the pre-increment count here, so completed creates
        // is created+1: sample after every ramp_step completed creates
        // (500, 1000, ..., 10000 — 20 samples), not at 1, 501, ....
        if ((created + 1) % ramp_step == 0) {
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

/// Prints a histogram's P50/P95/P99 in milliseconds.
fn printHist(label: []const u8, hist: *const [hist_len]u64) void {
    var total: u64 = 0;
    for (hist) |c| total += c;
    if (total == 0) {
        std.debug.print("{s}: (no samples)\n", .{label});
        return;
    }
    var p50: f64 = 0;
    var p95: f64 = 0;
    var p99: f64 = 0;
    var cumulative: u64 = 0;
    var seen_p50 = false;
    var seen_p95 = false;
    for (hist, 0..) |c, i| {
        if (c == 0) continue;
        cumulative += c;
        const upper_ms: f64 = if (i < hist_buckets.len)
            @as(f64, @floatFromInt(hist_buckets[i])) / 1e6
        else
            @as(f64, @floatFromInt(hist_buckets[hist_buckets.len - 1])) / 1e6 * 2.0;
        if (!seen_p50 and cumulative * 100 >= total * 50) {
            p50 = upper_ms;
            seen_p50 = true;
        }
        if (!seen_p95 and cumulative * 100 >= total * 95) {
            p95 = upper_ms;
            seen_p95 = true;
        }
        if (cumulative * 100 >= total * 99) {
            p99 = upper_ms;
            break;
        }
    }
    std.debug.print("{s}: {d:>7.3} / {d:>7.3} / {d:>7.3} ms  ({d} samples)\n", .{ label, p50, p95, p99, total });
}

/// Records one latency sample into the histogram (nanosecond buckets).
fn recordLatency(hist: *[hist_len]std.atomic.Value(u64), nanos: u64) void {
    var bucket: usize = hist_buckets.len; // overflow by default
    for (hist_buckets, 0..) |bound, i| {
        if (nanos <= bound) {
            bucket = i;
            break;
        }
    }
    _ = hist[bucket].fetchAdd(1, .monotonic);
}

/// Renders one snapshot, timing it into snapshot_nanos. Returns false
/// when the render fails. Every successful mutation in the workload is
/// followed by one snapshotTimed call, so snapshot count == mutation
/// count and the per-mutation average in main is exact.
fn snapshotTimed(io: std.Io, store: *state.Store, stats: *ThreadStats) bool {
    const t0 = std.Io.Timestamp.now(io, .awake);
    const snap = store.beginSnapshot(store.allocator) catch return false;
    const t1 = std.Io.Timestamp.now(io, .awake);
    _ = stats.snapshot_nanos.fetchAdd(@intCast(t1.nanoseconds - t0.nanoseconds), .monotonic);
    store.allocator.free(snap.bytes);
    return true;
}

/// Deletes every pending id, timing each delete and snapshotting after
/// each successful one (the per-mutation persist cost main.zig pays).
/// Successful deletions count as mutations alongside their time.
/// Best effort: a failed delete or snapshot marks the worker failed but
/// never stops the cleanup — every caller-owned id is released.
fn releasePending(io: std.Io, store: *state.Store, stats: *ThreadStats, pending_ids: []const []const u8) void {
    for (pending_ids) |victim| {
        const t0 = std.Io.Timestamp.now(io, .awake);
        const removed = store.deleteActor(victim) catch false;
        const t1 = std.Io.Timestamp.now(io, .awake);
        _ = stats.mutate_nanos.fetchAdd(@intCast(t1.nanoseconds - t0.nanoseconds), .monotonic);
        if (removed) {
            _ = stats.mutations.fetchAdd(1, .monotonic);
            if (!snapshotTimed(io, store, stats)) stats.failed.store(true, .release);
        } else {
            stats.failed.store(true, .release);
        }
        store.allocator.free(victim);
    }
}

/// Marks the worker failed and releases every pending id. Used by all
/// lifecycle failure paths so a transient store error cannot silently
/// truncate the run or leak caller-owned ids.
fn failWorker(io: std.Io, store: *state.Store, stats: *ThreadStats, ids: []const []const u8, pending: usize) void {
    stats.failed.store(true, .release);
    releasePending(io, store, stats, ids[0..pending]);
}

fn lifecycleLoop(io: std.Io, store: *state.Store, stats: *ThreadStats, seed: u64) void {
    var prng = std.Random.DefaultPrng.init(seed *% 0x9E3779B97F4A7C15);
    const random = prng.random();

    const start = std.Io.Timestamp.now(io, .awake);
    defer stats.elapsed_nanos = @intCast(std.Io.Timestamp.now(io, .awake).nanoseconds - start.nanoseconds);
    const deadline_ns = start.nanoseconds + @as(i96, duration_secs) * std.time.ns_per_s;

    var ids: [64][]const u8 = undefined;
    var pending: usize = 0;

    while (std.Io.Timestamp.now(io, .awake).nanoseconds < deadline_ns) {
        // schedule (+ snapshot)
        var t0 = std.Io.Timestamp.now(io, .awake);
        const scheduled = store.scheduleActor("stress", "agent", 0) catch {
            failWorker(io, store, stats, &ids, pending);
            return;
        };
        var t1 = std.Io.Timestamp.now(io, .awake);
        _ = stats.mutate_nanos.fetchAdd(@intCast(t1.nanoseconds - t0.nanoseconds), .monotonic);
        _ = stats.mutations.fetchAdd(1, .monotonic);
        if (pending == ids.len) {
            // Drain: delete the oldest pending actor to keep the population
            // at the steady-state size (+ snapshot, counted as a mutation).
            const oldest = ids[0];
            t0 = std.Io.Timestamp.now(io, .awake);
            const removed = store.deleteActor(oldest) catch false;
            t1 = std.Io.Timestamp.now(io, .awake);
            _ = stats.mutate_nanos.fetchAdd(@intCast(t1.nanoseconds - t0.nanoseconds), .monotonic);
            if (!removed) {
                store.allocator.free(scheduled.id);
                store.allocator.free(scheduled.worker_id);
                failWorker(io, store, stats, &ids, pending);
                return;
            }
            _ = stats.mutations.fetchAdd(1, .monotonic);
            store.allocator.free(oldest);
            pending -= 1;
            std.mem.copyForwards([]const u8, ids[0..pending], ids[1 .. pending + 1]);
            if (!snapshotTimed(io, store, stats)) {
                store.allocator.free(scheduled.id);
                store.allocator.free(scheduled.worker_id);
                failWorker(io, store, stats, &ids, pending);
                return;
            }
        }
        ids[pending] = scheduled.id;
        pending += 1;
        store.allocator.free(scheduled.worker_id);
        if (!snapshotTimed(io, store, stats)) {
            failWorker(io, store, stats, &ids, pending);
            return;
        }

        if (std.Io.Timestamp.now(io, .awake).nanoseconds >= deadline_ns) break;

        // sleep (+ snapshot)
        t0 = std.Io.Timestamp.now(io, .awake);
        _ = store.sleepActor(scheduled.id, 0) catch {
            failWorker(io, store, stats, &ids, pending);
            return;
        };
        t1 = std.Io.Timestamp.now(io, .awake);
        recordLatency(&stats.sleep_hist, @intCast(t1.nanoseconds - t0.nanoseconds));
        _ = stats.mutate_nanos.fetchAdd(@intCast(t1.nanoseconds - t0.nanoseconds), .monotonic);
        _ = stats.mutations.fetchAdd(1, .monotonic);
        if (!snapshotTimed(io, store, stats)) {
            failWorker(io, store, stats, &ids, pending);
            return;
        }

        // wake (+ snapshot)
        t0 = std.Io.Timestamp.now(io, .awake);
        _ = store.wakeActor(scheduled.id, 0) catch {
            failWorker(io, store, stats, &ids, pending);
            return;
        };
        t1 = std.Io.Timestamp.now(io, .awake);
        recordLatency(&stats.wake_hist, @intCast(t1.nanoseconds - t0.nanoseconds));
        t1 = std.Io.Timestamp.now(io, .awake);
        _ = stats.mutate_nanos.fetchAdd(@intCast(t1.nanoseconds - t0.nanoseconds), .monotonic);
        _ = stats.mutations.fetchAdd(1, .monotonic);
        if (!snapshotTimed(io, store, stats)) {
            failWorker(io, store, stats, &ids, pending);
            return;
        }

        // Randomly delete some actors so the population stays bounded while
        // still exercising delete under the deadline (+ snapshot).
        if (random.uintLessThan(u32, 4) == 0 and pending > 0) {
            const victim = ids[pending - 1];
            t0 = std.Io.Timestamp.now(io, .awake);
            const removed = store.deleteActor(victim) catch false;
            t1 = std.Io.Timestamp.now(io, .awake);
            _ = stats.mutate_nanos.fetchAdd(@intCast(t1.nanoseconds - t0.nanoseconds), .monotonic);
            if (!removed) {
                failWorker(io, store, stats, &ids, pending);
                return;
            }
            _ = stats.mutations.fetchAdd(1, .monotonic);
            store.allocator.free(victim);
            pending -= 1;
            if (!snapshotTimed(io, store, stats)) {
                failWorker(io, store, stats, &ids, pending);
                return;
            }
        }

        // One full lifecycle (schedule -> sleep -> wake -> delete-ish) done.
        _ = stats.lifecycles.fetchAdd(1, .monotonic);
    }

    // Drain remaining pending actors (each delete timed, counted, and
    // snapshotted like any other mutation).
    releasePending(io, store, stats, ids[0..pending]);
}
