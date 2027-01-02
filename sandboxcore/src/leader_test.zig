//! Tests for leader.zig (pure decision + RFC3339 + lease JSON) and
//! leader_election.zig (the Lease roundtrip I/O layer), using a canned
//! Transport (the kube.zig test pattern).

const std = @import("std");
const leader = @import("leader.zig");
const kube = @import("kube.zig");
const leader_election = @import("leader_election.zig");

const allocator = std.testing.allocator;

const FakeTransport = struct {
    allocator: std.mem.Allocator,
    calls: std.ArrayList([]u8),
    responses: std.StringHashMap(kube.RoundtripResult),

    fn init(a: std.mem.Allocator) FakeTransport {
        return .{
            .allocator = a,
            .calls = std.ArrayList([]u8).initCapacity(a, 0) catch unreachable,
            .responses = std.StringHashMap(kube.RoundtripResult).init(a),
        };
    }

    fn deinit(self: *FakeTransport) void {
        for (self.calls.items) |c| self.allocator.free(c);
        self.calls.deinit(self.allocator);
        var it = self.responses.iterator();
        while (it.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            self.allocator.free(e.value_ptr.*.body);
        }
        self.responses.deinit();
    }

    fn canned(self: *FakeTransport, method: []const u8, path: []const u8, status: u16, body: []const u8) !void {
        const key = try std.fmt.allocPrint(self.allocator, "{s} {s}", .{ method, path });
        try self.responses.put(key, .{ .status = status, .body = try self.allocator.dupe(u8, body) });
    }

    fn roundtripFn(ctx: *anyopaque, a: std.mem.Allocator, method: []const u8, path: []const u8, body: ?[]const u8, deadline_ns: ?u64) anyerror!kube.RoundtripResult {
        _ = deadline_ns;
        const self: *FakeTransport = @ptrCast(@alignCast(ctx));
        const call = if (body) |b|
            try std.fmt.allocPrint(a, "{s} {s} {s}", .{ method, path, b })
        else
            try std.fmt.allocPrint(a, "{s} {s}", .{ method, path });
        try self.calls.append(a, call);
        var key_buf: [512]u8 = undefined;
        const key = try std.fmt.bufPrint(&key_buf, "{s} {s}", .{ method, path });
        const r = self.responses.get(key) orelse return .{ .status = 404, .body = try a.dupe(u8, "{}") };
        return .{ .status = r.status, .body = try a.dupe(u8, r.body) };
    }

    fn transport(self: *FakeTransport) kube.Transport {
        return .{ .ctx = self, .roundtripFn = roundtripFn };
    }
};

const lease_path = "/apis/coordination.k8s.io/v1/namespaces/sandbox-matrix/leases/k8e-sandbox-controller";
const leases_path = "/apis/coordination.k8s.io/v1/namespaces/sandbox-matrix/leases";

fn clientFor(fake: *FakeTransport) kube.Client {
    const cfg: kube.Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    return kube.Client.init(allocator, fake.transport(), cfg, "img");
}

test "decide: acquire when absent or expired, renew own, wait on a fresh foreign lease" {
    const now: i64 = 1_700_000_000;
    try std.testing.expectEqual(leader.Decision.acquire, leader.decide(now, null, "me"));
    // Own lease: renew.
    try std.testing.expectEqual(leader.Decision.renew, leader.decide(now, .{ .holder = "me", .renew_unix = now - 1, .duration_secs = 15 }, "me"));
    // Foreign fresh lease: wait.
    try std.testing.expectEqual(leader.Decision.wait, leader.decide(now, .{ .holder = "other", .renew_unix = now - 5, .duration_secs = 15 }, "me"));
    // Foreign expired lease (renew + duration <= now): acquire.
    try std.testing.expectEqual(leader.Decision.acquire, leader.decide(now, .{ .holder = "other", .renew_unix = now - 15, .duration_secs = 15 }, "me"));
    try std.testing.expectEqual(leader.Decision.acquire, leader.decide(now, .{ .holder = "other", .renew_unix = now - 100, .duration_secs = 15 }, "me"));
    // Empty holder (released lease): acquire.
    try std.testing.expectEqual(leader.Decision.acquire, leader.decide(now, .{ .holder = "", .renew_unix = now, .duration_secs = 15 }, "me"));
}

test "decideWithSkew tolerates clock skew and refuses zero-duration leases" {
    const now: i64 = 1_700_000_000;
    // Foreign lease expired by its own duration but within the skew
    // margin (one full duration): still wait.
    try std.testing.expectEqual(leader.Decision.wait, leader.decideWithSkew(now, .{ .holder = "other", .renew_unix = now - 15, .duration_secs = 15 }, "me", 15));
    // Expired by duration + skew: acquire.
    try std.testing.expectEqual(leader.Decision.acquire, leader.decideWithSkew(now, .{ .holder = "other", .renew_unix = now - 30, .duration_secs = 15 }, "me", 15));
    // Own lease always renews regardless of skew.
    try std.testing.expectEqual(leader.Decision.renew, leader.decideWithSkew(now, .{ .holder = "me", .renew_unix = now - 1000, .duration_secs = 15 }, "me", 15));
    // A foreign lease with no duration is malformed: wait, never acquire.
    try std.testing.expectEqual(leader.Decision.wait, leader.decideWithSkew(now, .{ .holder = "other", .renew_unix = 0, .duration_secs = 0 }, "me", 15));
}

