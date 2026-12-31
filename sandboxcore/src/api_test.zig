const std = @import("std");
const testing = std.testing;
const api = @import("api.zig");
const fixtures = @import("test_fixtures.zig");
const images = @import("images.zig");
const warm_pool = @import("warm_pool.zig");
const runtime = @import("runtime.zig");
const state = @import("state.zig");

const Harness = struct {
    store: state.Store,

    fn init() Harness {
        return .{ .store = state.Store.init(testing.allocator) };
    }
    fn deinit(h: *Harness) void {
        h.store.deinit();
    }
};

fn freeResp(resp: *api.Response) void {
    if (resp.owned) testing.allocator.free(resp.body);
    if (resp.owned_status) |s| testing.allocator.free(s);
    if (resp.owned_content_type) |c| testing.allocator.free(c);
    if (resp.delivered_task_id) |id| testing.allocator.free(id);
    resp.releaseRollback(testing.allocator);
}

test "healthz reports ok and version" {
    var h = Harness.init();
    defer h.deinit();

    var resp = api.route(testing.allocator, &h.store, null, null, "GET", "/healthz", "", 0);
    defer freeResp(&resp);
    try testing.expectEqualStrings("200 OK", resp.status);
    try testing.expectEqualStrings("{\"status\":\"ok\",\"service\":\"k8e-sandbox-core\",\"version\":\"0.0.0-skeleton\"}", resp.body);
}

test "create, get, list, delete lifecycle" {
    var h = Harness.init();
    defer h.deinit();

    // Missing name -> 400.
    var bad = api.route(testing.allocator, &h.store, null, null, "POST", "/v1/sandboxes", "{\"tenantId\":\"t\"}", 1);
    defer freeResp(&bad);
    try testing.expectEqualStrings("400 Bad Request", bad.status);

    // Invalid JSON -> 400.
    var junk = api.route(testing.allocator, &h.store, null, null, "POST", "/v1/sandboxes", "{oops", 1);
    defer freeResp(&junk);
    try testing.expectEqualStrings("400 Bad Request", junk.status);

    // Create -> 201 + mutation flag.
    var created = api.route(testing.allocator, &h.store, null, null, "POST", "/v1/sandboxes", "{\"name\":\"dev\",\"tenantId\":\"acme\"}", 42);
    defer freeResp(&created);
    try testing.expectEqualStrings("201 Created", created.status);
    try testing.expect(created.mutated);
    try testing.expect(std.mem.indexOf(u8, created.body, "\"id\":\"sb-000001\"") != null);
    try testing.expect(std.mem.indexOf(u8, created.body, "\"createdAt\":42") != null);

    // List contains it.
    var list = api.route(testing.allocator, &h.store, null, null, "GET", "/v1/sandboxes", "", 0);
    defer freeResp(&list);
    try testing.expectEqualStrings("200 OK", list.status);
    try testing.expect(std.mem.indexOf(u8, list.body, "\"name\":\"dev\"") != null);

    // Get by id.
    var got = api.route(testing.allocator, &h.store, null, null, "GET", "/v1/sandboxes/sb-000001", "", 0);
    defer freeResp(&got);
    try testing.expectEqualStrings("200 OK", got.status);

    // Unknown id -> 404.
    var missing = api.route(testing.allocator, &h.store, null, null, "GET", "/v1/sandboxes/sb-999999", "", 0);
    defer freeResp(&missing);
    try testing.expectEqualStrings("404 Not Found", missing.status);

    // Delete -> 200 + mutation flag; second delete -> 404.
    var deleted = api.route(testing.allocator, &h.store, null, null, "DELETE", "/v1/sandboxes/sb-000001", "", 0);
    defer freeResp(&deleted);
    try testing.expectEqualStrings("200 OK", deleted.status);
    try testing.expect(deleted.mutated);

    var deleted_again = api.route(testing.allocator, &h.store, null, null, "DELETE", "/v1/sandboxes/sb-000001", "", 0);
    defer freeResp(&deleted_again);
    try testing.expectEqualStrings("404 Not Found", deleted_again.status);
}

test "mutating responses carry a releasable rollback payload" {
    var h = Harness.init();
    defer h.deinit();

    // Create: the rollback payload owns the id copy; releasing it must
    // not leak (testing.allocator fails the test on any leak).
    var created = api.route(testing.allocator, &h.store, null, null, "POST", "/v1/sandboxes", "{\"name\":\"rb\"}", 1);
    defer freeResp(&created);
    try testing.expect(created.mutated);
    switch (created.rollback) {
        .created_id => |id| try testing.expectEqualStrings("sb-000001", id),
        else => return error.TestUnexpectedResult,
    }
    created.releaseRollback(testing.allocator);

    // Delete: the rollback payload owns a deep copy of the deleted record.
    var deleted = api.route(testing.allocator, &h.store, null, null, "DELETE", "/v1/sandboxes/sb-000001", "", 0);
    defer freeResp(&deleted);
    try testing.expect(deleted.mutated);
    switch (deleted.rollback) {
        .deleted_record => |rec| try testing.expectEqualStrings("sb-000001", rec.id),
        else => return error.TestUnexpectedResult,
    }
    deleted.releaseRollback(testing.allocator);

    // Non-mutating responses carry no payload.
    var list = api.route(testing.allocator, &h.store, null, null, "GET", "/v1/sandboxes", "", 0);
    defer freeResp(&list);
    try testing.expect(list.rollback == .none);
}

test "fleet index renders html" {
    var h = Harness.init();
    defer h.deinit();

    var created = api.route(testing.allocator, &h.store, null, null, "POST", "/v1/sandboxes", "{\"name\":\"web\"}", 1);
    defer freeResp(&created);

    var index = api.route(testing.allocator, &h.store, null, null, "GET", "/", "", 0);
    defer freeResp(&index);
    try testing.expectEqualStrings("200 OK", index.status);
    try testing.expectEqualStrings("text/html; charset=utf-8", index.content_type);
    // The fleet page lists Actors (ac-*); a bare sandbox registration
    // (sb-*) has no workbench and is not linked.
    try testing.expect(std.mem.indexOf(u8, index.body, "sb-000001") == null);
}

test "workbench proxy without a runtime answers 503" {
    var h = Harness.init();
    defer h.deinit();

    var resp = api.route(testing.allocator, &h.store, null, null, "GET", "/w/sb-000001/", "", 0);
    defer freeResp(&resp);
    try testing.expectEqualStrings("503 Service Unavailable", resp.status);
}

test "workbench proxy 404s an unknown Actor before invoking runsc" {
    var h = Harness.init();
    defer h.deinit();
    var threaded = try fixtures.ioForTests(testing.allocator);
    defer threaded.deinit();
    var rt = try runtime.Runtime.init(testing.allocator, threaded.io(), "/tmp/k8e-wb-404", "runsc", 10_000_000_000);
    defer rt.deinit();

    var resp = api.route(testing.allocator, &h.store, rt.backend(), null, "GET", "/w/ac-999999/", "", 0);
    defer freeResp(&resp);
    try testing.expectEqualStrings("404 Not Found", resp.status);
}

test "workbench proxy refuses a tenantless warm Actor before invoking runsc" {
    const base = try fixtures.testBase(testing.allocator, "wb-warm");
    defer testing.allocator.free(base);
    var fake = try fixtures.Fake.create(testing.allocator, base);
    defer fake.deinit();
    var threaded = try fixtures.ioForTests(testing.allocator);
    defer threaded.deinit();
    var rt = try runtime.Runtime.init(testing.allocator, threaded.io(), base, fake.script, 10_000_000_000);
    defer rt.deinit();
    var store = state.Store.init(testing.allocator);
    defer store.deinit();
    const wid = try store.createWorker(1, 0);
    testing.allocator.free(wid);
    // Tenantless, as warm-pool.ensure schedules its Actors.
    const scheduled = try store.scheduleActor("", "warm", 0);
    defer testing.allocator.free(scheduled.id);
    defer testing.allocator.free(scheduled.worker_id);

    var resp = api.route(testing.allocator, &store, rt.backend(), null, "GET", "/w/ac-000001/", "", 0);
    defer freeResp(&resp);
    try testing.expectEqualStrings("403 Forbidden", resp.status);
}

