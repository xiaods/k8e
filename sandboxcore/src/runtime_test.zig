//! Tests for the standalone Worker runtime (runtime.zig).
//!
//! The tests never touch a real gVisor: they drive a fake `runsc` shell
//! script the runtime invokes like the real binary (argv recorded to a
//! log, exit code scriptable). That proves the exact runsc command
//! surface Spike A/C verified — create/start/checkpoint/restore/kill/
//! delete/exec — plus the bundle skeleton and id validation, on any
//! POSIX host.

const std = @import("std");
const runtime = @import("runtime.zig");

const allocator = std.testing.allocator;

/// One fake-runsc fixture: a directory holding an executable `runsc`
/// script, a `calls.log` the script appends its argv to, and an optional
/// `exit-code` marker that makes the next invocations fail.
const Fake = struct {
    dir: []u8,
    script: []u8,
    log: []u8,
    exit_marker: []u8,

    fn create(base: []const u8) !Fake {
        const dir = try std.fmt.allocPrint(allocator, "{s}/fake", .{base});
        errdefer allocator.free(dir);
        try runtime.mkdirp(dir);
        return shim(dir);
    }

    fn shim(dir: []u8) !Fake {
        const script = try std.fmt.allocPrint(allocator, "{s}/runsc", .{dir});
        errdefer allocator.free(script);
        const log = try std.fmt.allocPrint(allocator, "{s}/calls.log", .{dir});
        errdefer allocator.free(log);
        const exit_marker = try std.fmt.allocPrint(allocator, "{s}/exit-code", .{dir});
        errdefer allocator.free(exit_marker);

        // The script resolves its own directory: no environment or fixed
        // paths, so the fixture works from any cwd.
        const body =
            \\#!/bin/sh
            \\D=`dirname "$0"`
            \\printf '%s\n' "$*" >> "$D/calls.log"
            \\if [ -f "$D/exit-code" ]; then exit `cat "$D/exit-code"`; fi
            \\if [ "$1" = "exec" ]; then printf 'fake-stdout\n'; fi
            \\exit 0
            \\
        ;
        try writeFile(script, body);
        try chmod(script, @as(u16, 0o755));

        return .{ .dir = dir, .script = script, .log = log, .exit_marker = exit_marker };
    }

    fn deinit(self: *Fake) void {
        allocator.free(self.dir);
        allocator.free(self.script);
        allocator.free(self.log);
        allocator.free(self.exit_marker);
    }

    /// Every recorded argv line, one per invocation.
    fn calls(self: Fake) ![][]u8 {
        const bytes = try readFile(self.log, 64 * 1024);
        defer allocator.free(bytes);
        var out = try std.ArrayList([]u8).initCapacity(allocator, 0);
        defer out.deinit(allocator);
        var it = std.mem.splitScalar(u8, bytes, '\n');
        while (it.next()) |line| {
            if (line.len == 0) continue;
            try out.append(allocator, try allocator.dupe(u8, line));
        }
        return try out.toOwnedSlice(allocator);
    }

    fn setExitCode(self: Fake, code: u8) !void {
        const text = try std.fmt.allocPrint(allocator, "{d}", .{code});
        defer allocator.free(text);
        try writeFile(self.exit_marker, text);
    }

    fn clearExitCode(self: Fake) void {
        var buf: [512]u8 = undefined;
        const c = runtime.cstr(&buf, self.exit_marker) orelse return;
        _ = std.c.unlink(c);
    }
};

fn writeFile(path: []const u8, content: []const u8) !void {
    var buf: [512]u8 = undefined;
    const c = runtime.cstr(&buf, path) orelse return error.BundleWriteFailed;
    const fd = std.c.open(c, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(c_uint, 0o644));
    if (fd < 0) return error.BundleWriteFailed;
    defer _ = std.c.close(@intCast(fd));
    var written: usize = 0;
    while (written < content.len) {
        const n = std.c.write(@intCast(fd), content.ptr + written, content.len - written);
        if (n < 0) return error.BundleWriteFailed;
        written += @intCast(n);
    }
}

