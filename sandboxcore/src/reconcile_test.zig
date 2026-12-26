//! Tests for Worker reconciliation (reconcile.zig).
//!
//! The Actor store and the fake runsc hold two inventories; the tests
//! script `runsc list` output to create controlled drift and check that
//! collect() names it and heal() applies only the safe healings — the
//! same fixture the runtime tests use, so no real gVisor is involved.

const std = @import("std");
const reconcile = @import("reconcile.zig");
const runtime = @import("runtime.zig");
const state = @import("state.zig");
const api = @import("api.zig");
const fixtures = @import("test_fixtures.zig");

const allocator = std.testing.allocator;

/// A store with one Worker of capacity 2 and one running Actor, the
/// state every drift scenario starts from.
fn seededStore() !state.Store {
    var store = state.Store.init(allocator);
    const id = try store.createWorker(2, 0);
    allocator.free(id);
    const scheduled = try store.scheduleActor("t", "agent", 0);
    allocator.free(scheduled.id);
    allocator.free(scheduled.worker_id);
    return store;
}

fn runtimeFor(fake: fixtures.Fake, sb_root: []const u8, threaded: *std.Io.Threaded) !runtime.Runtime {
    return runtime.Runtime.init(allocator, threaded.io(), sb_root, fake.script, 10_000_000_000);
}

test "collect reports a running Actor whose sandbox is gone" {
    const base = try fixtures.testBase(allocator, "drift-missing");
    defer allocator.free(base);
    var fake = try fixtures.Fake.create(allocator, base);
    defer fake.deinit();

    var threaded = try fixtures.ioForTests(allocator);
    defer threaded.deinit();
    var store = try seededStore();
    defer store.deinit();
    var rt = try runtimeFor(fake, base, &threaded);
    defer rt.deinit();

    // No containers marker: runsc list prints nothing.
    const report = try reconcile.collect(allocator, &store, rt.backend());
    defer report.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), report.items.len);
    try std.testing.expectEqual(reconcile.Kind.sandbox_missing, report.items[0].kind);
    try std.testing.expectEqual(@as(usize, 0), report.unhealed);
    try std.testing.expect(report.unhealed == 0); // collect counts, heal classifies
    try std.testing.expectEqualStrings("ac-000001", report.items[0].actor_id);
}

test "collect counts policy-needing drift as unhealed" {
    const base = try fixtures.testBase(allocator, "drift-unhealed");
    defer allocator.free(base);
    var fake = try fixtures.Fake.create(allocator, base);
    defer fake.deinit();

    var threaded = try fixtures.ioForTests(allocator);
    defer threaded.deinit();
    var store = try seededStore();
    defer store.deinit();
    var rt = try runtimeFor(fake, base, &threaded);
    defer rt.deinit();

    const report = try reconcile.collect(allocator, &store, rt.backend());
    defer report.deinit(allocator);
    const healed = try reconcile.heal(rt.backend(), &store, report);
    // healed reuses the items slice: deinit once, via report.
    try std.testing.expectEqual(@as(usize, 0), healed.healed);
    try std.testing.expectEqual(@as(usize, 1), healed.unhealed);
}

test "collect reports a running Actor whose container is not running" {
    const base = try fixtures.testBase(allocator, "drift-not-running");
    defer allocator.free(base);
    var fake = try fixtures.Fake.create(allocator, base);
    defer fake.deinit();

    var threaded = try fixtures.ioForTests(allocator);
    defer threaded.deinit();
    var store = try seededStore();
    defer store.deinit();
    var rt = try runtimeFor(fake, base, &threaded);
    defer rt.deinit();

    try fake.setContainers("ac-000001 4321 stopped\n");
    const report = try reconcile.collect(allocator, &store, rt.backend());
    defer report.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), report.items.len);
    try std.testing.expectEqual(reconcile.Kind.sandbox_not_running, report.items[0].kind);
    try std.testing.expectEqualStrings("stopped", report.items[0].container_state);
}

test "collect reports a container past a sleeping Actor" {
    const base = try fixtures.testBase(allocator, "drift-sleeping");
    defer allocator.free(base);
    var fake = try fixtures.Fake.create(allocator, base);
    defer fake.deinit();

    var threaded = try fixtures.ioForTests(allocator);
    defer threaded.deinit();
    var store = try seededStore();
    defer store.deinit();
    // sleep leaves the checkpoint recorded and the slot free.
    const ckpt = try store.sleepActor("ac-000001", 1);
    try std.testing.expectEqual(state.ActorTransition.transitioned, ckpt);
    var rt = try runtimeFor(fake, base, &threaded);
    defer rt.deinit();

    // The post-checkpoint container still lists: stale.
    try fake.setContainers("ac-000001 4321 stopped\n");
    const report = try reconcile.collect(allocator, &store, rt.backend());
    defer report.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), report.items.len);
    try std.testing.expectEqual(reconcile.Kind.unexpected_container, report.items[0].kind);
}

