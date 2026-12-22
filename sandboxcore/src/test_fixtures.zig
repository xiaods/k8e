//! Shared fixtures for the sandboxcore tests: a fake `runsc` binary
//! (argv logged, exit codes and `runsc list` output scriptable) plus the
//! small libc file helpers the fixtures need. Lives outside the release
//! binary: only the test roots import it.
//!
//! The fake never touches a real gVisor — it proves the exact runsc
//! command surface the Worker drives, on any POSIX host.

const std = @import("std");
const runtime = @import("runtime.zig");

/// One fake-runsc fixture: a directory holding an executable `runsc`
/// script, a `calls.log` the script appends its argv to, and optional
/// markers: `exit-code` fails every invocation, `fail-on` fails one
/// subcommand, `containers` provides `runsc list` output.
pub const Fake = struct {
    alloc: std.mem.Allocator,
    dir: []u8,
    script: []u8,
    log: []u8,
    exit_marker: []u8,
    fail_on: []u8,
    containers: []u8,
    gone: []u8,
    exec_stdout: []u8,

    pub fn create(alloc: std.mem.Allocator, base: []const u8) !Fake {
        const dir = try std.fmt.allocPrint(alloc, "{s}/fake", .{base});
        errdefer alloc.free(dir);
        try runtime.mkdirp(dir);
        return shim(alloc, dir);
    }

    fn shim(alloc: std.mem.Allocator, dir: []u8) !Fake {
        const script = try std.fmt.allocPrint(alloc, "{s}/runsc", .{dir});
        errdefer alloc.free(script);
        const log = try std.fmt.allocPrint(alloc, "{s}/calls.log", .{dir});
        errdefer alloc.free(log);
        const exit_marker = try std.fmt.allocPrint(alloc, "{s}/exit-code", .{dir});
        errdefer alloc.free(exit_marker);
        const fail_on = try std.fmt.allocPrint(alloc, "{s}/fail-on", .{dir});
        errdefer alloc.free(fail_on);
        const containers = try std.fmt.allocPrint(alloc, "{s}/containers", .{dir});
        errdefer alloc.free(containers);
        const gone = try std.fmt.allocPrint(alloc, "{s}/gone", .{dir});
        errdefer alloc.free(gone);
        const exec_stdout = try std.fmt.allocPrint(alloc, "{s}/exec-stdout", .{dir});
        errdefer alloc.free(exec_stdout);

        // The script resolves its own directory: no environment or fixed
        // paths, so the fixture works from any cwd.
        const body =
            \\#!/bin/sh
            \\D=`dirname "$0"`
            \\printf '%s\n' "$*" >> "$D/calls.log"
            \\if [ -f "$D/fail-on" ] && [ "$1" = "`cat "$D/fail-on"`" ]; then exit 1; fi
            \\if [ "$1" != "exec" ] && [ -f "$D/exit-code" ]; then exit `cat "$D/exit-code"`; fi
            \\if [ "$1" = "kill" ]; then
            \\  if [ -f "$D/fail-on" ] && [ "$1" = "`cat "$D/fail-on"`" ]; then exit 1; fi
            \\  printf '%s\n' "$2" >> "$D/gone"
            \\fi
            \\if [ "$1" = "delete" ]; then
            \\  if [ -f "$D/gone" ] && grep -qxF "$2" "$D/gone"; then
            \\    printf '%s\n' "$2" >> "$D/gone"
            \\  else exit 1; fi
            \\fi
            \\if [ "$1" = "list" ]; then
            \\  if [ -f "$D/containers" ]; then
            \\    if [ -f "$D/gone" ]; then
            \\      while IFS= read -r line; do
            \\        id=`printf '%s' "$line" | cut -d' ' -f1`
            \\        grep -qxF "$id" "$D/gone" || printf '%s\n' "$line"
            \\      done < "$D/containers"
            \\    else cat "$D/containers"; fi
            \\  fi
            \\  exit 0
            \\fi
            \\if [ "$1" = "exec" ]; then
            \\  if [ -f "$D/exec-stdout" ]; then cat "$D/exec-stdout"; else printf 'fake-stdout\n'; fi
            \\  if [ -f "$D/exit-code" ]; then exit `cat "$D/exit-code"`; fi
            \\fi
            \\exit 0
            \\
        ;
        try writeFile(script, body);
        try chmod(script, @as(u16, 0o755));

        return .{
            .alloc = alloc,
            .dir = dir,
            .script = script,
            .log = log,
            .exit_marker = exit_marker,
            .fail_on = fail_on,
            .containers = containers,
            .gone = gone,
            .exec_stdout = exec_stdout,
        };
    }

    pub fn deinit(self: *Fake) void {
        self.alloc.free(self.dir);
        self.alloc.free(self.script);
        self.alloc.free(self.log);
        self.alloc.free(self.exit_marker);
        self.alloc.free(self.fail_on);
        self.alloc.free(self.containers);
        self.alloc.free(self.gone);
        self.alloc.free(self.exec_stdout);
    }

    /// Every recorded argv line, one per invocation.
    pub fn calls(self: Fake) ![][]u8 {
        const bytes = try readFile(self.alloc, self.log, 64 * 1024);
        defer self.alloc.free(bytes);
        var out = try std.ArrayList([]u8).initCapacity(self.alloc, 0);
        defer out.deinit(self.alloc);
        var it = std.mem.splitScalar(u8, bytes, '\n');
        while (it.next()) |line| {
            if (line.len == 0) continue;
            try out.append(self.alloc, try self.alloc.dupe(u8, line));
        }
        return try out.toOwnedSlice(self.alloc);
    }

    pub fn setExitCode(self: Fake, code: u8) !void {
        const text = try std.fmt.allocPrint(self.alloc, "{d}", .{code});
        defer self.alloc.free(text);
        try writeFile(self.exit_marker, text);
    }

    pub fn clearExitCode(self: Fake) void {
        var buf: [512]u8 = undefined;
        const c = runtime.cstr(&buf, self.exit_marker) orelse return;
        _ = std.c.unlink(c);
    }

    /// Makes invocations of one runsc subcommand (e.g. "start") exit 1
    /// while the others succeed — for the compensating-cleanup path.
    pub fn failOn(self: Fake, arg: []const u8) !void {
        try writeFile(self.fail_on, arg);
    }

    /// Provides `runsc list` output: one "id pid status" line per
    /// container (runsc list prints id, pid, status, ...; Spike C read
    /// the status with awk '{print $3}').
    pub fn setContainers(self: Fake, text: []const u8) !void {
        try writeFile(self.containers, text);
    }

    /// Script the stdout of every `exec` invocation (the workbench
    /// proxy's curl capture: body + "\n<code> <content_type>" suffix).
    pub fn setExecStdout(self: Fake, text: []const u8) !void {
        try writeFile(self.exec_stdout, text);
    }
};

