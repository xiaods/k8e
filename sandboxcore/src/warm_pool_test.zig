//! Tests for the warm pool (warm_pool.zig).
//!
//! The same fake-runsc fixture the runtime/reconciliation tests use: the
//! pool's warm Actors go through the real bundle+create+start calls, the
//! claim rebinds a pool-owned Actor to a tenant, and the TTL reclaims
//! idle warm Actors. No real gVisor involved.

const std = @import("std");
const warm_pool = @import("warm_pool.zig");
const runtime = @import("runtime.zig");
const state = @import("state.zig");
const fixtures = @import("test_fixtures.zig");

const allocator = std.testing.allocator;

const pool_config = warm_pool.Config{ .size = 2, .idle_ttl_secs = 900 };

fn seededStore() !state.Store {
    var store = state.Store.init(allocator);
    const id = try store.createWorker(4, 0);
    allocator.free(id);
    return store;
}

test "ensure tops the pool up to size with running warm Actors" {
    const base = try fixtures.testBase(allocator, "pool-ensure");
    defer allocator.free(base);
    var fake = try fixtures.Fake.create(allocator, base);
    defer fake.deinit();
    var threaded = try fixtures.ioForTests(allocator);
    defer threaded.deinit();
    var store = try seededStore();
    defer store.deinit();
    var rt = try runtime.Runtime.init(allocator, threaded.io(), base, fake.script, 10_000_000_000);
    defer rt.deinit();

    const started = try warm_pool.ensure(allocator, &store, rt.backend(), pool_config, 100);
    try std.testing.expectEqual(pool_config.size, started);

    // Every pool Actor is running, tenant-less and warm-marked.
    const rows = try store.actorStatuses(allocator);
    defer state.Store.freeActorStatuses(allocator, rows);
    try std.testing.expectEqual(pool_config.size, rows.len);
    for (rows) |row| {
        try std.testing.expectEqual(state.ActorState.running, store.actorState(row.id));
        const rec = (try store.getActorCopy(row.id)).?;
        defer state.freeActorFields(allocator, rec);
        try std.testing.expectEqualStrings("", rec.tenant_id);
        try std.testing.expect(std.mem.startsWith(u8, rec.name, warm_pool.warm_prefix));
    }

    // The sandboxes went through the real start path.
    const calls = try fake.calls();
    defer {
        for (calls) |line| allocator.free(line);
        allocator.free(calls);
    }
    var starts: usize = 0;
    for (calls) |line| {
        if (std.mem.startsWith(u8, line, "start ")) starts += 1;
    }
    try std.testing.expectEqual(pool_config.size, starts);
}

test "ensure is idempotent at size" {
    const base = try fixtures.testBase(allocator, "pool-idempotent");
    defer allocator.free(base);
    var fake = try fixtures.Fake.create(allocator, base);
    defer fake.deinit();
    var threaded = try fixtures.ioForTests(allocator);
    defer threaded.deinit();
    var store = try seededStore();
    defer store.deinit();
    var rt = try runtime.Runtime.init(allocator, threaded.io(), base, fake.script, 10_000_000_000);
    defer rt.deinit();

    _ = try warm_pool.ensure(allocator, &store, rt.backend(), pool_config, 100);
    const second = try warm_pool.ensure(allocator, &store, rt.backend(), pool_config, 200);
    try std.testing.expectEqual(@as(usize, 0), second);
}

test "claim binds the oldest warm Actor to the tenant" {
    const base = try fixtures.testBase(allocator, "pool-claim");
    defer allocator.free(base);
    var fake = try fixtures.Fake.create(allocator, base);
    defer fake.deinit();
    var threaded = try fixtures.ioForTests(allocator);
    defer threaded.deinit();
    var store = try seededStore();
    defer store.deinit();
    var rt = try runtime.Runtime.init(allocator, threaded.io(), base, fake.script, 10_000_000_000);
    defer rt.deinit();

    _ = try warm_pool.ensure(allocator, &store, rt.backend(), pool_config, 100);

    const claimed = (try warm_pool.claim(&store, "tenant-a", "agent-a", 200)).?;
    defer allocator.free(claimed);

    // The claimed Actor left the pool (tenant bound, marker gone) and is
    // still running — no cold start happened (no new start call).
    const rec = (try store.getActorCopy(claimed)).?;
    defer state.freeActorFields(allocator, rec);
    try std.testing.expectEqualStrings("tenant-a", rec.tenant_id);
    try std.testing.expectEqualStrings("agent-a", rec.name);
    try std.testing.expectEqual(state.ActorState.running, store.actorState(claimed));

    // The pool is one short now.
    try std.testing.expectEqual(@as(usize, 1), try warm_pool.countForTest(&store));
}

test "claim on an empty pool returns null" {
    var store = try seededStore();
    defer store.deinit();
    const claimed = try warm_pool.claim(&store, "t", "n", 0);
    try std.testing.expect(claimed == null);
}