test "task assignment: the ledger records the goal and the proxy delivers it" {
    const base = try fixtures.testBase(testing.allocator, "tasks");
    defer testing.allocator.free(base);
    var fake = try fixtures.Fake.create(testing.allocator, base);
    defer fake.deinit();
    // The workbench answers 200 on the goal-draft seam.
    try fake.setExecStdout("accepted\n200 text/plain");
    var threaded = try fixtures.ioForTests(testing.allocator);
    defer threaded.deinit();
    var rt = try runtime.Runtime.init(testing.allocator, threaded.io(), base, fake.script, 10_000_000_000);
    defer rt.deinit();
    var store = state.Store.init(testing.allocator);
    defer store.deinit();
    const wid = try store.createWorker(1, 0);
    testing.allocator.free(wid);
    const scheduled = try store.scheduleActor("t", "worker", 0);
    defer testing.allocator.free(scheduled.id);
    defer testing.allocator.free(scheduled.worker_id);

    var resp = api.route(testing.allocator, &store, rt.backend(), null, "POST", "/v1/actors/ac-000001/tasks", "{\"goalText\":\"ship the release\"}", 100);
    defer freeResp(&resp);
    try testing.expectEqualStrings("201 Created", resp.status);
    try testing.expect(resp.mutated);
    try testing.expect(std.mem.indexOf(u8, resp.body, "\"status\":\"accepted\"") != null);
    try testing.expect(std.mem.indexOf(u8, resp.body, "ship the release") != null);

    // The list shows the task; the single-task GET finds it.
    var list = api.route(testing.allocator, &store, rt.backend(), null, "GET", "/v1/actors/ac-000001/tasks", "", 100);
    defer freeResp(&list);
    try testing.expectEqualStrings("200 OK", list.status);
    try testing.expect(std.mem.indexOf(u8, list.body, "tk-1") != null);

    var one = api.route(testing.allocator, &store, rt.backend(), null, "GET", "/v1/actors/ac-000001/tasks/tk-1", "", 100);
    defer freeResp(&one);
    try testing.expectEqualStrings("200 OK", one.status);
    try testing.expect(std.mem.indexOf(u8, one.body, "\"actorId\":\"ac-000001\"") != null);

    // The delivery rode the workbench proxy's exec path (the goal-draft
    // seam with the goal text in the body).
    const calls = try fake.calls();
    defer {
        for (calls) |line| testing.allocator.free(line);
        testing.allocator.free(calls);
    }
    var saw_goal_draft = false;
    for (calls) |line| {
        if (std.mem.indexOf(u8, line, "api/loopx/goal-draft") != null and
            std.mem.indexOf(u8, line, "ship the release") != null) saw_goal_draft = true;
    }
    try testing.expect(saw_goal_draft);
}

test "task assignment: the fleet index lists across Actors and filters by actorId" {
    const base = try fixtures.testBase(testing.allocator, "tasks-fleet");
    defer testing.allocator.free(base);
    var fake = try fixtures.Fake.create(testing.allocator, base);
    defer fake.deinit();
    try fake.setExecStdout("accepted\n200 text/plain");
    var threaded = try fixtures.ioForTests(testing.allocator);
    defer threaded.deinit();
    var rt = try runtime.Runtime.init(testing.allocator, threaded.io(), base, fake.script, 10_000_000_000);
    defer rt.deinit();
    var store = state.Store.init(testing.allocator);
    defer store.deinit();
    const wid = try store.createWorker(4, 0);
    testing.allocator.free(wid);
    const first = try store.scheduleActor("t1", "a", 0);
    defer testing.allocator.free(first.id);
    defer testing.allocator.free(first.worker_id);
    const second = try store.scheduleActor("t2", "b", 0);
    defer testing.allocator.free(second.id);
    defer testing.allocator.free(second.worker_id);

    // One task per Actor.
    var r1 = api.route(testing.allocator, &store, rt.backend(), null, "POST", "/v1/actors/ac-000001/tasks", "{\"goalText\":\"first\"}", 100);
    defer freeResp(&r1);
    try testing.expectEqualStrings("201 Created", r1.status);
    var r2 = api.route(testing.allocator, &store, rt.backend(), null, "POST", "/v1/actors/ac-000002/tasks", "{\"goalText\":\"second\"}", 100);
    defer freeResp(&r2);
    try testing.expectEqualStrings("201 Created", r2.status);

    const TaskView = struct { id: []const u8 = "", actorId: []const u8 = "" };

    // The fleet index shows both, with exact task identities.
    var all = api.route(testing.allocator, &store, rt.backend(), null, "GET", "/v1/tasks", "", 100);
    defer freeResp(&all);
    try testing.expectEqualStrings("200 OK", all.status);
    const parsed_all = try std.json.parseFromSlice([]TaskView, testing.allocator, all.body, .{ .ignore_unknown_fields = true });
    defer parsed_all.deinit();
    try testing.expectEqual(@as(usize, 2), parsed_all.value.len);
    try testing.expectEqualStrings("tk-1", parsed_all.value[0].id);
    try testing.expectEqualStrings("ac-000001", parsed_all.value[0].actorId);
    try testing.expectEqualStrings("tk-2", parsed_all.value[1].id);
    try testing.expectEqualStrings("ac-000002", parsed_all.value[1].actorId);

    // The actorId filter narrows to one, rendering identically to the
    // Actor-scoped list.
    const q = "actorId=ac-000002";
    var filtered = api.routeWithQuery(testing.allocator, &store, rt.backend(), null, "GET", "/v1/tasks", "", false, q, 100);
    defer freeResp(&filtered);
    try testing.expectEqualStrings("200 OK", filtered.status);
    const parsed_filtered = try std.json.parseFromSlice([]TaskView, testing.allocator, filtered.body, .{ .ignore_unknown_fields = true });
    defer parsed_filtered.deinit();
    try testing.expectEqual(@as(usize, 1), parsed_filtered.value.len);
    try testing.expectEqualStrings("tk-2", parsed_filtered.value[0].id);
    try testing.expectEqualStrings("ac-000002", parsed_filtered.value[0].actorId);
    var scoped = api.route(testing.allocator, &store, rt.backend(), null, "GET", "/v1/actors/ac-000002/tasks", "", 100);
    defer freeResp(&scoped);
    try testing.expectEqualStrings("200 OK", scoped.status);
    try testing.expectEqualStrings(scoped.body, filtered.body);

    // Percent-encoded values and names decode before matching: neither
    // ?actorId=ac%2D000002 nor ?%61ctorId=ac-000002 falls through to
    // the fleet list.
    var encoded_value = api.routeWithQuery(testing.allocator, &store, rt.backend(), null, "GET", "/v1/tasks", "", false, "actorId=ac%2D000002", 100);
    defer freeResp(&encoded_value);
    try testing.expectEqualStrings("200 OK", encoded_value.status);
    try testing.expectEqualStrings(scoped.body, encoded_value.body);
    var encoded_key = api.routeWithQuery(testing.allocator, &store, rt.backend(), null, "GET", "/v1/tasks", "", false, "%61ctorId=ac-000002", 100);
    defer freeResp(&encoded_key);
    try testing.expectEqualStrings("200 OK", encoded_key.status);
    try testing.expectEqualStrings(scoped.body, encoded_key.body);

    // A bare key without '=' is rejected rather than silently ignored;
    // actorId= keeps its existing empty-Actor 404 behavior.
    var bare = api.routeWithQuery(testing.allocator, &store, rt.backend(), null, "GET", "/v1/tasks", "", false, "actorId", 100);
    defer freeResp(&bare);
    try testing.expectEqualStrings("400 Bad Request", bare.status);
    var empty = api.routeWithQuery(testing.allocator, &store, rt.backend(), null, "GET", "/v1/tasks", "", false, "actorId=", 100);
    defer freeResp(&empty);
    try testing.expectEqualStrings("404 Not Found", empty.status);

    // Unsupported methods on the collection route answer 405.
    var wrong_method = api.route(testing.allocator, &store, rt.backend(), null, "POST", "/v1/tasks", "", 100);
    defer freeResp(&wrong_method);
    try testing.expectEqualStrings("405 Method Not Allowed", wrong_method.status);

    // An unknown Actor in the filter 404s.
    var unknown = api.routeWithQuery(testing.allocator, &store, rt.backend(), null, "GET", "/v1/tasks", "", false, "actorId=ac-999999", 100);
    defer freeResp(&unknown);
    try testing.expectEqualStrings("404 Not Found", unknown.status);
}

