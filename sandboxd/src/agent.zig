//! In-sandbox supervision of the embedded agent stack (KIP-35 D3).
//!
//! sandboxd (PID 1) starts two best-effort children at boot:
//!
//!  - the loopx workbench (`loopx workbench start --port 8796`) — the
//!    per-sandbox agent-management surface (the pi session, goals, todos,
//!    approvals, verification evidence). loopx daemonizes itself, so the
//!    direct child exits fast and the daemon is the reparented grandchild.
//!  - a pi rpc session (`pi --mode rpc`) — the agent conversation process:
//!    newline JSON-RPC on stdin/stdout. sandboxd holds the stdin pipe open
//!    with no writer yet; the conversation transport that drives it is open
//!    question 4 in KIP-35 and lands with the workbench round-trip. An exit
//!    watcher reaps the child when it dies and closes the pipe write end.
//!
//! Both are skipped (debug log, no error) when the binary is absent, so
//! images without the agent stack keep booting unchanged.

const std = @import("std");

const loopx_bin = "/usr/local/bin/loopx";
const pi_bin = "/usr/local/bin/pi"; // node:24 image npm prefix is /usr/local
const pi_session_log = "/var/log/sandboxd/pi-session.log";
const workbench_port: u16 = 8796;

/// The env entry sandboxd forwards to supervised children so the loopx
/// workbench sees the image's token: "LOOPX_WORKBENCH_TOKEN=<value>".
/// Load-bearing: childEnvp's slot arithmetic on token_entry (prefix
/// copy-in, value destination, NUL placement) is sized off this prefix.
const workbench_env_prefix = "LOOPX_WORKBENCH_TOKEN=";

/// Write end of the pi session's stdin pipe. Never written; closed only by
/// the exit watcher below once pi has been reaped (a closed stdin is what
/// would end a still-running session). Atomic: the watcher thread clears it.
var pi_stdin_write_fd: std.atomic.Value(i32) = .init(-1);

/// Reap the pi child when it exits and release its stdin pipe. The SIGCHLD
/// handler deliberately leaves children waitable (main.zig), so this fork
/// site owns its own wait4; automatic restart is out of scope.
fn piExitWatcher(pid: i32) void {
    var status: u32 = 0;
    const rc = std.os.linux.syscall4(
        .wait4,
        @as(usize, @bitCast(@as(isize, @intCast(pid)))),
        @intFromPtr(&status),
        0,
        0,
    );
    if (@as(isize, @bitCast(rc)) < 0) return; // already reaped elsewhere
    const fd = pi_stdin_write_fd.swap(-1, .seq_cst);
    if (fd >= 0) _ = std.os.linux.close(fd);
}

/// The child environment: the image's fixed PATH/HOME plus the
/// workbench token the Pod was started with. The image ENV sets
/// LOOPX_WORKBENCH_TOKEN, so the supervised workbench and the core
/// service's /w/{id}/ proxy share one credential — an image-level
/// shared token: every sandbox built from the image carries it, so a
/// leak opens the workbench of every sandbox that can reach :8796, not
/// just this one. The image registry must stay private and :8796 must
/// stay pod-internal; per-sandbox tokens are the cluster-GA item.
var child_envp_buf: [4:null]?[*:0]const u8 = .{ null, null, null, null };
var child_envp_ready = false;
var token_entry: [513]u8 = undefined;

/// Reads LOOPX_WORKBENCH_TOKEN from /proc/self/environ (sandboxd links
/// no libc; the raw-syscall open/read is the same shape as main.zig's
/// socket loop). Copies the value into `buf` — the caller's destination
/// for the value alone, which is what bounds it — and returns that
/// slice, or null.
fn workbenchTokenFromProc(buf: []u8) ?[]const u8 {
    const fd_raw = std.os.linux.open("/proc/self/environ", std.os.linux.O{ .ACCMODE = .RDONLY }, 0);
    if (@as(isize, @bitCast(fd_raw)) < 0) return null;
    const fd: i32 = @intCast(fd_raw);
    defer _ = std.os.linux.close(fd);
    // Read to EOF or a 16 KiB cap. The cap bounds the static buffer: the
    // kernel limits one env entry to MAX_ARG_STRLEN (32 pages = 128 KiB)
    // and this image's environ is a few hundred bytes, so 16 KiB leaves
    // wide margin; a host.environ beyond it truncates the scan and drops
    // the token (the workbench then 401s visibly) rather than growing
    // an unbounded stack buffer in PID 1.
    var raw: [16 * 1024]u8 = undefined;
    var total: usize = 0;
    while (total < raw.len) {
        const n = std.os.linux.read(fd, raw[total..].ptr, raw.len - total);
        if (n == 0) break;
        if (n > raw.len - total) break;
        total += n;
    }
    var it = std.mem.splitScalar(u8, raw[0..total], 0);
    while (it.next()) |entry| {
        if (std.mem.startsWith(u8, entry, workbench_env_prefix)) {
            const value = entry[workbench_env_prefix.len..];
            if (value.len == 0 or value.len > buf.len) return null;
            @memcpy(buf[0..value.len], value);
            return buf[0..value.len];
        }
    }
    return null;
}

