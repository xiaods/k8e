//! Cluster-mode Worker backend (KIP-35 D4): the same Actor lifecycle
//! the standalone Worker drives through runsc, driven through the
//! Kubernetes API instead. One seam, two backends:
//!
//!   standalone: runsc subprocess per operation (runtime.zig)
//!   cluster:    k8s Pod per Actor, exec through sandboxd's HTTP surface
//!
//! Design decisions (alpha):
//!   - exec goes to sandboxd's /exec on the Pod IP — NOT the k8s exec
//!     subresource. The sandboxd HTTP surface (:2024) already exists in
//!     every sandbox (Spike B), and std's HTTP client keeps us off the
//!     SPDY/WebSocket protocols the subresource demands.
//!   - sleep/wake (runsc checkpoint/restore) are gVisor host features
//!     the cluster path does not expose in alpha; cluster Actors get
//!     delete + recreate instead.
//!   - Pod readiness is a getPod poll until phase Running (or the wait
//!     budget expires); the poll interval is injected so tests run
//!     instantly.

const std = @import("std");
const kube = @import("kube.zig");

pub const ClusterRuntime = struct {
    allocator: std.mem.Allocator,
    client: kube.Client,
    /// How long schedule() polls for Running before giving up.
    wait_timeout_ns: u64,
    /// Poll interval between getPod calls (injected: tests use 0).
    poll_ns: u64 = 1_000_000_000,
    /// Transport for sandboxd HTTP calls (exec), addressed per-Pod.
    exec_transport: kube.Transport,

    pub fn init(
        allocator: std.mem.Allocator,
        transport: kube.Transport,
        exec_transport: kube.Transport,
        cfg: kube.Config,
        image: []const u8,
        wait_timeout_ns: u64,
    ) ClusterRuntime {
        return .{
            .allocator = allocator,
            .client = kube.Client.init(allocator, transport, cfg, image),
            .wait_timeout_ns = wait_timeout_ns,
            .exec_transport = exec_transport,
        };
    }

    pub fn deinit(self: *ClusterRuntime) void {
        _ = self;
    }

    /// Creates the sandbox Pod and waits for it to become Running.
    /// Returns the Pod IP (sandboxd's address). A Pod that stays
    /// non-Running past the budget is an error — the Pod is NOT deleted
    /// (the caller decides: retry or reconcile).
    pub fn schedule(self: *ClusterRuntime, id: []const u8) ![]u8 {
        const res = try self.client.createPod(.{
            .name = id,
            .image = self.client.image,
        });
        defer self.allocator.free(res.body);
        switch (res.status) {
            201, 409 => {}, // created or already exists (reclaim path)
            else => return error.PodCreateFailed,
        }
        return self.waitForRunning(id);
    }

    /// Polls getPod until phase Running; returns the Pod IP.
    fn waitForRunning(self: *ClusterRuntime, id: []const u8) ![]u8 {
        var waited: u64 = 0;
        while (true) {
            const res = try self.client.getPod(id);
            defer self.allocator.free(res.body);
            if (res.status == 200) {
                const st = try kube.parsePodStatus(self.allocator, res.body);
                defer self.allocator.free(st.phase);
                defer self.allocator.free(st.pod_ip);
                if (std.mem.eql(u8, st.phase, "Running") and st.pod_ip.len > 0) {
                    return try self.allocator.dupe(u8, st.pod_ip);
                }
                if (std.mem.eql(u8, st.phase, "Failed") or std.mem.eql(u8, st.phase, "Succeeded")) {
                    return error.PodTerminalPhase;
                }
            }
            if (waited >= self.wait_timeout_ns) return error.PodNotRunning;
            sleepNs(self.poll_ns);
            waited += if (self.poll_ns == 0) self.wait_timeout_ns else self.poll_ns;
            if (self.poll_ns == 0) waited = self.wait_timeout_ns; // test mode: one retry
        }
    }

    /// One exec through sandboxd's HTTP surface. `pod_ip` comes from
    /// schedule(); a Pod that restarted has a new IP — callers re-resolve
    /// via getPod when exec fails with connection errors.
    pub const ExecResult = struct {
        stdout: []u8,
        stderr: []u8,
        exit_code: i32,
    };

    pub fn exec(self: *ClusterRuntime, pod_ip: []const u8, command: []const u8, timeout_secs: u32) !ExecResult {
        const body = try std.fmt.allocPrint(
            self.allocator,
            "{{\"command\":\"{s}\",\"timeout\":{d},\"workdir\":\"/workspace\"}}",
            .{ command, timeout_secs },
        );
        defer self.allocator.free(body);
        const path = try std.fmt.allocPrint(self.allocator, "http://{s}:2024/exec", .{pod_ip});
        defer self.allocator.free(path);

        // exec_transport.roundtrip's path is appended to the server URL;
        // for the plain-HTTP sandboxd call the "server" IS the pod URL,
        // so the path here is just the query-less suffix the transport
        // expects — the full URL rides as the path when the transport's
        // server is empty (the ExecTransport contract).
        const res = try self.exec_transport.roundtrip(self.allocator, "POST", path, body);
        defer self.allocator.free(res.body);
        if (res.status != 200) return error.ExecFailed;
        return parseExecResult(self.allocator, res.body);
    }

    /// Deletes the sandbox Pod (graceful; the API server's default
    /// grace period applies).
    pub fn delete(self: *ClusterRuntime, id: []const u8) !void {
        const res = try self.client.deletePod(id);
        defer self.allocator.free(res.body);
        switch (res.status) {
            200, 404 => {}, // deleted or already gone
            else => return error.PodDeleteFailed,
        }
    }

    /// The Pod's phase, or an empty string when the Pod is gone (404).
    /// Caller frees.
    pub fn phase(self: *ClusterRuntime, id: []const u8) ![]const u8 {
        const res = try self.client.getPod(id);
        defer self.allocator.free(res.body);
        if (res.status == 404) return try self.allocator.dupe(u8, "");
        if (res.status != 200) return error.PodStatusFailed;
        const st = try kube.parsePodStatus(self.allocator, res.body);
        self.allocator.free(st.pod_ip);
        return st.phase;
    }

    pub fn isRunning(self: *ClusterRuntime, id: []const u8) !bool {
        const p = try self.phase(id);
        defer self.allocator.free(p);
        return std.mem.eql(u8, p, "Running");
    }
};