test "task assignment: a failed delivery marks the task failed, the ledger keeps it" {
    const base = try fixtures.testBase(testing.allocator, "tasks-fail");
    defer testing.allocator.free(base);
    var fake = try fixtures.Fake.create(testing.allocator, base);
    defer fake.deinit();
    // The proxy reaches the sandbox but the workbench 503s.
    try fake.setExecStdout("nope\n503 text/plain");
    var threaded = try fixtures.ioForTests(testing.allocator);
    defer threaded.deinit();
    var rt = try runtime.Runtime.init(testing.allocator, threaded.io(), base, fake.script, 10_000_000_000);
    defer rt.deinit();
    var store = state.Store.init(testing.allocator);
    defer store.deinit();
    const wid = try store.createWorker(1, 0);
    testing.allocator.free(wid);
    const scheduled = try store.scheduleActor("t", "worker", 0);
    defer testing.allocator.free(scheduled.id);
    defer testing.allocator.free(scheduled.worker_id);

    var resp = api.route(testing.allocator, &store, rt.backend(), null, "POST", "/v1/actors/ac-000001/tasks", "{\"goalText\":\"x\"}", 100);
    defer freeResp(&resp);
    try testing.expectEqualStrings("502 Bad Gateway", resp.status);
    try testing.expect(resp.mutated);

    // The ledger keeps the failed task (retry is a new POST).
    var list = api.route(testing.allocator, &store, rt.backend(), null, "GET", "/v1/actors/ac-000001/tasks", "", 100);
    defer freeResp(&list);
    try testing.expectEqualStrings("200 OK", list.status);
    try testing.expect(std.mem.indexOf(u8, list.body, "\"status\":\"failed\"") != null);
}
test "clone branches a running Actor from a sleeping one's checkpoint" {
    const base = try fixtures.testBase(testing.allocator, "clone");
    defer testing.allocator.free(base);
    var fake = try fixtures.Fake.create(testing.allocator, base);
    defer fake.deinit();
    var threaded = try fixtures.ioForTests(testing.allocator);
    defer threaded.deinit();
    var rt = try runtime.Runtime.init(testing.allocator, threaded.io(), base, fake.script, 10_000_000_000);
    defer rt.deinit();
    var store = state.Store.init(testing.allocator);
    defer store.deinit();
    const wid = try store.createWorker(4, 0);
    testing.allocator.free(wid);
    const scheduled = try store.scheduleActor("t", "original", 0);
    defer testing.allocator.free(scheduled.id);
    defer testing.allocator.free(scheduled.worker_id);

    // The bundle exists (the warm pool's ensure creates it); the wake's
    // restore needs it as the cwd.
    try rt.createBundle("ac-000001", "/opt/img");
    // Sleep the Actor (checkpoint exists at the canonical path), then
    // clone it. The fake's checkpoint dir is the runtime's canonical
    // one; create it so the copy has something to copy.
    var resp = api.route(testing.allocator, &store, rt.backend(), null, "POST", "/v1/actors/ac-000001/sleep", "", 100);
    defer freeResp(&resp);
    try testing.expectEqualStrings("200 OK", resp.status);

    // The runtime's canonical checkpoint path is <sandbox_root>/<id>/
    // checkpoint (the fake runsc records the argv but writes no files):
    // the test creates the checkpoint image itself.
    const ckpt_dir = try std.fmt.allocPrint(testing.allocator, "{s}/ac-000001/checkpoint", .{base});
    defer testing.allocator.free(ckpt_dir);
    const marker = try std.fmt.allocPrint(testing.allocator, "{s}/img", .{ckpt_dir});
    defer testing.allocator.free(marker);
    try runtime.mkdirp(ckpt_dir);
    try fixtures.writeFile(marker, "checkpoint-bytes");

    var clone_resp = api.route(testing.allocator, &store, rt.backend(), null, "POST", "/v1/actors/ac-000001/clone", "{\"name\":\"clone-1\"}", 200);
    defer freeResp(&clone_resp);
    try testing.expectEqualStrings("201 Created", clone_resp.status);
    // The clone is SLEEPING: it owns a checkpoint copy but no sandbox —
    // the reconcile invariant (a sleeping Actor owns no container)
    // holds; the caller wakes it like any other checkpointed Actor.
    try testing.expect(std.mem.indexOf(u8, clone_resp.body, "\"status\":\"sleeping\"") != null);
    try testing.expect(std.mem.indexOf(u8, clone_resp.body, "clone-1") != null);

    // The clone's checkpoint is its OWN copy (the source's next wake
    // cannot race it).
    const clone_marker = try std.fmt.allocPrint(testing.allocator, "{s}/ac-000002/checkpoint/img", .{base});
    defer testing.allocator.free(clone_marker);
    const copied = fixtures.readFile(testing.allocator, clone_marker, 64) catch
        return error.TestUnexpectedResult;
    defer testing.allocator.free(copied);
    try testing.expectEqualStrings("checkpoint-bytes", copied);

    // The source is untouched (still sleeping, its checkpoint intact).
    var src = api.route(testing.allocator, &store, rt.backend(), null, "GET", "/v1/actors/ac-000001", "", 200);
    defer freeResp(&src);
    try testing.expectEqualStrings("200 OK", src.status);
    try testing.expect(std.mem.indexOf(u8, src.body, "\"status\":\"sleeping\"") != null);

    // Cloning a running Actor answers 409 (no checkpoint to branch from).
    var wake_resp = api.route(testing.allocator, &store, rt.backend(), null, "POST", "/v1/actors/ac-000001/wake", "", 300);
    defer freeResp(&wake_resp);
    try testing.expectEqualStrings("200 OK", wake_resp.status);
    var clone2 = api.route(testing.allocator, &store, rt.backend(), null, "POST", "/v1/actors/ac-000001/clone", "{\"name\":\"clone-2\"}", 300);
    defer freeResp(&clone2);
    try testing.expectEqualStrings("409 Conflict", clone2.status);
}

test "bulk reset restores a batch to their checkpoints, reporting per-item outcomes" {
    const base = try fixtures.testBase(testing.allocator, "bulk");
    defer testing.allocator.free(base);
    var fake = try fixtures.Fake.create(testing.allocator, base);
    defer fake.deinit();
    var threaded = try fixtures.ioForTests(testing.allocator);
    defer threaded.deinit();
    var rt = try runtime.Runtime.init(testing.allocator, threaded.io(), base, fake.script, 10_000_000_000);
    defer rt.deinit();
    var store = state.Store.init(testing.allocator);
    defer store.deinit();
    const wid = try store.createWorker(8, 0);
    testing.allocator.free(wid);
    try rt.createBundle("ac-000001", "/opt/img");
    try rt.createBundle("ac-000002", "/opt/img");
    const first = try store.scheduleActor("t", "a", 0);
    defer testing.allocator.free(first.id);
    defer testing.allocator.free(first.worker_id);
    const second = try store.scheduleActor("t", "b", 0);
    defer testing.allocator.free(second.id);
    defer testing.allocator.free(second.worker_id);

    // One running (sleep+wake resets it), one already sleeping (the
    // sleep 409 counts as progress; the wake resets it). An unknown id
    // fails its item without stopping the batch.
    const body = "{\"ids\":[\"ac-000001\",\"ac-000002\",\"ac-999999\"]}";
    var resp = api.route(testing.allocator, &store, rt.backend(), null, "POST", "/v1/actors/bulk-reset", body, 100);
    defer freeResp(&resp);
    try testing.expectEqualStrings("200 OK", resp.status);
    try testing.expect(std.mem.indexOf(u8, resp.body, "\"reset\":2") != null);
    try testing.expect(std.mem.indexOf(u8, resp.body, "\"failed\":1") != null);
    try testing.expect(std.mem.indexOf(u8, resp.body, "\"id\":\"ac-000001\",\"reset\":true") != null);
    try testing.expect(std.mem.indexOf(u8, resp.body, "\"id\":\"ac-000002\",\"reset\":true") != null);
    try testing.expect(std.mem.indexOf(u8, resp.body, "\"stage\":\"sleep\"") != null);

    // Both Actors end running (reset to their checkpoints).
    var one = api.route(testing.allocator, &store, rt.backend(), null, "GET", "/v1/actors/ac-000001", "", 200);
    defer freeResp(&one);
    try testing.expect(std.mem.indexOf(u8, one.body, "\"status\":\"running\"") != null);
    var two = api.route(testing.allocator, &store, rt.backend(), null, "GET", "/v1/actors/ac-000002", "", 200);
    defer freeResp(&two);
    try testing.expect(std.mem.indexOf(u8, two.body, "\"status\":\"running\"") != null);

    // An empty ids list answers 400.
    var empty = api.route(testing.allocator, &store, rt.backend(), null, "POST", "/v1/actors/bulk-reset", "{\"ids\":[]}", 200);
    defer freeResp(&empty);
    try testing.expectEqualStrings("400 Bad Request", empty.status);
}