test "collect reports an orphan container" {
    const base = try fixtures.testBase(allocator, "drift-orphan");
    defer allocator.free(base);
    var fake = try fixtures.Fake.create(allocator, base);
    defer fake.deinit();

    var threaded = try fixtures.ioForTests(allocator);
    defer threaded.deinit();
    var store = try seededStore();
    defer store.deinit();
    var rt = try runtimeFor(fake, base, &threaded);
    defer rt.deinit();

    // The Actor's container is accounted for; ac-999999 belongs to no
    // Actor at all.
    try fake.setContainers("ac-000001 4321 running\nac-999999 1111 running\n");
    const report = try reconcile.collect(allocator, &store, rt.backend());
    defer report.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), report.items.len);
    try std.testing.expectEqual(reconcile.Kind.orphan_container, report.items[0].kind);
    try std.testing.expectEqualStrings("ac-999999", report.items[0].container_id);
}

test "a matched state reports no drift" {
    const base = try fixtures.testBase(allocator, "drift-clean");
    defer allocator.free(base);
    var fake = try fixtures.Fake.create(allocator, base);
    defer fake.deinit();

    var threaded = try fixtures.ioForTests(allocator);
    defer threaded.deinit();
    var store = try seededStore();
    defer store.deinit();
    var rt = try runtimeFor(fake, base, &threaded);
    defer rt.deinit();

    try fake.setContainers("ac-000001 4321 running\n");
    const report = try reconcile.collect(allocator, &store, rt.backend());
    defer report.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), report.items.len);
}

test "heal stops an orphan container and removes its files" {
    const base = try fixtures.testBase(allocator, "heal-orphan");
    defer allocator.free(base);
    var fake = try fixtures.Fake.create(allocator, base);
    defer fake.deinit();

    var threaded = try fixtures.ioForTests(allocator);
    defer threaded.deinit();
    var store = try seededStore();
    defer store.deinit();
    var rt = try runtimeFor(fake, base, &threaded);
    defer rt.deinit();

    // The orphan owns a directory under the sandbox root (production:
    // its bundle); healing removes it once runsc confirms it is gone.
    // The Actor's own container is present and running, so the only
    // drift is the orphan.
    try rt.createBundle("ac-999999", "/opt/k8e-sandbox/images/default");
    try fake.setContainers("ac-000001 4321 running\nac-999999 1111 running\n");
    const report = try reconcile.collect(allocator, &store, rt.backend());
    defer report.deinit(allocator);
    const healed = try reconcile.heal(rt.backend(), &store, report);
    try std.testing.expectEqual(@as(usize, 1), healed.healed);
    try std.testing.expectEqual(@as(usize, 0), healed.unhealed);

    // collect's inventory list ran first; heal then killed, deleted and
    // confirmed with a second list — 4 invocations, in that order.
    const calls = try fake.calls();
    defer {
        for (calls) |line| allocator.free(line);
        allocator.free(calls);
    }
    try std.testing.expectEqual(@as(usize, 4), calls.len);
    try std.testing.expectEqualSlices(u8, "list", calls[0]);
    try std.testing.expectEqualSlices(u8, "kill ac-999999", calls[1]);
    try std.testing.expectEqualSlices(u8, "delete ac-999999", calls[2]);
    try std.testing.expectEqualSlices(u8, "list", calls[3]);

    // The Actor-owned files are gone.
    const dir = try rt.sandboxDir("ac-999999");
    defer allocator.free(dir);
    var buf: [512]u8 = undefined;
    const dir_c = runtime.cstr(&buf, dir) orelse return error.BundleWriteFailed;
    try std.testing.expect(std.c.access(dir_c, 0) != 0);
}