/// Parses sandboxd's /exec response:
/// {"stdout":"...","stderr":"...","exit_code":N,"duration_ms":N,"truncated":bool}
pub fn parseExecResult(allocator: std.mem.Allocator, body: []const u8) !ClusterRuntime.ExecResult {
    const Parsed = struct {
        stdout: ?[]const u8 = null,
        stderr: ?[]const u8 = null,
        exit_code: ?i32 = null,
    };
    const parsed = std.json.parseFromSlice(Parsed, allocator, body, .{ .ignore_unknown_fields = true }) catch
        return error.ExecResponseUnparseable;
    defer parsed.deinit();
    return .{
        .stdout = try allocator.dupe(u8, parsed.value.stdout orelse ""),
        .stderr = try allocator.dupe(u8, parsed.value.stderr orelse ""),
        .exit_code = parsed.value.exit_code orelse -1,
    };
}

/// libc nanosleep — the only sleep that compiles on both the macOS test
/// host and the Linux musl targets (std.Thread.sleep is gone in 0.16+,
/// std.os.linux.nanosleep does not compile on Darwin). The extern
/// layout matches both platforms' timespec (two c_longs).
const CTimespec = extern struct { sec: c_long, nsec: c_long };

fn sleepNs(ns: u64) void {
    if (ns == 0) return;
    var ts = CTimespec{
        .sec = @intCast(ns / 1_000_000_000),
        .nsec = @intCast(ns % 1_000_000_000),
    };
    _ = std.c.nanosleep(@ptrCast(&ts), null);
}

// ── tests ─────────────────────────────────────────────────────────────────

const testing = std.testing;