test "bulk reset persists a batch whose sleeps committed but wakes failed" {
    const base = try fixtures.testBase(testing.allocator, "bulk-dur");
    defer testing.allocator.free(base);
    var fake = try fixtures.Fake.create(testing.allocator, base);
    defer fake.deinit();
    var threaded = try fixtures.ioForTests(testing.allocator);
    defer threaded.deinit();
    var rt = try runtime.Runtime.init(testing.allocator, threaded.io(), base, fake.script, 10_000_000_000);
    defer rt.deinit();
    var store = state.Store.init(testing.allocator);
    defer store.deinit();
    const wid = try store.createWorker(4, 0);
    testing.allocator.free(wid);
    const scheduled = try store.scheduleActor("t", "a", 0);
    defer testing.allocator.free(scheduled.id);
    defer testing.allocator.free(scheduled.worker_id);
    try rt.createBundle("ac-000001", "/opt/img");

    // The wake's restore is scripted to fail, but the sleep before it
    // still commits — an irreversible checkpoint + stop, and the
    // Actor's status flips running -> sleeping. So this batch mutates
    // the store while resetting nothing (reset == 0). The response
    // must carry mutated: main.zig only persists mutated responses,
    // and a 200 that skips the persist acks a store the state file
    // cannot recover (on restart the Actor is resurrected running
    // with no sandbox).
    try fixtures.writeFile(fake.fail_on, "restore");
    const body = "{\"ids\":[\"ac-000001\"]}";
    var resp = api.route(testing.allocator, &store, rt.backend(), null, "POST", "/v1/actors/bulk-reset", body, 100);
    defer freeResp(&resp);
    try testing.expectEqualStrings("200 OK", resp.status);
    try testing.expect(std.mem.indexOf(u8, resp.body, "\"reset\":0") != null);
    try testing.expect(std.mem.indexOf(u8, resp.body, "\"failed\":1") != null);
    try testing.expect(std.mem.indexOf(u8, resp.body, "\"stage\":\"wake\"") != null);
    try testing.expect(resp.mutated);

    // The Actor ends sleeping (the wake rolled back to its checkpoint).
    var one = api.route(testing.allocator, &store, rt.backend(), null, "GET", "/v1/actors/ac-000001", "", 200);
    defer freeResp(&one);
    try testing.expect(std.mem.indexOf(u8, one.body, "\"status\":\"sleeping\"") != null);
}
test "task assignment: 404 for an unknown Actor, 409 for a sleeping one" {
    var h = Harness.init();
    defer h.deinit();

    var resp = api.route(testing.allocator, &h.store, null, null, "POST", "/v1/actors/ac-999999/tasks", "{\"goalText\":\"x\"}", 0);
    defer freeResp(&resp);
    try testing.expectEqualStrings("404 Not Found", resp.status);
}

test "task assignment: tenant boundary, actor ownership, method check, and goal escaping" {
    const base = try fixtures.testBase(testing.allocator, "tasks-boundary");
    defer testing.allocator.free(base);
    var fake = try fixtures.Fake.create(testing.allocator, base);
    defer fake.deinit();
    try fake.setExecStdout("accepted\n200 text/plain");
    var threaded = try fixtures.ioForTests(testing.allocator);
    defer threaded.deinit();
    var rt = try runtime.Runtime.init(testing.allocator, threaded.io(), base, fake.script, 10_000_000_000);
    defer rt.deinit();
    var store = state.Store.init(testing.allocator);
    defer store.deinit();
    const wid = try store.createWorker(3, 0);
    testing.allocator.free(wid);

    // A tenantless warm-pool Actor cannot receive work before a claim binds.
    const warm = try store.scheduleActor("", "warm", 0);
    defer testing.allocator.free(warm.id);
    defer testing.allocator.free(warm.worker_id);
    var forbidden = api.route(testing.allocator, &store, rt.backend(), null, "POST", "/v1/actors/ac-000001/tasks", "{\"goalText\":\"x\"}", 100);
    defer freeResp(&forbidden);
    try testing.expectEqualStrings("403 Forbidden", forbidden.status);
    try testing.expect(!forbidden.mutated);

    // A sleeping Actor rejects work with 409 before any task is created.
    const sleeper = try store.scheduleActor("t", "worker", 0);
    defer testing.allocator.free(sleeper.id);
    defer testing.allocator.free(sleeper.worker_id);
    var slept = api.route(testing.allocator, &store, null, null, "POST", "/v1/actors/ac-000002/sleep", "", 100);
    defer freeResp(&slept);
    try testing.expectEqualStrings("200 OK", slept.status);
    var conflict = api.route(testing.allocator, &store, rt.backend(), null, "POST", "/v1/actors/ac-000002/tasks", "{\"goalText\":\"x\"}", 100);
    defer freeResp(&conflict);
    try testing.expectEqualStrings("409 Conflict", conflict.status);
    try testing.expect(!conflict.mutated);

    // An assigned Actor takes a goal containing quotes and a backslash.
    const assigned = try store.scheduleActor("t", "worker", 0);
    defer testing.allocator.free(assigned.id);
    defer testing.allocator.free(assigned.worker_id);
    var created = api.route(testing.allocator, &store, rt.backend(), null, "POST", "/v1/actors/ac-000003/tasks", "{\"goalText\":\"a\\\"b\\\\c\"}", 100);
    defer freeResp(&created);
    try testing.expectEqualStrings("201 Created", created.status);
    try testing.expect(created.mutated);
    const ParsedTask = struct { goalText: []const u8 = "" };
    const parsed_created = try std.json.parseFromSlice(ParsedTask, testing.allocator, created.body, .{ .ignore_unknown_fields = true });
    defer parsed_created.deinit();
    try testing.expectEqualStrings("a\"b\\c", parsed_created.value.goalText);

    // The outbound body JSON-escapes the stored goal (same string).
    const calls = try fake.calls();
    defer {
        for (calls) |line| testing.allocator.free(line);
        testing.allocator.free(calls);
    }
    var saw_escaped = false;
    for (calls) |line| {
        if (std.mem.indexOf(u8, line, "{\"goalText\":\"a\\\"b\\\\c\"}") != null) saw_escaped = true;
    }
    try testing.expect(saw_escaped);

    // Unsupported methods cannot read a task; another Actor cannot either.
    var wrong_method = api.route(testing.allocator, &store, rt.backend(), null, "DELETE", "/v1/actors/ac-000003/tasks/tk-1", "", 100);
    defer freeResp(&wrong_method);
    try testing.expectEqualStrings("405 Method Not Allowed", wrong_method.status);
    var other_actor = api.route(testing.allocator, &store, rt.backend(), null, "GET", "/v1/actors/ac-000001/tasks/tk-1", "", 100);
    defer freeResp(&other_actor);
    try testing.expectEqualStrings("404 Not Found", other_actor.status);
    var one = api.route(testing.allocator, &store, rt.backend(), null, "GET", "/v1/actors/ac-000003/tasks/tk-1", "", 100);
    defer freeResp(&one);
    try testing.expectEqualStrings("200 OK", one.status);
}

fn persistRejected(_: std.mem.Allocator, _: *state.Store) bool {
    return false;
}

fn persistAccepted(_: std.mem.Allocator, _: *state.Store) bool {
    return true;
}

test "task assignment: durable ledger before delivery, and accepted outcome is identifiable" {
    const base = try fixtures.testBase(testing.allocator, "tasks-persist");
    defer testing.allocator.free(base);
    var fake = try fixtures.Fake.create(testing.allocator, base);
    defer fake.deinit();
    try fake.setExecStdout("accepted\n200 text/plain");
    var threaded = try fixtures.ioForTests(testing.allocator);
    defer threaded.deinit();
    var rt = try runtime.Runtime.init(testing.allocator, threaded.io(), base, fake.script, 10_000_000_000);
    defer rt.deinit();
    var store = state.Store.init(testing.allocator);
    defer store.deinit();
    const wid = try store.createWorker(1, 0);
    testing.allocator.free(wid);
    const scheduled = try store.scheduleActor("t", "worker", 0);
    defer testing.allocator.free(scheduled.id);
    defer testing.allocator.free(scheduled.worker_id);

    // A failed pre-delivery snapshot stops the route before the workbench
    // is invoked, while still reporting the created ledger mutation.
    var refused = api.routeWithPersist(testing.allocator, &store, rt.backend(), null, "POST", "/v1/actors/ac-000001/tasks", "{\"goalText\":\"ship\"}", false, "", 100, persistRejected);
    defer freeResp(&refused);
    try testing.expectEqualStrings("500 Internal Server Error", refused.status);
    try testing.expect(refused.mutated);
    try testing.expect(refused.delivered_task_id == null);
    // The undelivered record is marked failed, not indistinguishable from
    // an interrupted `dispatched` delivery.
    var undelivered = api.route(testing.allocator, &store, rt.backend(), null, "GET", "/v1/actors/ac-000001/tasks/tk-1", "", 100);
    defer freeResp(&undelivered);
    try testing.expectEqualStrings("200 OK", undelivered.status);
    try testing.expect(std.mem.indexOf(u8, undelivered.body, "\"status\":\"failed\"") != null);

    // With persistence available, the goal is delivered and the response
    // carries the task id so a final persist failure can warn the caller.
    var delivered = api.routeWithPersist(testing.allocator, &store, rt.backend(), null, "POST", "/v1/actors/ac-000001/tasks", "{\"goalText\":\"ship\"}", false, "", 100, persistAccepted);
    defer freeResp(&delivered);
    try testing.expectEqualStrings("201 Created", delivered.status);
    try testing.expect(delivered.mutated);
    try testing.expectEqualStrings("tk-2", delivered.delivered_task_id.?);

    const calls = try fake.calls();
    defer {
        for (calls) |line| testing.allocator.free(line);
        testing.allocator.free(calls);
    }
    // Only the accepted call reached the workbench goal-draft seam (the
    // persisted-failure call never invoked runsc exec).
    var goal_drafts: usize = 0;
    for (calls) |line| {
        if (std.mem.indexOf(u8, line, "api/loopx/goal-draft") != null) goal_drafts += 1;
    }
    try testing.expectEqual(@as(usize, 1), goal_drafts);
}