test "rfc3339 parse and format round-trip" {
    try std.testing.expectEqual(@as(?i64, 0), leader.parseRfc3339("1970-01-01T00:00:00Z"));
    try std.testing.expectEqual(@as(?i64, 1_700_000_000), leader.parseRfc3339("2023-11-14T22:13:20Z"));
    try std.testing.expectEqual(@as(?i64, null), leader.parseRfc3339("2023-11-14T22:13:20.123Z"));
    try std.testing.expectEqual(@as(?i64, null), leader.parseRfc3339("not a time"));
    try std.testing.expectEqual(@as(?i64, null), leader.parseRfc3339("2023-13-01T00:00:00Z"));

    var buf: [20]u8 = undefined;
    try std.testing.expectEqualStrings("2023-11-14T22:13:20Z", leader.formatRfc3339(&buf, 1_700_000_000));
    try std.testing.expectEqualStrings("1970-01-01T00:00:00Z", leader.formatRfc3339(&buf, 0));
    // Round-trip a few values.
    for ([_]i64{ 1, 86400, 1_700_000_000, 1_800_000_000 }) |v| {
        const s = leader.formatRfc3339(&buf, v);
        try std.testing.expectEqual(@as(?i64, v), leader.parseRfc3339(s));
    }
}

test "parseLeaseOwned reads holder, renewTime, duration, resourceVersion" {
    const body =
        \\{"metadata":{"name":"k8e-sandbox-controller","resourceVersion":"42"},"spec":{"holderIdentity":"pod-a","leaseDurationSeconds":15,"renewTime":"2023-11-14T22:13:20Z"}}
    ;
    const rec = try leader.parseLeaseOwned(allocator, body);
    defer leader.freeLeaseRecord(allocator, rec);
    try std.testing.expectEqualStrings("pod-a", rec.holder);
    try std.testing.expectEqual(@as(u32, 15), rec.duration_secs);
    try std.testing.expectEqual(@as(i64, 1_700_000_000), rec.renew_unix);
    try std.testing.expectEqualStrings("42", rec.resource_version);

    // Fail-closed: a lease missing renewTime or duration, or with an
    // unparseable renewTime, is malformed — never treated as expired.
    try std.testing.expectError(error.LeaseMalformed, leader.parseLeaseOwned(allocator, "{\"spec\":{\"holderIdentity\":\"pod-b\",\"leaseDurationSeconds\":15}}"));
    try std.testing.expectError(error.LeaseMalformed, leader.parseLeaseOwned(allocator, "{\"spec\":{\"holderIdentity\":\"pod-b\",\"renewTime\":\"2023-11-14T22:13:20Z\"}}"));
    try std.testing.expectError(error.LeaseMalformed, leader.parseLeaseOwned(allocator, "{\"spec\":{\"holderIdentity\":\"pod-b\",\"leaseDurationSeconds\":0,\"renewTime\":\"2023-11-14T22:13:20Z\"}}"));
    try std.testing.expectError(error.LeaseMalformed, leader.parseLeaseOwned(allocator, "{\"spec\":{\"holderIdentity\":\"pod-b\",\"leaseDurationSeconds\":15,\"renewTime\":\"bogus\"}}"));
    try std.testing.expectError(error.LeaseMalformed, leader.parseLeaseOwned(allocator, "not json"));
}