fn readFile(path: []const u8, max: usize) ![]u8 {
    var buf: [512]u8 = undefined;
    const c = runtime.cstr(&buf, path) orelse return error.BundleWriteFailed;
    const fd = std.c.open(c, .{ .ACCMODE = .RDONLY }, @as(c_uint, 0));
    if (fd < 0) return error.BundleWriteFailed;
    defer _ = std.c.close(@intCast(fd));
    var out = try std.ArrayList(u8).initCapacity(allocator, 0);
    defer out.deinit(allocator);
    var chunk: [4096]u8 = undefined;
    while (out.items.len < max) {
        const n = std.c.read(@intCast(fd), &chunk, chunk.len);
        if (n == 0) break;
        if (n < 0) return error.BundleWriteFailed;
        try out.appendSlice(allocator, chunk[0..@intCast(n)]);
    }
    return try out.toOwnedSlice(allocator);
}

fn chmod(path: []const u8, mode: u16) !void {
    var buf: [512]u8 = undefined;
    const c = runtime.cstr(&buf, path) orelse return error.BundleWriteFailed;
    if (std.c.chmod(c, mode) != 0) return error.BundleWriteFailed;
}

fn ioForTests() !std.Io.Threaded {
    return std.Io.Threaded.init(allocator, .{});
}

/// /tmp/k8e-rt-test-<pid>: one base per test process; tests use their
/// own subdirectories inside it.
fn testBase(sub: []const u8) ![]u8 {
    const base = try std.fmt.allocPrint(allocator, "/tmp/k8e-rt-test-{d}", .{std.c.getpid()});
    defer allocator.free(base);
    try runtime.mkdirp(base);
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ base, sub });
}

test "start invokes runsc create and start in the bundle directory" {
    const base = try testBase("start");
    defer allocator.free(base);
    var fake = try Fake.create(base);
    defer fake.deinit();

    var threaded = try ioForTests();
    defer threaded.deinit();
    const sb_root = try std.fmt.allocPrint(allocator, "{s}/sandboxes", .{base});
    defer allocator.free(sb_root);
    var rt = try runtime.Runtime.init(allocator, threaded.io(), sb_root, fake.script, 10_000_000_000);
    defer rt.deinit();

    try rt.createBundle("ac-000001", "/opt/k8e-sandbox/images/default");
    try rt.start("ac-000001");

    const calls = try fake.calls();
    defer {
        for (calls) |line| allocator.free(line);
        allocator.free(calls);
    }
    try std.testing.expectEqualSlices(u8, "create ac-000001", calls[0]);
    try std.testing.expectEqualSlices(u8, "start ac-000001", calls[1]);

    // The bundle skeleton exists with the config the create needed.
    const config_path = try std.fmt.allocPrint(allocator, "{s}/ac-000001/bundle/config.json", .{sb_root});
    defer allocator.free(config_path);
    const config = try readFile(config_path, 8192);
    defer allocator.free(config);
    try std.testing.expect(std.mem.indexOf(u8, config, "ociVersion") != null);
    try std.testing.expect(std.mem.indexOf(u8, config, "/usr/local/bin/sandboxd") != null);
}

test "checkpoint passes the image path" {
    const base = try testBase("checkpoint");
    defer allocator.free(base);
    var fake = try Fake.create(base);
    defer fake.deinit();

    var threaded = try ioForTests();
    defer threaded.deinit();
    const sb_root = try std.fmt.allocPrint(allocator, "{s}/sandboxes", .{base});
    defer allocator.free(sb_root);
    var rt = try runtime.Runtime.init(allocator, threaded.io(), sb_root, fake.script, 10_000_000_000);
    defer rt.deinit();

    try rt.checkpoint("ac-000042");

    const calls = try fake.calls();
    defer {
        for (calls) |line| allocator.free(line);
        allocator.free(calls);
    }
    const expected = try std.fmt.allocPrint(allocator, "checkpoint -image-path={s}/ac-000042/checkpoint ac-000042", .{sb_root});
    defer allocator.free(expected);
    try std.testing.expectEqualSlices(u8, expected, calls[0]);
}