pub fn writeFile(path: []const u8, content: []const u8) !void {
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

pub fn readFile(a: std.mem.Allocator, path: []const u8, max: usize) ![]u8 {
    var buf: [512]u8 = undefined;
    const c = runtime.cstr(&buf, path) orelse return error.BundleWriteFailed;
    const fd = std.c.open(c, .{ .ACCMODE = .RDONLY }, @as(c_uint, 0));
    if (fd < 0) return error.BundleWriteFailed;
    defer _ = std.c.close(@intCast(fd));
    var out = try std.ArrayList(u8).initCapacity(a, 0);
    defer out.deinit(a);
    var chunk: [4096]u8 = undefined;
    while (out.items.len < max) {
        const n = std.c.read(@intCast(fd), &chunk, chunk.len);
        if (n == 0) break;
        if (n < 0) return error.BundleWriteFailed;
        try out.appendSlice(a, chunk[0..@intCast(n)]);
    }
    return try out.toOwnedSlice(a);
}

pub fn chmod(path: []const u8, mode: u16) !void {
    var buf: [512]u8 = undefined;
    const c = runtime.cstr(&buf, path) orelse return error.BundleWriteFailed;
    if (std.c.chmod(c, mode) != 0) return error.BundleWriteFailed;
}

pub const mkdirp = runtime.mkdirp;

pub fn ioForTests(alloc: std.mem.Allocator) !std.Io.Threaded {
    return std.Io.Threaded.init(alloc, .{});
}

/// /tmp/k8e-rt-test-<pid>: one base per test process; tests use their
/// own subdirectories inside it.
pub fn testBase(alloc: std.mem.Allocator, sub: []const u8) ![]u8 {
    const base = try std.fmt.allocPrint(alloc, "/tmp/k8e-rt-test-{d}", .{std.c.getpid()});
    defer alloc.free(base);
    try runtime.mkdirp(base);
    return std.fmt.allocPrint(alloc, "{s}/{s}", .{ base, sub });
}