test "leaseBody shapes the create/update body with resourceVersion only when given" {
    const create = try kube.leaseBody(allocator, "k8e-sandbox-controller", "pod-a", 15, 1_700_000_000, "");
    defer allocator.free(create);
    try std.testing.expect(std.mem.indexOf(u8, create, "\"kind\":\"Lease\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, create, "\"holderIdentity\":\"pod-a\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, create, "\"leaseDurationSeconds\":15") != null);
    try std.testing.expect(std.mem.indexOf(u8, create, "\"renewTime\":\"2023-11-14T22:13:20Z\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, create, "resourceVersion") == null);

    const update = try kube.leaseBody(allocator, "k8e-sandbox-controller", "pod-a", 15, 1_700_000_000, "42");
    defer allocator.free(update);
    try std.testing.expect(std.mem.indexOf(u8, update, "\"resourceVersion\":\"42\"") != null);
}

test "Elector: creates a lease when absent (201 = leader)" {
    var fake = FakeTransport.init(allocator);
    defer fake.deinit();
    try fake.canned("GET", lease_path, 404, "{\"kind\":\"Status\",\"reason\":\"NotFound\"}");
    try fake.canned("POST", leases_path, 201, "{\"kind\":\"Lease\"}");

    var e = leader_election.Elector.init(allocator, clientFor(&fake), "pod-a", "k8e-sandbox-controller");
    try std.testing.expect(try e.step(1_700_000_000, null));
    try std.testing.expect(e.is_leader);
    // POST body carries the identity and the renewTime.
    const post = fake.calls.items[1];
    try std.testing.expect(std.mem.startsWith(u8, post, "POST "));
    try std.testing.expect(std.mem.indexOf(u8, post, "\"holderIdentity\":\"pod-a\"") != null);
}

test "Elector: renews its own lease (PUT 200 = leader), loses on 409" {
    var fake = FakeTransport.init(allocator);
    defer fake.deinit();
    const own = "{\"metadata\":{\"resourceVersion\":\"7\"},\"spec\":{\"holderIdentity\":\"pod-a\",\"leaseDurationSeconds\":15,\"renewTime\":\"2023-11-14T22:13:10Z\"}}";
    try fake.canned("GET", lease_path, 200, own);
    try fake.canned("PUT", lease_path, 200, "{\"kind\":\"Lease\"}");
    var e = leader_election.Elector.init(allocator, clientFor(&fake), "pod-a", "k8e-sandbox-controller");
    try std.testing.expect(try e.step(1_700_000_000, null));
    const put = fake.calls.items[1];
    try std.testing.expect(std.mem.startsWith(u8, put, "PUT "));
    try std.testing.expect(std.mem.indexOf(u8, put, "\"resourceVersion\":\"7\"") != null);

    // A 409 conflict (another replica updated first) is not leadership.
    var fake2 = FakeTransport.init(allocator);
    defer fake2.deinit();
    try fake2.canned("GET", lease_path, 200, own);
    try fake2.canned("PUT", lease_path, 409, "{\"kind\":\"Status\",\"reason\":\"Conflict\"}");
    var e2 = leader_election.Elector.init(allocator, clientFor(&fake2), "pod-a", "k8e-sandbox-controller");
    try std.testing.expect(!try e2.step(1_700_000_000, null));
    try std.testing.expect(!e2.is_leader);
}

test "Elector: waits on a fresh foreign lease without writing" {
    var fake = FakeTransport.init(allocator);
    defer fake.deinit();
    // Foreign holder renewed 2s ago, duration 15s → still fresh.
    const foreign = "{\"metadata\":{\"resourceVersion\":\"9\"},\"spec\":{\"holderIdentity\":\"pod-b\",\"leaseDurationSeconds\":15,\"renewTime\":\"2023-11-14T22:13:18Z\"}}";
    try fake.canned("GET", lease_path, 200, foreign);
    var e = leader_election.Elector.init(allocator, clientFor(&fake), "pod-a", "k8e-sandbox-controller");
    try std.testing.expect(!try e.step(1_700_000_000, null));
    // Only the GET happened: a follower never writes the lease.
    try std.testing.expectEqual(@as(usize, 1), fake.calls.items.len);
}

test "Elector: takes over an expired foreign lease" {
    var fake = FakeTransport.init(allocator);
    defer fake.deinit();
    // Foreign holder renewed 100s ago, duration 15s → expired.
    const expired = "{\"metadata\":{\"resourceVersion\":\"9\"},\"spec\":{\"holderIdentity\":\"pod-b\",\"leaseDurationSeconds\":15,\"renewTime\":\"2023-11-14T22:11:40Z\"}}";
    try fake.canned("GET", lease_path, 200, expired);
    try fake.canned("PUT", lease_path, 200, "{\"kind\":\"Lease\"}");
    var e = leader_election.Elector.init(allocator, clientFor(&fake), "pod-a", "k8e-sandbox-controller");
    try std.testing.expect(try e.step(1_700_000_000, null));
    const put = fake.calls.items[1];
    try std.testing.expect(std.mem.indexOf(u8, put, "\"holderIdentity\":\"pod-a\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, put, "\"resourceVersion\":\"9\"") != null);
}

test "Elector: API errors and malformed leases are not leadership (fail-closed)" {
    // GET 500 → not leader, no write.
    var fake = FakeTransport.init(allocator);
    defer fake.deinit();
    try fake.canned("GET", lease_path, 500, "{}");
    var e = leader_election.Elector.init(allocator, clientFor(&fake), "pod-a", "k8e-sandbox-controller");
    try std.testing.expect(!try e.step(1_700_000_000, null));
    try std.testing.expectEqual(@as(usize, 1), fake.calls.items.len);

    // Malformed lease JSON → not leader, no write.
    var fake2 = FakeTransport.init(allocator);
    defer fake2.deinit();
    try fake2.canned("GET", lease_path, 200, "not json");
    var e2 = leader_election.Elector.init(allocator, clientFor(&fake2), "pod-a", "k8e-sandbox-controller");
    try std.testing.expect(!try e2.step(1_700_000_000, null));
    try std.testing.expectEqual(@as(usize, 1), fake2.calls.items.len);

    // Create 409 (another replica created first) → not leader.
    var fake3 = FakeTransport.init(allocator);
    defer fake3.deinit();
    try fake3.canned("GET", lease_path, 404, "{}");
    try fake3.canned("POST", leases_path, 409, "{}");
    var e3 = leader_election.Elector.init(allocator, clientFor(&fake3), "pod-a", "k8e-sandbox-controller");
    try std.testing.expect(!try e3.step(1_700_000_000, null));
}