const FakeTransport = struct {
    allocator: std.mem.Allocator,
    calls: std.ArrayList([]const u8),
    // canned responses keyed by "METHOD path"; a response can carry a
    // sequence (poll: Pending then Running).
    sequences: std.StringHashMap(*std.ArrayList(Roundtrip)),
    sequence_idx: std.StringHashMap(usize),

    const Roundtrip = struct {
        status: u16,
        body: []const u8,
    };

    fn init(allocator: std.mem.Allocator) FakeTransport {
        return .{
            .allocator = allocator,
            .calls = std.ArrayList([]const u8).initCapacity(allocator, 0) catch unreachable,
            .sequences = std.StringHashMap(*std.ArrayList(Roundtrip)).init(allocator),
            .sequence_idx = std.StringHashMap(usize).init(allocator),
        };
    }

    fn deinit(self: *FakeTransport) void {
        for (self.calls.items) |c| self.allocator.free(c);
        self.calls.deinit(self.allocator);
        var it = self.sequences.iterator();
        while (it.next()) |e| {
            e.value_ptr.*.deinit(self.allocator);
            self.allocator.destroy(e.value_ptr.*);
            self.allocator.free(e.key_ptr.*);
        }
        self.sequences.deinit();
        var kit = self.sequence_idx.iterator();
        while (kit.next()) |e| self.allocator.free(e.key_ptr.*);
        self.sequence_idx.deinit();
    }

    fn push(self: *FakeTransport, method: []const u8, path: []const u8, status: u16, body: []const u8) !void {
        const key = try std.fmt.allocPrint(self.allocator, "{s} {s}", .{ method, path });
        const gop = try self.sequences.getOrPut(key);
        if (!gop.found_existing) {
            const list = try self.allocator.create(std.ArrayList(Roundtrip));
            list.* = std.ArrayList(Roundtrip).initCapacity(self.allocator, 0) catch unreachable;
            gop.value_ptr.* = list;
        } else {
            self.allocator.free(key);
        }
        try gop.value_ptr.*.append(self.allocator, .{ .status = status, .body = body });
    }

    fn roundtripFn(ctx: *anyopaque, allocator: std.mem.Allocator, method: []const u8, path: []const u8, body: ?[]const u8) anyerror!kube.RoundtripResult {
        const self: *FakeTransport = @ptrCast(@alignCast(ctx));
        const call = if (body) |b|
            try std.fmt.allocPrint(allocator, "{s} {s} {s}", .{ method, path, b })
        else
            try std.fmt.allocPrint(allocator, "{s} {s}", .{ method, path });
        try self.calls.append(allocator, call);

        var key_buf: [512]u8 = undefined;
        const key = try std.fmt.bufPrint(&key_buf, "{s} {s}", .{ method, path });
        const list = self.sequences.get(key) orelse
            return .{ .status = 404, .body = try allocator.dupe(u8, "{}") };
        const idx = self.sequence_idx.get(key) orelse 0;
        const r = list.items[@min(idx, list.items.len - 1)];
        if (idx + 1 < list.items.len) {
            try self.sequence_idx.put(try self.allocator.dupe(u8, key), idx + 1);
        }
        return .{ .status = r.status, .body = try allocator.dupe(u8, r.body) };
    }

    fn transport(self: *FakeTransport) kube.Transport {
        return .{ .ctx = self, .roundtripFn = roundtripFn };
    }
};

const PENDING_BODY = "{\"status\":{\"phase\":\"Pending\"}}";
const RUNNING_BODY = "{\"status\":{\"phase\":\"Running\",\"podIP\":\"10.42.0.5\"}}";

test "schedule creates the Pod and waits for Running, returning the IP" {
    var fake = FakeTransport.init(testing.allocator);
    defer fake.deinit();
    try fake.push("POST", "/api/v1/namespaces/sandbox-matrix/pods", 201, "{\"kind\":\"Pod\"}");
    try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods/sb-1", 200, PENDING_BODY);
    try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods/sb-1", 200, RUNNING_BODY);

    const cfg: kube.Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    var fake_exec = FakeTransport.init(testing.allocator);
    defer fake_exec.deinit();
    var rt = ClusterRuntime.init(testing.allocator, fake.transport(), fake_exec.transport(), cfg, "img", 10_000_000_000);
    defer rt.deinit();
    rt.poll_ns = 0; // test mode: no sleeping

    const ip = try rt.schedule("sb-1");
    defer testing.allocator.free(ip);
    try testing.expectEqualStrings("10.42.0.5", ip);
    // Three calls: create + two polls.
    try testing.expectEqual(@as(usize, 3), fake.calls.items.len);
}

test "schedule fails after the wait budget with the Pod still Pending" {
    var fake = FakeTransport.init(testing.allocator);
    defer fake.deinit();
    try fake.push("POST", "/api/v1/namespaces/sandbox-matrix/pods", 201, "{\"kind\":\"Pod\"}");
    try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods/sb-1", 200, PENDING_BODY);

    const cfg: kube.Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    var fake_exec = FakeTransport.init(testing.allocator);
    defer fake_exec.deinit();
    var rt = ClusterRuntime.init(testing.allocator, fake.transport(), fake_exec.transport(), cfg, "img", 10_000_000_000);
    defer rt.deinit();
    rt.poll_ns = 0; // test mode: exhaust the budget immediately

    try testing.expectError(error.PodNotRunning, rt.schedule("sb-1"));
}

test "schedule rejects a Pod that reached a terminal phase" {
    var fake = FakeTransport.init(testing.allocator);
    defer fake.deinit();
    try fake.push("POST", "/api/v1/namespaces/sandbox-matrix/pods", 201, "{\"kind\":\"Pod\"}");
    try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods/sb-1", 200, "{\"status\":{\"phase\":\"Failed\",\"reason\":\"Evicted\"}}");

    const cfg: kube.Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    var fake_exec = FakeTransport.init(testing.allocator);
    defer fake_exec.deinit();
    var rt = ClusterRuntime.init(testing.allocator, fake.transport(), fake_exec.transport(), cfg, "img", 10_000_000_000);
    defer rt.deinit();
    rt.poll_ns = 0;

    try testing.expectError(error.PodTerminalPhase, rt.schedule("sb-1"));
}

