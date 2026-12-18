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
//!    question 4 in KIP-35 and lands with the workbench round-trip.
//!
//! Both are skipped (debug log, no error) when the binary is absent, so
//! images without the agent stack keep booting unchanged.

const std = @import("std");

const loopx_bin = "/usr/local/bin/loopx";
const pi_bin = "/usr/bin/pi"; // NodeSource npm prefix is /usr, not /usr/local
const pi_session_log = "/workspace/.pi-session.log";
const workbench_port: u16 = 8796;

/// Write end of the pi session's stdin pipe. Never written and never
/// closed: pi idles at its RPC loop until a transport lands, and a closed
/// stdin would end the session.
var pi_stdin_write_fd: i32 = -1;

const child_envp = [_:null]?[*:0]const u8{
    "PATH=/workspace/.venv/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
    "HOME=/root",
    "VIRTUAL_ENV=/workspace/.venv",
};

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
    const port = std.fmt.bufPrintZ(&port_buf, "{d}", .{workbench_port}) catch unreachable;

    const pid = std.os.linux.fork();
    if (pid == 0) {
        const argv = [6:null]?[*:0]const u8{ loopx_bin, "workbench", "start", "--port", port, null };
        _ = std.os.linux.execve(loopx_bin, &argv, &child_envp);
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
    if (pi_stdin_write_fd >= 0) return; // already spawned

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
        _ = std.os.linux.execve(pi_bin, &argv, &child_envp);
        std.os.linux.exit(1);
    }

    // Parent: keep the write end open (never written), close the read end.
    _ = std.os.linux.close(fds[0]);
    pi_stdin_write_fd = fds[1];
    std.log.info("pi rpc session spawned (pid {d}); transport pending KIP-35 open question 4", .{pid});
}