test "heal does not stop a container that became owned after collect" {
    const base = try fixtures.testBase(allocator, "heal-becomes-owned");
    defer allocator.free(base);
    var fake = try fixtures.Fake.create(allocator, base);
    defer fake.deinit();

    var threaded = try fixtures.ioForTests(allocator);
    defer threaded.deinit();
    var store = try seededStore();
    defer store.deinit();
    var rt = try runtimeFor(fake, base, &threaded);
    defer rt.deinit();

    // ac-000002 lists but has no Actor in collect's snapshot: the
    // created-then-started interleaving (record appended after the
    // snapshot, container started before the list) reads as orphan.
    try fake.setContainers("ac-000001 4321 running\nac-000002 2222 running\n");
    const report = try reconcile.collect(allocator, &store, rt.backend());
    defer report.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), report.items.len);
    try std.testing.expectEqual(reconcile.Kind.orphan_container, report.items[0].kind);

    // The second Actor (ac-000002) registers before heal runs: the
    // premise is stale and the container must not be stopped.
    const scheduled = try store.scheduleActor("t", "agent2", 1);
    defer allocator.free(scheduled.id);
    defer allocator.free(scheduled.worker_id);
    try std.testing.expectEqualStrings("ac-000002", scheduled.id);

    const healed = try reconcile.heal(rt.backend(), &store, report);
    try std.testing.expectEqual(@as(usize, 0), healed.healed);
    try std.testing.expectEqual(@as(usize, 1), healed.unhealed);

    // No kill/delete was issued: collect's list is the only invocation.
    const calls = try fake.calls();
    defer {
        for (calls) |line| allocator.free(line);
        allocator.free(calls);
    }
    try std.testing.expectEqual(@as(usize, 1), calls.len);
    try std.testing.expectEqualSlices(u8, "list", calls[0]);
}

test "a failing runsc list refuses to reconcile" {
    const base = try fixtures.testBase(allocator, "drift-list-failure");
    defer allocator.free(base);
    var fake = try fixtures.Fake.create(allocator, base);
    defer fake.deinit();
    try fake.setExitCode(2);

    var threaded = try fixtures.ioForTests(allocator);
    defer threaded.deinit();
    var store = try seededStore();
    defer store.deinit();
    var rt = try runtimeFor(fake, base, &threaded);
    defer rt.deinit();

    try std.testing.expectError(error.RunscFailed, reconcile.collect(allocator, &store, rt.backend()));
}

test "POST /v1/reconcile heals through the route" {
    const base = try fixtures.testBase(allocator, "route-reconcile");
    defer allocator.free(base);
    var fake = try fixtures.Fake.create(allocator, base);
    defer fake.deinit();

    var threaded = try fixtures.ioForTests(allocator);
    defer threaded.deinit();
    var store = try seededStore();
    defer store.deinit();
    var rt = try runtimeFor(fake, base, &threaded);
    defer rt.deinit();

    // One orphan to heal, plus the Actor's own container accounted for.
    try fake.setContainers("ac-000001 4321 running\nac-999999 1111 running\n");
    const resp = api.route(allocator, &store, rt.backend(), null, "POST", "/v1/reconcile", "", 0);
    defer if (resp.owned) allocator.free(resp.body);
    try std.testing.expect(std.mem.eql(u8, resp.status, "200 OK"));
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"healed\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "orphan_container") != null);
    // Healing changes no Actor record: nothing to persist.
    try std.testing.expect(!resp.mutated);
}

test "GET /v1/reconcile reports without healing" {
    const base = try fixtures.testBase(allocator, "route-reconcile-get");
    defer allocator.free(base);
    var fake = try fixtures.Fake.create(allocator, base);
    defer fake.deinit();

    var threaded = try fixtures.ioForTests(allocator);
    defer threaded.deinit();
    var store = try seededStore();
    defer store.deinit();
    var rt = try runtimeFor(fake, base, &threaded);
    defer rt.deinit();

    try fake.setContainers("ac-000001 4321 running\nac-999999 1111 running\n");
    const resp = api.route(allocator, &store, rt.backend(), null, "GET", "/v1/reconcile", "", 0);
    defer if (resp.owned) allocator.free(resp.body);
    try std.testing.expect(std.mem.eql(u8, resp.status, "200 OK"));
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"healed\":0") != null);
    // The orphan row carries the container id the operator must act on
    // (actorId is empty for orphans — containerId is the only handle).
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"containerId\":\"ac-999999\"") != null);
    // No kill was issued: the GET is dry-run.
    const calls = try fake.calls();
    defer {
        for (calls) |line| allocator.free(line);
        allocator.free(calls);
    }
    try std.testing.expectEqual(@as(usize, 1), calls.len);
    try std.testing.expectEqualSlices(u8, "list", calls[0]);
}

test "reconcile without a runtime answers 503" {
    var store = try seededStore();
    defer store.deinit();
    const resp = api.route(allocator, &store, null, null, "GET", "/v1/reconcile", "", 0);
    defer if (resp.owned) allocator.free(resp.body);
    try std.testing.expect(std.mem.eql(u8, resp.status, "503 Service Unavailable"));
}