const ObservedAcceptBackend = struct {
    fail: bool = true,

    fn backend(self: *ObservedAcceptBackend) runtime.Backend {
        return .{ .ctx = self, .vtable = &.{
            .createBundle = failCreateBundle,
            .start = failStart,
            .stop = failStop,
            .removeSandboxFiles = noop,
            .listSandboxes = failList,
            .checkpoint = failStart,
            .restore = failStart,
            .checkpointDir = failDir,
            .workbenchRequest = failWb,
            .workbenchRequestObserved = observedWb,
        } };
    }
    fn failCreateBundle(_: *anyopaque, _: []const u8, _: []const u8) anyerror!void {
        return error.Unsupported;
    }
    fn failDir(_: *anyopaque, _: std.mem.Allocator, _: []const u8) anyerror![]u8 {
        return error.Unsupported;
    }
    fn failStart(_: *anyopaque, _: []const u8) anyerror!void {
        return error.Unsupported;
    }
    fn failStop(_: *anyopaque, _: []const u8) anyerror!runtime.StopOutcome {
        return error.Unsupported;
    }
    fn noop(_: *anyopaque, _: []const u8) void {}
    fn failList(_: *anyopaque, _: std.mem.Allocator) anyerror![]runtime.Container {
        return error.Unsupported;
    }
    fn failWb(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8, _: []const u8, _: []const u8) anyerror!runtime.WorkbenchResponse {
        return error.Unsupported;
    }
    fn observedWb(
        ctx: *anyopaque,
        allocator: std.mem.Allocator,
        _: []const u8,
        _: []const u8,
        _: []const u8,
        _: []const u8,
        observed: ?*u16,
    ) anyerror!runtime.WorkbenchResponse {
        const self: *ObservedAcceptBackend = @ptrCast(@alignCast(ctx));
        // The workbench accepted the goal (200), but copying its
        // Content-Type or body failed afterwards (or curl exited nonzero
        // with a 200 status line, leaving the local 502 fallback).
        if (observed) |o| o.* = 200;
        if (self.fail) return error.OutOfMemory;
        return .{ .status = "502 Bad Gateway", .body = try allocator.dupe(u8, "partial") };
    }
};

test "task assignment: observed 200 with a buffering failure is not recorded as failed" {
    var store = state.Store.init(testing.allocator);
    defer store.deinit();
    const wid = try store.createWorker(1, 0);
    testing.allocator.free(wid);
    const scheduled = try store.scheduleActor("t", "worker", 0);
    defer testing.allocator.free(scheduled.id);
    defer testing.allocator.free(scheduled.worker_id);
    var custom = ObservedAcceptBackend{};

    var resp = api.route(testing.allocator, &store, custom.backend(), null, "POST", "/v1/actors/ac-000001/tasks", "{\"goalText\":\"ship\"}", 100);
    defer freeResp(&resp);
    try testing.expectEqualStrings("500 Internal Server Error", resp.status);
    try testing.expect(resp.mutated);
    try testing.expectEqualStrings("tk-1", resp.delivered_task_id.?);
    try testing.expect(std.mem.indexOf(u8, resp.body, "do not resubmit") != null);
    try testing.expect(std.mem.indexOf(u8, resp.body, "tk-1") != null);

    var one = api.route(testing.allocator, &store, custom.backend(), null, "GET", "/v1/actors/ac-000001/tasks/tk-1", "", 100);
    defer freeResp(&one);
    try testing.expectEqualStrings("200 OK", one.status);
    try testing.expect(std.mem.indexOf(u8, one.body, "\"status\":\"accepted\"") != null);
}

test "task assignment: observed 200 with a 502 fallback status is not recorded as failed" {
    var store = state.Store.init(testing.allocator);
    defer store.deinit();
    const wid = try store.createWorker(1, 0);
    testing.allocator.free(wid);
    const scheduled = try store.scheduleActor("t", "worker", 0);
    defer testing.allocator.free(scheduled.id);
    defer testing.allocator.free(scheduled.worker_id);
    var custom = ObservedAcceptBackend{ .fail = false };

    var resp = api.route(testing.allocator, &store, custom.backend(), null, "POST", "/v1/actors/ac-000001/tasks", "{\"goalText\":\"ship\"}", 100);
    defer freeResp(&resp);
    try testing.expectEqualStrings("500 Internal Server Error", resp.status);
    try testing.expect(resp.mutated);
    try testing.expectEqualStrings("tk-1", resp.delivered_task_id.?);
    try testing.expect(std.mem.indexOf(u8, resp.body, "do not resubmit") != null);

    var one = api.route(testing.allocator, &store, custom.backend(), null, "GET", "/v1/actors/ac-000001/tasks/tk-1", "", 100);
    defer freeResp(&one);
    try testing.expectEqualStrings("200 OK", one.status);
    try testing.expect(std.mem.indexOf(u8, one.body, "\"status\":\"accepted\"") != null);
}

test "task assignment: delivered_task_id outlives its Actor's task record" {
    const base = try fixtures.testBase(testing.allocator, "tasks-id-ownership");
    defer testing.allocator.free(base);
    var fake = try fixtures.Fake.create(testing.allocator, base);
    defer fake.deinit();
    try fake.setExecStdout("accepted\n200 text/plain");
    var threaded = try fixtures.ioForTests(testing.allocator);
    defer threaded.deinit();
    var rt = try runtime.Runtime.init(testing.allocator, threaded.io(), base, fake.script, 10_000_000_000);
    defer rt.deinit();
    var store = state.Store.init(testing.allocator);
    defer store.deinit();
    const wid = try store.createWorker(1, 0);
    testing.allocator.free(wid);
    const scheduled = try store.scheduleActor("t", "worker", 0);
    defer testing.allocator.free(scheduled.id);
    defer testing.allocator.free(scheduled.worker_id);

    var resp = api.route(testing.allocator, &store, rt.backend(), null, "POST", "/v1/actors/ac-000001/tasks", "{\"goalText\":\"ship\"}", 100);
    defer freeResp(&resp);
    try testing.expectEqualStrings("201 Created", resp.status);
    try testing.expectEqualStrings("tk-1", resp.delivered_task_id.?);

    // Once the lifecycle gate is released, deleteActor reclaims the task
    // record; the response must still own a valid task id to report.
    try testing.expect(try store.deleteActor("ac-000001"));
    try testing.expectEqualStrings("tk-1", resp.delivered_task_id.?);
}

test "workbench proxy passes through status, content type, query, and body" {
    const base = try fixtures.testBase(testing.allocator, "wb-proxy");
    defer testing.allocator.free(base);
    var fake = try fixtures.Fake.create(testing.allocator, base);
    defer fake.deinit();
    try fake.setExecStdout("queued\n202 text/plain");
    var threaded = try fixtures.ioForTests(testing.allocator);
    defer threaded.deinit();
    var rt = try runtime.Runtime.init(testing.allocator, threaded.io(), base, fake.script, 10_000_000_000);
    defer rt.deinit();
    var store = state.Store.init(testing.allocator);
    defer store.deinit();
    const wid = try store.createWorker(1, 0);
    testing.allocator.free(wid);
    const scheduled = try store.scheduleActor("t", "web", 0);
    defer testing.allocator.free(scheduled.id);
    defer testing.allocator.free(scheduled.worker_id);

    var resp = api.routeWithQuery(testing.allocator, &store, rt.backend(), null, "POST", "/w/ac-000001/chat", "hello-body", false, "next=/a?b=1", 0);
    defer freeResp(&resp);
    try testing.expectEqualStrings("202 Accepted", resp.status);
    try testing.expectEqualStrings("text/plain", resp.content_type);
    try testing.expectEqualStrings("queued", resp.body);

    // The workbench saw the full request target and the body.
    const calls = try fake.calls();
    defer {
        for (calls) |line| testing.allocator.free(line);
        testing.allocator.free(calls);
    }
    // The write-out arg's embedded newline splits the fake log line.
    var saw_url = false;
    var saw_body = false;
    var saw_raw = false;
    for (calls) |line| {
        if (std.mem.indexOf(u8, line, "http://127.0.0.1:8796/chat?next=/a?b=1") != null) saw_url = true;
        if (std.mem.indexOf(u8, line, "--data-raw") != null) saw_raw = true;
        if (std.mem.indexOf(u8, line, "hello-body") != null) saw_body = true;
    }
    try std.testing.expect(saw_url);
    try std.testing.expect(saw_body);
    try std.testing.expect(saw_raw);
}

