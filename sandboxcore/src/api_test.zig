const std = @import("std");
const testing = std.testing;
const api = @import("api.zig");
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
    resp.releaseRollback(testing.allocator);
}

test "healthz reports ok and version" {
    var h = Harness.init();
    defer h.deinit();

    var resp = api.route(testing.allocator, &h.store, "GET", "/healthz", "", 0);
    defer freeResp(&resp);
    try testing.expectEqualStrings("200 OK", resp.status);
    try testing.expectEqualStrings("{\"status\":\"ok\",\"service\":\"k8e-sandbox-core\",\"version\":\"0.0.0-skeleton\"}", resp.body);
}

test "create, get, list, delete lifecycle" {
    var h = Harness.init();
    defer h.deinit();

    // Missing name -> 400.
    var bad = api.route(testing.allocator, &h.store, "POST", "/v1/sandboxes", "{\"tenantId\":\"t\"}", 1);
    defer freeResp(&bad);
    try testing.expectEqualStrings("400 Bad Request", bad.status);

    // Invalid JSON -> 400.
    var junk = api.route(testing.allocator, &h.store, "POST", "/v1/sandboxes", "{oops", 1);
    defer freeResp(&junk);
    try testing.expectEqualStrings("400 Bad Request", junk.status);

    // Create -> 201 + mutation flag.
    var created = api.route(testing.allocator, &h.store, "POST", "/v1/sandboxes", "{\"name\":\"dev\",\"tenantId\":\"acme\"}", 42);
    defer freeResp(&created);
    try testing.expectEqualStrings("201 Created", created.status);
    try testing.expect(created.mutated);
    try testing.expect(std.mem.indexOf(u8, created.body, "\"id\":\"sb-000001\"") != null);
    try testing.expect(std.mem.indexOf(u8, created.body, "\"createdAt\":42") != null);

    // List contains it.
    var list = api.route(testing.allocator, &h.store, "GET", "/v1/sandboxes", "", 0);
    defer freeResp(&list);
    try testing.expectEqualStrings("200 OK", list.status);
    try testing.expect(std.mem.indexOf(u8, list.body, "\"name\":\"dev\"") != null);

    // Get by id.
    var got = api.route(testing.allocator, &h.store, "GET", "/v1/sandboxes/sb-000001", "", 0);
    defer freeResp(&got);
    try testing.expectEqualStrings("200 OK", got.status);

    // Unknown id -> 404.
    var missing = api.route(testing.allocator, &h.store, "GET", "/v1/sandboxes/sb-999999", "", 0);
    defer freeResp(&missing);
    try testing.expectEqualStrings("404 Not Found", missing.status);

    // Delete -> 200 + mutation flag; second delete -> 404.
    var deleted = api.route(testing.allocator, &h.store, "DELETE", "/v1/sandboxes/sb-000001", "", 0);
    defer freeResp(&deleted);
    try testing.expectEqualStrings("200 OK", deleted.status);
    try testing.expect(deleted.mutated);

    var deleted_again = api.route(testing.allocator, &h.store, "DELETE", "/v1/sandboxes/sb-000001", "", 0);
    defer freeResp(&deleted_again);
    try testing.expectEqualStrings("404 Not Found", deleted_again.status);
}

test "mutating responses carry a releasable rollback payload" {
    var h = Harness.init();
    defer h.deinit();

    // Create: the rollback payload owns the id copy; releasing it must
    // not leak (testing.allocator fails the test on any leak).
    var created = api.route(testing.allocator, &h.store, "POST", "/v1/sandboxes", "{\"name\":\"rb\"}", 1);
    defer freeResp(&created);
    try testing.expect(created.mutated);
    switch (created.rollback) {
        .created_id => |id| try testing.expectEqualStrings("sb-000001", id),
        else => return error.TestUnexpectedResult,
    }
    created.releaseRollback(testing.allocator);

    // Delete: the rollback payload owns a deep copy of the deleted record.
    var deleted = api.route(testing.allocator, &h.store, "DELETE", "/v1/sandboxes/sb-000001", "", 0);
    defer freeResp(&deleted);
    try testing.expect(deleted.mutated);
    switch (deleted.rollback) {
        .deleted_record => |rec| try testing.expectEqualStrings("sb-000001", rec.id),
        else => return error.TestUnexpectedResult,
    }
    deleted.releaseRollback(testing.allocator);

    // Non-mutating responses carry no payload.
    var list = api.route(testing.allocator, &h.store, "GET", "/v1/sandboxes", "", 0);
    defer freeResp(&list);
    try testing.expect(list.rollback == .none);
}

test "fleet index renders html" {
    var h = Harness.init();
    defer h.deinit();

    var created = api.route(testing.allocator, &h.store, "POST", "/v1/sandboxes", "{\"name\":\"web\"}", 1);
    defer freeResp(&created);

    var index = api.route(testing.allocator, &h.store, "GET", "/", "", 0);
    defer freeResp(&index);
    try testing.expectEqualStrings("200 OK", index.status);
    try testing.expectEqualStrings("text/html; charset=utf-8", index.content_type);
    try testing.expect(std.mem.indexOf(u8, index.body, "sb-000001") != null);
}

test "workbench proxy seam returns 501" {
    var h = Harness.init();
    defer h.deinit();

    var resp = api.route(testing.allocator, &h.store, "GET", "/w/sb-000001/", "", 0);
    defer freeResp(&resp);
    try testing.expectEqualStrings("501 Not Implemented", resp.status);
    try testing.expect(std.mem.indexOf(u8, resp.body, "Spike B") != null);
}

test "routing rejects unknown paths and wrong methods" {
    var h = Harness.init();
    defer h.deinit();

    var unknown = api.route(testing.allocator, &h.store, "GET", "/nope", "", 0);
    defer freeResp(&unknown);
    try testing.expectEqualStrings("404 Not Found", unknown.status);

    var wrong = api.route(testing.allocator, &h.store, "PUT", "/v1/sandboxes", "", 0);
    defer freeResp(&wrong);
    try testing.expectEqualStrings("405 Method Not Allowed", wrong.status);

    var trailing = api.route(testing.allocator, &h.store, "GET", "/v1/sandboxes/", "", 0);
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
    const resp = api.route(failing.allocator(), &h.store, "DELETE", "/v1/sandboxes/sb-000001", "", 0);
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

        var resp = api.route(allocator, &h.store, "POST", "/v1/sandboxes", "{\"name\":\"dev\"}", 0);
        defer if (resp.owned) allocator.free(resp.body);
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