test "restore reuses the Actor id after a checkpoint" {
    const base = try testBase("restore");
    defer allocator.free(base);
    var fake = try Fake.create(base);
    defer fake.deinit();

    var threaded = try ioForTests();
    defer threaded.deinit();
    const sb_root = try std.fmt.allocPrint(allocator, "{s}/sandboxes", .{base});
    defer allocator.free(sb_root);
    var rt = try runtime.Runtime.init(allocator, threaded.io(), sb_root, fake.script, 10_000_000_000);
    defer rt.deinit();

    // restore re-runs from the schedule-time bundle directory.
    try rt.createBundle("ac-000007", "/opt/k8e-sandbox/images/default");
    try rt.restore("ac-000007");

    const calls = try fake.calls();
    defer {
        for (calls) |line| allocator.free(line);
        allocator.free(calls);
    }
    // The stopped container is cleared first (tolerant), then the restore
    // into the Actor's own id from its checkpoint image.
    try std.testing.expectEqualSlices(u8, "delete --force ac-000007", calls[0]);
    const expected = try std.fmt.allocPrint(allocator, "restore -detach -image-path={s}/ac-000007/checkpoint -bundle={s}/ac-000007/bundle ac-000007", .{ sb_root, sb_root });
    defer allocator.free(expected);
    try std.testing.expectEqualSlices(u8, expected, calls[1]);
}

test "exec captures stdout and exit code" {
    const base = try testBase("exec");
    defer allocator.free(base);
    var fake = try Fake.create(base);
    defer fake.deinit();

    var threaded = try ioForTests();
    defer threaded.deinit();
    const sb_root = try std.fmt.allocPrint(allocator, "{s}/sandboxes", .{base});
    defer allocator.free(sb_root);
    var rt = try runtime.Runtime.init(allocator, threaded.io(), sb_root, fake.script, 10_000_000_000);
    defer rt.deinit();

    var result = try rt.exec("ac-000009", &.{ "/bin/echo", "hello" });
    defer result.deinit(allocator);
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "fake-stdout") != null);

    const calls = try fake.calls();
    defer {
        for (calls) |line| allocator.free(line);
        allocator.free(calls);
    }
    try std.testing.expectEqualSlices(u8, "exec ac-000009 /bin/echo hello", calls[0]);
}

test "nonzero runsc exit surfaces as RunscFailed" {
    const base = try testBase("failure");
    defer allocator.free(base);
    var fake = try Fake.create(base);
    defer fake.deinit();
    try fake.setExitCode(3);

    var threaded = try ioForTests();
    defer threaded.deinit();
    const sb_root = try std.fmt.allocPrint(allocator, "{s}/sandboxes", .{base});
    defer allocator.free(sb_root);
    var rt = try runtime.Runtime.init(allocator, threaded.io(), sb_root, fake.script, 10_000_000_000);
    defer rt.deinit();

    try rt.createBundle("ac-000010", "/opt/k8e-sandbox/images/default");
    try std.testing.expectError(error.RunscFailed, rt.start("ac-000010"));
    // The invocation is still recorded for diagnostics.
    try std.testing.expect(rt.calls.items.len == 1);

    // stop() stays tolerant of a failing runsc (kill and delete both
    // fail here) — Actor deletion must not wedge on a broken sandbox.
    fake.clearExitCode();
    try fake.setExitCode(5);
    // With every invocation failing, `runsc list` cannot confirm the
    // container is gone: stop fails closed (RunscFailed) rather than
    // answering .gone on missing evidence — no record is dropped.
    try std.testing.expectError(error.RunscFailed, rt.stop("ac-000010"));

    try std.testing.expect(rt.calls.items.len >= 2);
}

test "explicit override wins for the runsc binary" {
    var threaded = try ioForTests();
    defer threaded.deinit();
    var rt = try runtime.Runtime.init(allocator, threaded.io(), "/tmp/k8e-rt-override", "/opt/bin/runsc-custom", 1_000_000_000);
    defer rt.deinit();
    try std.testing.expectEqualSlices(u8, "/opt/bin/runsc-custom", rt.runsc);
}

test "sandbox ids must be filesystem- and runsc-safe" {
    var threaded = try ioForTests();
    defer threaded.deinit();
    var rt = try runtime.Runtime.init(allocator, threaded.io(), "/tmp/k8e-rt-ids", "runsc", 1_000_000_000);
    defer rt.deinit();
    try std.testing.expectError(error.InvalidSandboxId, rt.sandboxDir(""));
    try std.testing.expectError(error.InvalidSandboxId, rt.sandboxDir("ac 1"));
    try std.testing.expectError(error.InvalidSandboxId, rt.sandboxDir("ac/1"));
    // The store's own format is accepted.
    const ok = try rt.sandboxDir("ac-000001");
    defer allocator.free(ok);
    try std.testing.expectEqualSlices(u8, "/tmp/k8e-rt-ids/ac-000001", ok);
}