test "routing rejects unknown paths and wrong methods" {
    var h = Harness.init();
    defer h.deinit();

    var unknown = api.route(testing.allocator, &h.store, null, null, "GET", "/nope", "", 0);
    defer freeResp(&unknown);
    try testing.expectEqualStrings("404 Not Found", unknown.status);

    var wrong = api.route(testing.allocator, &h.store, null, null, "PUT", "/v1/sandboxes", "", 0);
    defer freeResp(&wrong);
    try testing.expectEqualStrings("405 Method Not Allowed", wrong.status);

    var trailing = api.route(testing.allocator, &h.store, null, null, "GET", "/v1/sandboxes/", "", 0);
    defer freeResp(&trailing);
    try testing.expectEqualStrings("404 Not Found", trailing.status);
}

test "delete leaves the sandbox in place when response allocation fails" {
    var h = Harness.init();
    defer h.deinit();
    const id = try h.store.create("keep", "", 0);
    defer testing.allocator.free(id);

    // Explicit FailingAllocator over the real allocator: frees must reach
    // the same allocator that allocated (testing.failing_allocator sits on
    // an empty FixedBufferAllocator in Zig 0.17 and cannot free).
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    const resp = api.route(failing.allocator(), &h.store, null, null, "DELETE", "/v1/sandboxes/sb-000001", "", 0);
    try testing.expectEqualStrings("500 Internal Server Error", resp.status);
    try testing.expect(!resp.mutated);
    const record = (try h.store.getJSON(testing.allocator, id)) orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(record);
}

test "create rolls back when the response cannot be rendered" {
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var h = Harness.init();
        defer h.deinit();
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        const allocator = failing.allocator();

        var resp = api.route(allocator, &h.store, null, null, "POST", "/v1/sandboxes", "{\"name\":\"dev\"}", 0);
        defer if (resp.owned) testing.allocator.free(resp.body);
        defer resp.releaseRollback(allocator);

        const record = try h.store.getJSON(testing.allocator, "sb-000001");
        defer if (record) |data| testing.allocator.free(data);

        if (resp.status[0] == '2') {
            // Every allocation point survived: exactly one acknowledged record.
            try testing.expect(resp.mutated);
            try testing.expect(record != null);
            return;
        }
        // Any allocation failure: nothing committed, so a retry is safe.
        try testing.expectEqualStrings("500 Internal Server Error", resp.status);
        try testing.expect(!resp.mutated);
        try testing.expect(record == null);
    }
}

// ── Actor/Worker routes ──

test "worker lifecycle: create, list, delete, 409 while assigned" {
    var h = Harness.init();
    defer h.deinit();

    // Missing/zero capacity -> 400.
    var bad = api.route(testing.allocator, &h.store, null, null, "POST", "/v1/workers", "{\"capacity\":0}", 1);
    defer freeResp(&bad);
    try testing.expectEqualStrings("400 Bad Request", bad.status);

    // Create -> 201 with utilization.
    var created = api.route(testing.allocator, &h.store, null, null, "POST", "/v1/workers", "{\"capacity\":2}", 1);
    defer freeResp(&created);
    try testing.expectEqualStrings("201 Created", created.status);
    try testing.expect(created.mutated);
    try testing.expect(std.mem.indexOf(u8, created.body, "\"id\":\"wk-000001\"") != null);
    try testing.expect(std.mem.indexOf(u8, created.body, "\"capacity\":2") != null);
    try testing.expect(std.mem.indexOf(u8, created.body, "\"running\":0") != null);

    // List shows it.
    var list = api.route(testing.allocator, &h.store, null, null, "GET", "/v1/workers", "", 0);
    defer freeResp(&list);
    try testing.expect(std.mem.indexOf(u8, list.body, "wk-000001") != null);

    // Get by id; unknown -> 404.
    var got = api.route(testing.allocator, &h.store, null, null, "GET", "/v1/workers/wk-000001", "", 0);
    defer freeResp(&got);
    try testing.expectEqualStrings("200 OK", got.status);
    var missing = api.route(testing.allocator, &h.store, null, null, "GET", "/v1/workers/wk-999999", "", 0);
    defer freeResp(&missing);
    try testing.expectEqualStrings("404 Not Found", missing.status);

    // Actor scheduled onto it -> DELETE conflicts (409).
    var actor = api.route(testing.allocator, &h.store, null, null, "POST", "/v1/actors", "{\"name\":\"a\",\"tenantId\":\"t\"}", 2);
    defer freeResp(&actor);
    try testing.expectEqualStrings("201 Created", actor.status);
    var conflict = api.route(testing.allocator, &h.store, null, null, "DELETE", "/v1/workers/wk-000001", "", 0);
    defer freeResp(&conflict);
    try testing.expectEqualStrings("409 Conflict", conflict.status);

    // After the Actor is gone, the DELETE succeeds.
    var gone = api.route(testing.allocator, &h.store, null, null, "DELETE", "/v1/actors/ac-000001", "", 0);
    defer freeResp(&gone);
    try testing.expectEqualStrings("200 OK", gone.status);
    var deleted = api.route(testing.allocator, &h.store, null, null, "DELETE", "/v1/workers/wk-000001", "", 0);
    defer freeResp(&deleted);
    try testing.expectEqualStrings("200 OK", deleted.status);
    try testing.expect(deleted.mutated);
}

test "worker create render failure reports whether cleanup left a Worker" {
    // The cleanup fails when the freshly created Worker already has a
    // running Actor assigned — reachable when an Actor is scheduled
    // between creation and cleanup. Seed that state directly: the Actor
    // references the id the route is about to mint (next_worker_id = 1,
    // no Workers restored), which a snapshot could never contain (a
    // running Actor must reference a restored Worker) but a concurrent
    // schedule can produce in memory.
    for ([_]bool{ false, true }) |assigned| {
        var store = state.Store.init(testing.allocator);
        defer store.deinit();
        if (assigned) {
            try store.actors.append(.{
                .id = try testing.allocator.dupe(u8, "ac-000001"),
                .worker_id = try testing.allocator.dupe(u8, "wk-000001"),
                .status = try testing.allocator.dupe(u8, "running"),
                .tenant_id = try testing.allocator.dupe(u8, ""),
                .name = try testing.allocator.dupe(u8, "seed"),
                .checkpoint_ref = try testing.allocator.dupe(u8, ""),
                .created_at = 1,
                .last_transition_at = 1,
            });
        }
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });

        var resp = api.route(failing.allocator(), &store, null, null, "POST", "/v1/workers", "", 1);
        defer freeResp(&resp);
        try testing.expectEqualStrings("500 Internal Server Error", resp.status);
        try testing.expectEqual(assigned, resp.mutated);
        const record = try store.getWorkerJSON(testing.allocator, "wk-000001");
        defer if (record) |body| testing.allocator.free(body);
        try testing.expectEqual(assigned, record != null);
    }
}