test "schedule reclaims an already-existing Pod (409)" {
    var fake = FakeTransport.init(testing.allocator);
    defer fake.deinit();
    try fake.push("POST", "/api/v1/namespaces/sandbox-matrix/pods", 409, "{\"kind\":\"Status\",\"reason\":\"AlreadyExists\"}");
    try fake.push("GET", "/api/v1/namesboxes/sandbox-matrix/pods/sb-1", 200, RUNNING_BODY);
    // fix the path above (typo-proof): push the correct one too
    try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods/sb-1", 200, RUNNING_BODY);

    const cfg: kube.Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    var fake_exec = FakeTransport.init(testing.allocator);
    defer fake_exec.deinit();
    var rt = ClusterRuntime.init(testing.allocator, fake.transport(), fake_exec.transport(), cfg, "img", 10_000_000_000);
    defer rt.deinit();
    rt.poll_ns = 0;

    const ip = try rt.schedule("sb-1");
    defer testing.allocator.free(ip);
    try testing.expectEqualStrings("10.42.0.5", ip);
}

test "delete tolerates 200 and 404" {
    var fake = FakeTransport.init(testing.allocator);
    defer fake.deinit();
    try fake.push("DELETE", "/api/v1/namespaces/sandbox-matrix/pods/sb-1", 200, "{}");
    try fake.push("DELETE", "/api/v1/namespaces/sandbox-matrix/pods/sb-2", 404, "{\"kind\":\"Status\"}");

    const cfg: kube.Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    var fake_exec = FakeTransport.init(testing.allocator);
    defer fake_exec.deinit();
    var rt = ClusterRuntime.init(testing.allocator, fake.transport(), fake_exec.transport(), cfg, "img", 10_000_000_000);
    defer rt.deinit();

    try rt.delete("sb-1");
    try rt.delete("sb-2");
}

test "phase answers empty for a gone Pod and Running for a live one" {
    var fake = FakeTransport.init(testing.allocator);
    defer fake.deinit();
    try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods/sb-gone", 404, "{\"kind\":\"Status\"}");
    try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods/sb-live", 200, RUNNING_BODY);

    const cfg: kube.Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    var fake_exec = FakeTransport.init(testing.allocator);
    defer fake_exec.deinit();
    var rt = ClusterRuntime.init(testing.allocator, fake.transport(), fake_exec.transport(), cfg, "img", 10_000_000_000);
    defer rt.deinit();

    const gone = try rt.phase("sb-gone");
    defer testing.allocator.free(gone);
    try testing.expectEqualStrings("", gone);
    try testing.expect(!try rt.isRunning("sb-gone"));

    const live = try rt.phase("sb-live");
    defer testing.allocator.free(live);
    try testing.expectEqualStrings("Running", live);
    try testing.expect(try rt.isRunning("sb-live"));
}

test "exec posts to sandboxd's /exec on the pod IP and parses the result" {
    var fake = FakeTransport.init(testing.allocator);
    defer fake.deinit();

    const cfg: kube.Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    var rt = ClusterRuntime.init(testing.allocator, fake.transport(), fake.transport(), cfg, "img", 10_000_000_000);
    defer rt.deinit();

    // The exec transport sees the full sandboxd URL as the path (the
    // ExecTransport contract: empty server, full URL path).
    try fake.push("POST", "http://10.42.0.5:2024/exec", 200, "{\"stdout\":\"hello\\n\",\"stderr\":\"\",\"exit_code\":0,\"duration_ms\":12,\"truncated\":false}");

    const result = try rt.exec("10.42.0.5", "echo hello", 30);
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    try testing.expectEqualStrings("hello\n", result.stdout);
    try testing.expectEqualStrings("", result.stderr);
    try testing.expectEqual(@as(i32, 0), result.exit_code);
    try testing.expect(std.mem.indexOf(u8, fake.calls.items[0], "http://10.42.0.5:2024/exec") != null);
    try testing.expect(std.mem.indexOf(u8, fake.calls.items[0], "\"command\":\"echo hello\"") != null);
    try testing.expect(std.mem.indexOf(u8, fake.calls.items[0], "\"timeout\":30") != null);
}

test "parseExecResult defaults a missing exit code to -1" {
    const result = try parseExecResult(testing.allocator, "{\"stdout\":\"x\"}");
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    try testing.expectEqual(@as(i32, -1), result.exit_code);
    try testing.expectEqualStrings("x", result.stdout);
}