fn childEnvp() [*:null]?[*:0]const u8 {
    if (!child_envp_ready) {
        child_envp_buf[0] = "PATH=/workspace/.venv/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";
        child_envp_buf[1] = "HOME=/home/node";
        child_envp_buf[2] = "VIRTUAL_ENV=/workspace/.venv";
        // "LOOPX_WORKBENCH_TOKEN=<value>" in a static buffer: the execve
        // envp pointers must stay valid for the child's lifetime, and
        // the supervision spawn happens once. The function copies the
        // value into the slot after the prefix, bounded by the NUL byte
        // this write appends — the value can never overflow the entry.
        const value_dest = token_entry[workbench_env_prefix.len..][0 .. token_entry.len - workbench_env_prefix.len - 1];
        if (workbenchTokenFromProc(value_dest)) |value| {
            @memcpy(token_entry[0..workbench_env_prefix.len], workbench_env_prefix);
            token_entry[workbench_env_prefix.len + value.len] = 0;
            child_envp_buf[3] = @ptrCast(&token_entry);
        }
        child_envp_ready = true;
    }
    return @ptrCast(&child_envp_buf);
}

pub fn ensureSupervision() void {
    ensureWorkbench();
    ensurePiSession();
}

fn binaryExists(path: [*:0]const u8) bool {
    const fd = std.os.linux.open(path, std.os.linux.O{ .ACCMODE = .RDONLY }, 0);
    if (@as(isize, @bitCast(fd)) < 0) return false;
    _ = std.os.linux.close(@intCast(fd));
    return true;
}

fn ensureWorkbench() void {
    if (!binaryExists(loopx_bin)) {
        std.log.debug("loopx not present; workbench supervision skipped", .{});
        return;
    }

    var port_buf: [8]u8 = undefined;
    const port = std.fmt.bufPrintSentinel(&port_buf, "{d}", .{workbench_port}, 0) catch unreachable;

    const pid = std.os.linux.fork();
    if (pid == 0) {
        const argv = [6:null]?[*:0]const u8{ loopx_bin, "workbench", "start", "--port", port, null };
        _ = std.os.linux.execve(loopx_bin, &argv, childEnvp());
        std.os.linux.exit(1);
    }

    // Reap the short-lived CLI child; the workbench daemon is the
    // reparented grandchild and outlives this spawn.
    var status: u32 = 0;
    _ = std.os.linux.syscall4(.wait4, @as(usize, @bitCast(@as(isize, @intCast(pid)))), @intFromPtr(&status), 0, 0);
    std.log.info("loopx workbench supervision spawned (port {d})", .{workbench_port});
}

fn ensurePiSession() void {
    if (!binaryExists(pi_bin)) {
        std.log.debug("pi not present; rpc session supervision skipped", .{});
        return;
    }
    if (pi_stdin_write_fd.load(.seq_cst) >= 0) return; // already spawned

    var fds: [2]i32 = undefined;
    const rc = std.os.linux.pipe2(&fds, std.os.linux.O{ .CLOEXEC = true });
    if (@as(isize, @bitCast(rc)) < 0) {
        std.log.err("pipe2 failed; pi rpc session not spawned", .{});
        return;
    }

    const pid = std.os.linux.fork();
    if (pid == 0) {
        // Child: stdin = pipe read end (held open by the parent's write
        // end), output to a session log so RPC traffic is inspectable.
        _ = std.os.linux.close(fds[1]);
        _ = std.os.linux.dup2(fds[0], 0);
        _ = std.os.linux.close(fds[0]);
        const log_fd_raw = std.os.linux.open(pi_session_log, std.os.linux.O{
            .CREAT = true,
            .ACCMODE = .WRONLY,
            .APPEND = true,
        }, 0o644);
        const log_fd: isize = @bitCast(log_fd_raw);
        if (log_fd >= 0) {
            _ = std.os.linux.dup2(@intCast(log_fd), 1);
            _ = std.os.linux.dup2(@intCast(log_fd), 2);
        }
        const argv = [4:null]?[*:0]const u8{ pi_bin, "--mode", "rpc", null };
        _ = std.os.linux.execve(pi_bin, &argv, childEnvp());
        std.os.linux.exit(1);
    }

    // Parent: keep the write end open (never written), close the read end.
    _ = std.os.linux.close(fds[0]);
    pi_stdin_write_fd.store(fds[1], .seq_cst);
    if (std.Thread.spawn(.{}, piExitWatcher, .{@as(i32, @intCast(pid))})) |t| {
        t.detach();
    } else |_| {}
    std.log.info("pi rpc session spawned (pid {d}); transport pending KIP-35 open question 4", .{pid});
}