test "actor lifecycle: schedule, 503 when full, sleep/wake, transitions" {
    var h = Harness.init();
    defer h.deinit();

    // No workers -> 503.
    var unscheduled = api.route(testing.allocator, &h.store, null, null, "POST", "/v1/actors", "{\"name\":\"x\"}", 1);
    defer freeResp(&unscheduled);
    try testing.expectEqualStrings("503 Service Unavailable", unscheduled.status);

    // Missing name -> 400.
    var bad = api.route(testing.allocator, &h.store, null, null, "POST", "/v1/actors", "{\"tenantId\":\"t\"}", 1);
    defer freeResp(&bad);
    try testing.expectEqualStrings("400 Bad Request", bad.status);

    // One worker, capacity 1.
    var w = api.route(testing.allocator, &h.store, null, null, "POST", "/v1/workers", "{\"capacity\":1}", 1);
    defer freeResp(&w);

    // Schedule -> 201 running with a worker assignment.
    var created = api.route(testing.allocator, &h.store, null, null, "POST", "/v1/actors", "{\"name\":\"agent\",\"tenantId\":\"acme\"}", 2);
    defer freeResp(&created);
    try testing.expectEqualStrings("201 Created", created.status);
    try testing.expect(created.mutated);
    try testing.expect(std.mem.indexOf(u8, created.body, "\"id\":\"ac-000001\"") != null);
    try testing.expect(std.mem.indexOf(u8, created.body, "\"workerId\":\"wk-000001\"") != null);
    try testing.expect(std.mem.indexOf(u8, created.body, "\"status\":\"running\"") != null);

    // Full -> second schedule -> 503.
    var full = api.route(testing.allocator, &h.store, null, null, "POST", "/v1/actors", "{\"name\":\"y\"}", 3);
    defer freeResp(&full);
    try testing.expectEqualStrings("503 Service Unavailable", full.status);

    // Sleep -> 200, sleeping + checkpointRef, slot released.
    var slept = api.route(testing.allocator, &h.store, null, null, "POST", "/v1/actors/ac-000001/sleep", "", 4);
    defer freeResp(&slept);
    try testing.expectEqualStrings("200 OK", slept.status);
    try testing.expect(slept.mutated);
    try testing.expect(std.mem.indexOf(u8, slept.body, "\"status\":\"sleeping\"") != null);
    try testing.expect(std.mem.indexOf(u8, slept.body, "/var/lib/k8e-sandbox/checkpoints/ac-000001.state") != null);

    // Sleep again -> 409.
    var slept_again = api.route(testing.allocator, &h.store, null, null, "POST", "/v1/actors/ac-000001/sleep", "", 5);
    defer freeResp(&slept_again);
    try testing.expectEqualStrings("409 Conflict", slept_again.status);

    // Fill the slot; wake -> 503 (no room).
    var other = api.route(testing.allocator, &h.store, null, null, "POST", "/v1/actors", "{\"name\":\"z\"}", 6);
    defer freeResp(&other);
    try testing.expectEqualStrings("201 Created", other.status);
    var wake_full = api.route(testing.allocator, &h.store, null, null, "POST", "/v1/actors/ac-000001/wake", "", 7);
    defer freeResp(&wake_full);
    try testing.expectEqualStrings("503 Service Unavailable", wake_full.status);

    // Free the slot; wake -> 200 running again.
    var remove = api.route(testing.allocator, &h.store, null, null, "DELETE", "/v1/actors/ac-000002", "", 0);
    defer freeResp(&remove);
    var woke = api.route(testing.allocator, &h.store, null, null, "POST", "/v1/actors/ac-000001/wake", "", 8);
    defer freeResp(&woke);
    try testing.expectEqualStrings("200 OK", woke.status);
    try testing.expect(std.mem.indexOf(u8, woke.body, "\"status\":\"running\"") != null);

    // Wake again -> 409.
    var woke_again = api.route(testing.allocator, &h.store, null, null, "POST", "/v1/actors/ac-000001/wake", "", 9);
    defer freeResp(&woke_again);
    try testing.expectEqualStrings("409 Conflict", woke_again.status);

    // GET by id; DELETE; GET -> 404.
    var got = api.route(testing.allocator, &h.store, null, null, "GET", "/v1/actors/ac-000001", "", 0);
    defer freeResp(&got);
    try testing.expectEqualStrings("200 OK", got.status);
    var deleted = api.route(testing.allocator, &h.store, null, null, "DELETE", "/v1/actors/ac-000001", "", 0);
    defer freeResp(&deleted);
    try testing.expectEqualStrings("200 OK", deleted.status);
    var gone = api.route(testing.allocator, &h.store, null, null, "GET", "/v1/actors/ac-000001", "", 0);
    defer freeResp(&gone);
    try testing.expectEqualStrings("404 Not Found", gone.status);
}

test "createActor keeps escaped JSON strings valid until scheduling copies them" {
    var h = Harness.init();
    defer h.deinit();

    var w = api.route(testing.allocator, &h.store, null, null, "POST", "/v1/workers", "{\"capacity\":1}", 1);
    defer freeResp(&w);
    try testing.expectEqualStrings("201 Created", w.status);

    // \u0061 decodes to 'a': the decoded strings are arena-owned by the
    // parse result and must stay alive until scheduleActor has duplicated
    // them (a block-scoped parse owner freed the arena first and the
    // stored fields were garbage).
    var created = api.route(testing.allocator, &h.store, null, null, "POST", "/v1/actors", "{\"name\":\"\\u0061gent\",\"tenantId\":\"\\u0061cme\"}", 2);
    defer freeResp(&created);
    try testing.expectEqualStrings("201 Created", created.status);
    try testing.expect(std.mem.indexOf(u8, created.body, "\"name\":\"agent\"") != null);
    try testing.expect(std.mem.indexOf(u8, created.body, "\"tenantId\":\"acme\"") != null);
}

test "sleep and wake answer 404 for an absent actor" {
    var h = Harness.init();
    defer h.deinit();

    var slept = api.route(testing.allocator, &h.store, null, null, "POST", "/v1/actors/ac-999999/sleep", "", 1);
    defer freeResp(&slept);
    try testing.expectEqualStrings("404 Not Found", slept.status);

    var woke = api.route(testing.allocator, &h.store, null, null, "POST", "/v1/actors/ac-999999/wake", "", 1);
    defer freeResp(&woke);
    try testing.expectEqualStrings("404 Not Found", woke.status);
}

test "worker and actor deletes stay put when the response allocation fails" {
    var h = Harness.init();
    defer h.deinit();
    var w = api.route(testing.allocator, &h.store, null, null, "POST", "/v1/workers", "{\"capacity\":2}", 1);
    defer freeResp(&w);
    try testing.expectEqualStrings("201 Created", w.status);
    var a = api.route(testing.allocator, &h.store, null, null, "POST", "/v1/actors", "{\"name\":\"x\"}", 2);
    defer freeResp(&a);
    try testing.expectEqualStrings("201 Created", a.status);

    // The response body is now rendered before either delete, so the
    // first allocation failure lands on the body and both records must
    // still be there with nothing to persist (mutated=false).
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    const allocator = failing.allocator();

    const del_worker = api.route(allocator, &h.store, null, null, "DELETE", "/v1/workers/wk-000001", "", 0);
    defer if (del_worker.owned) allocator.free(del_worker.body);
    try testing.expectEqualStrings("500 Internal Server Error", del_worker.status);
    try testing.expect(!del_worker.mutated);

    const del_actor = api.route(allocator, &h.store, null, null, "DELETE", "/v1/actors/ac-000001", "", 0);
    defer if (del_actor.owned) allocator.free(del_actor.body);
    try testing.expectEqualStrings("500 Internal Server Error", del_actor.status);
    try testing.expect(!del_actor.mutated);

    const worker = (try h.store.getWorkerJSON(testing.allocator, "wk-000001")).?;
    defer testing.allocator.free(worker);
    const actor = (try h.store.getActorJSON(testing.allocator, "ac-000001")).?;
    defer testing.allocator.free(actor);
}

test "sleep keeps the mutation trackable when rendering fails" {
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var h = Harness.init();
        defer h.deinit();
        var w = api.route(testing.allocator, &h.store, null, null, "POST", "/v1/workers", "{\"capacity\":1}", 1);
        defer freeResp(&w);
        var a = api.route(testing.allocator, &h.store, null, null, "POST", "/v1/actors", "{\"name\":\"x\"}", 2);
        defer freeResp(&a);

        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        const allocator = failing.allocator();
        var resp = api.route(allocator, &h.store, null, null, "POST", "/v1/actors/ac-000001/sleep", "", 3);
        defer if (resp.owned) testing.allocator.free(resp.body);
        defer resp.releaseRollback(allocator);

        const record = try h.store.getActorJSON(testing.allocator, "ac-000001");
        defer if (record) |data| testing.allocator.free(data);

        if (resp.status[0] == '2') {
            try testing.expect(resp.mutated);
            try testing.expect(std.mem.indexOf(u8, record.?, "\"status\":\"sleeping\"") != null);
            return;
        }
        try testing.expectEqualStrings("500 Internal Server Error", resp.status);
        if (resp.mutated) {
            // The sleep committed; the caller persists it despite the
            // 500 (rollback = .none keeps the in-memory transition).
            try testing.expect(std.mem.indexOf(u8, record.?, "\"status\":\"sleeping\"") != null);
        } else {
            // The transition itself never happened.
            try testing.expect(std.mem.indexOf(u8, record.?, "\"status\":\"running\"") != null);
        }
    }
}