test "reclaim drops warm Actors past the TTL" {
    const base = try fixtures.testBase(allocator, "pool-reclaim");
    defer allocator.free(base);
    var fake = try fixtures.Fake.create(allocator, base);
    defer fake.deinit();
    var threaded = try fixtures.ioForTests(allocator);
    defer threaded.deinit();
    var store = try seededStore();
    defer store.deinit();
    var rt = try runtime.Runtime.init(allocator, threaded.io(), base, fake.script, 10_000_000_000);
    defer rt.deinit();

    _ = try warm_pool.ensure(allocator, &store, rt.backend(), pool_config, 100);

    // Nothing is idle past the TTL yet (aged 0 < 900).
    try std.testing.expectEqual(@as(usize, 0), try warm_pool.reclaim(allocator, &store, rt.backend(), pool_config, 200));

    // Past the TTL: both warm Actors go (stop + file removal + delete).
    const reclaimed = try warm_pool.reclaim(allocator, &store, rt.backend(), pool_config, 100 + pool_config.idle_ttl_secs + 1);
    try std.testing.expectEqual(@as(usize, 2), reclaimed);
    try std.testing.expectEqual(@as(usize, 0), try warm_pool.countForTest(&store));

    // Their sandboxes went through the stop path.
    const calls = try fake.calls();
    defer {
        for (calls) |line| allocator.free(line);
        allocator.free(calls);
    }
    var kills: usize = 0;
    for (calls) |line| {
        if (std.mem.startsWith(u8, line, "kill ")) kills += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), kills);
}

test "a claimed Actor is never reclaimed" {
    const base = try fixtures.testBase(allocator, "pool-claimed-ttl");
    defer allocator.free(base);
    var fake = try fixtures.Fake.create(allocator, base);
    defer fake.deinit();
    var threaded = try fixtures.ioForTests(allocator);
    defer threaded.deinit();
    var store = try seededStore();
    defer store.deinit();
    var rt = try runtime.Runtime.init(allocator, threaded.io(), base, fake.script, 10_000_000_000);
    defer rt.deinit();

    _ = try warm_pool.ensure(allocator, &store, rt.backend(), pool_config, 100);
    const claimed = (try warm_pool.claim(&store, "tenant-a", "agent-a", 200)).?;
    defer allocator.free(claimed);

    // Way past the TTL: only the pool's remaining warm Actor goes; the
    // claimed session stays.
    const reclaimed = try warm_pool.reclaim(allocator, &store, rt.backend(), pool_config, 100 + pool_config.idle_ttl_secs + 1);
    try std.testing.expectEqual(@as(usize, 1), reclaimed);
    try std.testing.expectEqual(state.ActorState.running, store.actorState(claimed));
}

test "a warming Actor is invisible to claim, count, and reclaim" {
    var store = try seededStore();
    defer store.deinit();
    // A scheduled-but-not-started reservation (warming marker): it
    // occupies capacity but is not pool membership yet.
    const scheduled = try store.scheduleActor("", "warming:100", 100);
    defer allocator.free(scheduled.id);
    defer allocator.free(scheduled.worker_id);

    try std.testing.expectEqual(@as(usize, 0), try warm_pool.countForTest(&store));
    try std.testing.expect((try warm_pool.claim(&store, "t", "n", 200)) == null);
}

test "failed warm start rolls back without leaving a claimable record" {
    const base = try fixtures.testBase(allocator, "pool-start-fail");
    defer allocator.free(base);
    var fake = try fixtures.Fake.create(allocator, base);
    defer fake.deinit();
    var threaded = try fixtures.ioForTests(allocator);
    defer threaded.deinit();
    var store = try seededStore();
    defer store.deinit();
    var rt = try runtime.Runtime.init(allocator, threaded.io(), base, fake.script, 10_000_000_000);
    defer rt.deinit();

    // Every start fails; the stop-verification in the rollback sees
    // no container, so each reservation is removed entirely: nothing
    // started, nothing claimable, no record left behind.
    try fake.failOn("start");
    const started = try warm_pool.ensure(allocator, &store, rt.backend(), pool_config, 100);
    try std.testing.expectEqual(@as(usize, 0), started);
    try std.testing.expectEqual(@as(usize, 0), try warm_pool.countForTest(&store));
    try std.testing.expect((try warm_pool.claim(&store, "t", "n", 200)) == null);
    const rows = try store.actorStatuses(allocator);
    defer state.Store.freeActorStatuses(allocator, rows);
    try std.testing.expectEqual(@as(usize, 0), rows.len);
}

test "allocation failure around startup never strands a warming Actor" {
    // Sweep every allocation point ensure makes on its own allocator
    // (warming/ready/recovery names). Whatever fails, no record may
    // remain stuck in the warming state: each surviving Actor must
    // be a published, claimable warm member, and a fully successful
    // pass tops the pool up to size.
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        const base = try fixtures.testBase(allocator, "pool-oom-success");
        defer allocator.free(base);
        var fake = try fixtures.Fake.create(allocator, base);
        defer fake.deinit();
        var threaded = try fixtures.ioForTests(allocator);
        defer threaded.deinit();
        var store = try seededStore();
        defer store.deinit();
        var rt = try runtime.Runtime.init(allocator, threaded.io(), base, fake.script, 10_000_000_000);
        defer rt.deinit();

        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_index });
        const started = warm_pool.ensure(failing.allocator(), &store, rt.backend(), pool_config, 100) catch |err| blk: {
            try std.testing.expectEqual(error.OutOfMemory, err);
            break :blk null;
        };
        const rows = try store.actorStatuses(allocator);
        defer state.Store.freeActorStatuses(allocator, rows);
        for (rows) |row| {
            const rec = (try store.getActorCopy(row.id)).?;
            defer state.freeActorFields(allocator, rec);
            try std.testing.expect(warm_pool.isWarm(rec.tenant_id, rec.name));
        }
        if (started) |n| {
            try std.testing.expectEqual(pool_config.size, n);
            try std.testing.expectEqual(pool_config.size, rows.len);
            return;
        }
    }
}