test "POST /v1/images stages a tarball through the route" {
    const base = try fixtures.testBase(testing.allocator, "route-images");
    defer testing.allocator.free(base);

    // A tarball to stage (system tar, the production unpack shape).
    const tree = try std.fmt.allocPrint(testing.allocator, "{s}/tree", .{base});
    defer testing.allocator.free(tree);
    try fixtures.mkdirp(tree);
    const marker_file = try std.fmt.allocPrint(testing.allocator, "{s}/marker", .{tree});
    defer testing.allocator.free(marker_file);
    try fixtures.writeFile(marker_file, "staged\n");
    const tarball = try std.fmt.allocPrint(testing.allocator, "{s}/img.tar", .{base});
    defer testing.allocator.free(tarball);
    {
        var threaded = try fixtures.ioForTests(testing.allocator);
        defer threaded.deinit();
        const pack = std.process.run(testing.allocator, threaded.io(), .{
            .argv = &.{ "tar", "-cf", tarball, "-C", tree, "." },
        }) catch return error.UnpackFailed;
        defer {
            testing.allocator.free(pack.stdout);
            testing.allocator.free(pack.stderr);
        }
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, pack.term);
    }

    const body = try std.fmt.allocPrint(testing.allocator, "{{\"name\":\"default\",\"tarball\":\"{s}\"}}", .{tarball});
    defer testing.allocator.free(body);

    var threaded = try fixtures.ioForTests(testing.allocator);
    defer threaded.deinit();
    var st = try images.Stager.init(testing.allocator, threaded.io(), "/tmp/k8e-route-images", "tar", 30_000_000_000);
    defer st.deinit();
    const resp = api.route(testing.allocator, store_holder.get(), null, &st, "POST", "/v1/images", body, 0);
    defer if (resp.owned) testing.allocator.free(resp.body);
    try std.testing.expect(std.mem.eql(u8, resp.status, "201 Created"));
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"staged\":true") != null);

    // The staged rootfs carries the tarball's file.
    const image = try st.imagePath("default");
    defer testing.allocator.free(image);
    const marker = try std.fmt.allocPrint(testing.allocator, "{s}/marker", .{image});
    defer testing.allocator.free(marker);
    const content = try fixtures.readFile(testing.allocator, marker, 64);
    defer testing.allocator.free(content);
    try std.testing.expectEqualStrings("staged\n", content);
}

test "POST /v1/images validates the body" {
    var threaded = try fixtures.ioForTests(testing.allocator);
    defer threaded.deinit();
    var st = try images.Stager.init(testing.allocator, threaded.io(), "/tmp/k8e-route-images-bad", "tar", 30_000_000_000);
    defer st.deinit();

    const resp = api.route(testing.allocator, store_holder.get(), null, &st, "POST", "/v1/images", "{oops", 0);
    defer if (resp.owned) testing.allocator.free(resp.body);
    try std.testing.expect(std.mem.eql(u8, resp.status, "400 Bad Request"));

    const resp2 = api.route(testing.allocator, store_holder.get(), null, &st, "POST", "/v1/images", "{\"name\":\"x\"}", 0);
    defer if (resp2.owned) testing.allocator.free(resp2.body);
    try std.testing.expect(std.mem.eql(u8, resp2.status, "400 Bad Request"));

    const resp3 = api.route(testing.allocator, store_holder.get(), null, &st, "POST", "/v1/images", "{\"name\":\"../escape\",\"tarball\":\"/tmp/x\"}", 0);
    defer if (resp3.owned) testing.allocator.free(resp3.body);
    try std.testing.expect(std.mem.eql(u8, resp3.status, "400 Bad Request"));
}

test "POST /v1/images rejects a browser Origin but not non-browser callers" {
    var threaded = try fixtures.ioForTests(testing.allocator);
    defer threaded.deinit();
    var st = try images.Stager.init(testing.allocator, threaded.io(), "/tmp/k8e-route-images-origin", "tar", 30_000_000_000);
    defer st.deinit();
    const body = "{\"name\":\"x\",\"tarball\":\"/tmp/x\"}";

    // Any present Origin means a browser drove this write: refused
    // before the stager is consulted (503/400 would otherwise apply).
    var resp = api.routeWithOrigin(testing.allocator, store_holder.get(), null, &st, "POST", "/v1/images", body, true, 0);
    defer freeResp(&resp);
    try testing.expectEqualStrings("403 Forbidden", resp.status);

    // No Origin (curl/control plane): preserved — here it reaches the
    // stager and answers 400 for the missing tarball.
    var no_origin = api.routeWithOrigin(testing.allocator, store_holder.get(), null, &st, "POST", "/v1/images", body, false, 0);
    defer freeResp(&no_origin);
    try testing.expectEqualStrings("400 Bad Request", no_origin.status);
}

test "POST /v1/images without a stager answers 503" {
    const resp = api.route(testing.allocator, store_holder.get(), null, null, "POST", "/v1/images", "{\"name\":\"x\",\"tarball\":\"/tmp/x\"}", 0);
    defer if (resp.owned) testing.allocator.free(resp.body);
    try std.testing.expect(std.mem.eql(u8, resp.status, "503 Service Unavailable"));
}

/// One shared empty store for the route-level tests that do not touch
/// Actor state (image staging answers from the stager, not the store).
var store_holder = struct {
    store: ?state.Store = null,
    fn get(self: *@This()) *state.Store {
        if (self.store == null) self.store = state.Store.init(std.testing.allocator);
        return &self.store.?;
    }
    fn deinit(self: *@This()) void {
        if (self.store) |*s| s.deinit();
        self.store = null;
    }
}{};
test {
    defer store_holder.deinit();
}

test "POST /v1/warm-pool/claim binds a warm Actor" {
    const base = try fixtures.testBase(testing.allocator, "route-claim");
    defer testing.allocator.free(base);
    var fake = try fixtures.Fake.create(testing.allocator, base);
    defer fake.deinit();
    var threaded = try fixtures.ioForTests(testing.allocator);
    defer threaded.deinit();
    var rt = try runtime.Runtime.init(testing.allocator, threaded.io(), base, fake.script, 10_000_000_000);
    defer rt.deinit();
    var store = state.Store.init(testing.allocator);
    defer store.deinit();
    const wid = try store.createWorker(4, 0);
    testing.allocator.free(wid);

    // Warm the pool through the runtime (two running Actors).
    const cfg = warm_pool.Config{ .size = 2 };
    _ = try warm_pool.ensure(testing.allocator, &store, rt.backend(), cfg, 100);

    const resp = api.route(testing.allocator, &store, null, null, "POST", "/v1/warm-pool/claim", "{\"tenantId\":\"tenant-a\",\"name\":\"agent-a\",\"image\":\"\"}", 200);
    defer if (resp.owned) testing.allocator.free(resp.body);
    try std.testing.expect(std.mem.eql(u8, resp.status, "200 OK"));
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "tenant-a") != null);
    // The claim mutated the store (the Actor's tenant/name changed).
    try std.testing.expect(resp.mutated);
}

test "POST /v1/warm-pool/claim on an empty pool answers 409" {
    var store = state.Store.init(testing.allocator);
    defer store.deinit();
    const resp = api.route(testing.allocator, &store, null, null, "POST", "/v1/warm-pool/claim", "{\"tenantId\":\"t\",\"name\":\"n\",\"image\":\"\"}", 0);
    defer if (resp.owned) testing.allocator.free(resp.body);
    try std.testing.expect(std.mem.eql(u8, resp.status, "409 Conflict"));
}

test "POST /v1/warm-pool/reconcile tops up and reports" {
    const base = try fixtures.testBase(testing.allocator, "route-poolreconcile");
    defer testing.allocator.free(base);
    var fake = try fixtures.Fake.create(testing.allocator, base);
    defer fake.deinit();
    var threaded = try fixtures.ioForTests(testing.allocator);
    defer threaded.deinit();
    var rt = try runtime.Runtime.init(testing.allocator, threaded.io(), base, fake.script, 10_000_000_000);
    defer rt.deinit();
    var store = state.Store.init(testing.allocator);
    defer store.deinit();
    const wid = try store.createWorker(4, 0);
    testing.allocator.free(wid);

    // Default size is 1: the pass starts one warm Actor.
    const resp = api.route(testing.allocator, &store, rt.backend(), null, "POST", "/v1/warm-pool/reconcile", "", 100);
    defer if (resp.owned) testing.allocator.free(resp.body);
    try std.testing.expect(std.mem.eql(u8, resp.status, "200 OK"));
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"started\":1") != null);
    try std.testing.expect(resp.mutated);

    // A second pass is a no-op (the pool is at size).
    const resp2 = api.route(testing.allocator, &store, rt.backend(), null, "POST", "/v1/warm-pool/reconcile", "", 200);
    defer if (resp2.owned) testing.allocator.free(resp2.body);
    try std.testing.expect(std.mem.indexOf(u8, resp2.body, "\"started\":0") != null);
}

test "POST /v1/actors rejects warm-pool reserved names" {
    var store = state.Store.init(testing.allocator);
    defer store.deinit();
    const wid = try store.createWorker(4, 0);
    testing.allocator.free(wid);

    const resp = api.route(testing.allocator, &store, null, null, "POST", "/v1/actors", "{\"tenantId\":\"\",\"name\":\"warm:evil\"}", 0);
    defer if (resp.owned) testing.allocator.free(resp.body);
    try std.testing.expect(std.mem.eql(u8, resp.status, "400 Bad Request"));
    const rows = try store.actorStatuses(testing.allocator);
    defer state.Store.freeActorStatuses(testing.allocator, rows);
    try std.testing.expectEqual(@as(usize, 0), rows.len);
}
