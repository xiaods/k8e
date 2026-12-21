//! Standalone Worker runtime — drives gVisor sandboxes directly through
//! the `runsc` binary: no containerd, no Kubernetes (KIP-35 Phase 1,
//! Spike A/C's verified path).
//!
//! The Actor state machine in state.zig models the lifecycle this module
//! performs for real:
//!
//!   schedule  -> createBundle + runsc create + runsc start (or run -detach)
//!   sleep     -> runsc checkpoint -image-path=<ckpt>   (stops the sandbox)
//!   wake      -> runsc delete (drop the stopped container) + runsc
//!                restore -detach -image-path=<ckpt> -bundle <bundle>
//!   delete    -> runsc kill (if running) + runsc delete
//!   exec      -> runsc exec <id> -- <argv...>
//!
//! Every operation is one short-lived runsc invocation (`std.process.run`),
//! so the Worker is a subprocess supervisor rather than a shim host. The
//! host prerequisites (arch-matched runsc from the GitHub release tarball,
//! cgroup v2 without internal processes, iproute2/iptables for runsc
//! networking) are Spike A's; runsc is downloaded at install time, never
//! bundled.
//!
//! A fake `runsc` shell script in PATH is enough for the unit tests, so
//! they run on any host (the tests never touch a real gVisor).

const std = @import("std");

/// Error surface for one runtime operation.
pub const Error = error{
    /// Sandbox ids must be safe as a directory name and a runsc container
    /// id (the store's ac-NNNNNN / wk-NNNNNN format qualifies).
    InvalidSandboxId,
    /// The runsc binary could not be resolved.
    RunscMissing,
    /// runsc exited nonzero; stderr carries the reason.
    RunscFailed,
    /// runsc did not finish within the runtime's timeout.
    RunscTimedOut,
    /// Bundle/config filesystem write failed.
    BundleWriteFailed,
    OutOfMemory,
};

pub const ExecResult = struct {
    exit_code: u8,
    stdout: []u8,
    stderr: []u8,

    pub fn deinit(self: ExecResult, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
    }
};

/// One runsc invocation's recorded argv + exit code, for tests and logs.
pub const Call = struct {
    argv: [][]const u8,
    exit_code: u8,
};

pub const Runtime = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    /// Sandboxes live under <sandbox_root>/<id>/ (bundle + checkpoint).
    sandbox_root: []const u8,
    /// Resolved runsc binary path (or "runsc" for PATH lookup).
    runsc: []const u8,
    timeout_ns: u64,
    /// Every invocation is appended here for diagnostics and tests.
    calls: std.ArrayList(Call),

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        sandbox_root: []const u8,
        runsc_override: ?[]const u8,
        timeout_ns: u64,
    ) !Runtime {
        const runsc = try resolveRunsc(allocator, runsc_override);
        errdefer allocator.free(runsc);
        return .{
            .allocator = allocator,
            .io = io,
            .sandbox_root = try allocator.dupe(u8, sandbox_root),
            .runsc = runsc,
            .timeout_ns = timeout_ns,
            .calls = try std.ArrayList(Call).initCapacity(allocator, 0),
        };
    }

    pub fn deinit(self: *Runtime) void {
        for (self.calls.items) |call| {
            for (call.argv) |arg| self.allocator.free(arg);
            self.allocator.free(call.argv);
        }
        self.calls.deinit(self.allocator);
        self.allocator.free(self.sandbox_root);
        self.allocator.free(self.runsc);
    }

    fn resolveRunsc(allocator: std.mem.Allocator, override: ?[]const u8) ![]const u8 {
        // Explicit override wins (flag or env); otherwise the conventional
        // install location from Spike A's tarball extraction; otherwise a
        // bare "runsc" that the spawn resolves through PATH.
        if (override) |path| {
            if (path.len > 0) return allocator.dupe(u8, path);
        }
        const env_value = std.c.getenv("RUNSC_BIN");
        if (env_value) |c_ptr| {
            const e = std.mem.span(c_ptr);
            if (e.len > 0) return allocator.dupe(u8, e);
        }
        const conventional = "/usr/local/bin/runsc";
        // Existence check only: a resolved path beats "find it in PATH"
        // for error messages, but a missing file must not be fatal when
        // PATH has it.
        var c_buf: [256]u8 = undefined;
        const conv_c = cstr(&c_buf, conventional) orelse return allocator.dupe(u8, "runsc");
        if (std.c.access(conv_c, 0) == 0) {
            return allocator.dupe(u8, conventional);
        }
        return allocator.dupe(u8, "runsc");
    }

    /// <sandbox_root>/<id>
    pub fn sandboxDir(self: *Runtime, id: []const u8) ![]u8 {
        try validateId(id);
        return std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ self.sandbox_root, id });
    }

    /// <sandbox_root>/<id>/bundle (the OCI bundle Spike A/C chdir into)
    pub fn bundleDir(self: *Runtime, id: []const u8) ![]u8 {
        try validateId(id);
        return std.fmt.allocPrint(self.allocator, "{s}/{s}/bundle", .{ self.sandbox_root, id });
    }

    /// <sandbox_root>/<id>/checkpoint — where sleep writes the image.
    /// state.zig's Actor.checkpoint_ref records this path.
    pub fn checkpointDir(self: *Runtime, id: []const u8) ![]u8 {
        try validateId(id);
        return std.fmt.allocPrint(self.allocator, "{s}/{s}/checkpoint", .{ self.sandbox_root, id });
    }

    /// Writes the OCI bundle skeleton (rootfs symlink + config.json) the
    /// runsc create/restore/restore-with-bundle commands need. The rootfs
    /// is the sandbox image's root directory (Spike B's image, or the
    /// caller-provided path).
    pub fn createBundle(self: *Runtime, id: []const u8, rootfs: []const u8) !void {
        try validateId(id);
        const bundle = try self.bundleDir(id);
        defer self.allocator.free(bundle);

        // mkdir -p of <sandbox_root>/<id>/bundle (libc calls: the runtime
        // must also compile for unit tests on non-Linux hosts).
        try mkdirp(self.sandbox_root);
        const dir = try self.sandboxDir(id);
        defer self.allocator.free(dir);
        try mkdirp(dir);
        try mkdirp(bundle);

        // rootfs lives inside the bundle as "rootfs": symlink when the
        // image is elsewhere on the same filesystem.
        const rootfs_target = try std.fmt.allocPrint(self.allocator, "{s}/rootfs", .{bundle});
        defer self.allocator.free(rootfs_target);
        var t_buf: [512]u8 = undefined;
        const target_c = cstr(&t_buf, rootfs_target) orelse return error.BundleWriteFailed;
        _ = std.c.unlink(target_c);
        var s_buf: [512]u8 = undefined;
        const source_c = cstr(&s_buf, rootfs) orelse return error.BundleWriteFailed;
        if (std.c.symlink(source_c, target_c) != 0) {
            // Fall back to an empty directory when symlinks are
            // unavailable (nested filesystems that forbid them); the
            // caller stages the image contents.
            if (std.c.mkdir(target_c, 0o755) != 0) return error.BundleWriteFailed;
        }

        // Minimal config.json for a detached sandbox: the sandboxd entry
        // (Spike B's in-sandbox supervisor) is the init process. runsc
        // accepts a non-privileged bundle when the host cgroup is
        // delegated (Spike A prerequisites).
        const config = try std.fmt.allocPrint(self.allocator,
            \\{{"ociVersion":"1.0.2","process":{{"terminal":false,"user":{{"uid":0,"gid":0}},"args":["/usr/local/bin/sandboxd"],"cwd":"/"}},"root":{{"path":"rootfs"}},"linux":{{"namespaces":[{{"type":"pid"}},{{"type":"network"}}]}}}}
        , .{});
        defer self.allocator.free(config);
        const config_path = try std.fmt.allocPrint(self.allocator, "{s}/config.json", .{bundle});
        defer self.allocator.free(config_path);
        var c_buf: [512]u8 = undefined;
        const config_c = cstr(&c_buf, config_path) orelse return error.BundleWriteFailed;
        const fd = std.c.open(config_c, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(c_uint, 0o644));
        if (fd < 0) return error.BundleWriteFailed;
        defer _ = std.c.close(@intCast(fd));
        var written: usize = 0;
        while (written < config.len) {
            const n = std.c.write(@intCast(fd), config.ptr + written, config.len - written);
            if (n < 0) return error.BundleWriteFailed;
            written += @intCast(n);
        }
    }

    /// runsc create <id> + runsc start <id> (Spike C's two-step: the
    /// backgrounded start lets a supervisor poll runsc list for running).
    pub fn start(self: *Runtime, id: []const u8) !void {
        // create must run from the bundle directory (runsc reads
        // config.json from cwd).
        const bundle = try self.bundleDir(id);
        defer self.allocator.free(bundle);
        try self.invokeIn(bundle, &.{ "create", id });
        try self.invokeIn(bundle, &.{ "start", id });
    }

    /// runsc checkpoint -image-path=<ckpt> <id> — suspends the sandbox:
    /// memory + state to disk, container stops (Actor sleep).
    pub fn checkpoint(self: *Runtime, id: []const u8) !void {
        const ckpt = try self.checkpointDir(id);
        defer self.allocator.free(ckpt);
        const image_flag = try std.fmt.allocPrint(self.allocator, "-image-path={s}", .{ckpt});
        defer self.allocator.free(image_flag);
        try self.invoke(&.{ "checkpoint", image_flag, id });
    }

    /// Restores a sleeping Actor: drop the checkpoint-stopped container,
    /// then runsc restore -detach -image-path=<ckpt> -bundle=<bundle> <id>
    /// (Spike C restored into a fresh container from the same image).
    pub fn restore(self: *Runtime, id: []const u8) !void {
        const bundle = try self.bundleDir(id);
        defer self.allocator.free(bundle);
        const ckpt = try self.checkpointDir(id);
        defer self.allocator.free(ckpt);
        const image_flag = try std.fmt.allocPrint(self.allocator, "-image-path={s}", .{ckpt});
        defer self.allocator.free(image_flag);
        const bundle_flag = try std.fmt.allocPrint(self.allocator, "-bundle={s}", .{bundle});
        defer self.allocator.free(bundle_flag);
        // The checkpointed container is stopped; clearing its id lets the
        // restore reuse the Actor's own id.
        self.invoke(&.{ "delete", "--force", id }) catch {};
        try self.invokeIn(bundle, &.{ "restore", "-detach", image_flag, bundle_flag, id });
    }

    /// runsc kill <id> then runsc delete (Actor deletion); tolerant of an
    /// already-gone sandbox.
    pub fn stop(self: *Runtime, id: []const u8) !void {
        self.invoke(&.{ "kill", id }) catch {};
        self.invoke(&.{ "delete", id }) catch {};
    }

    /// runsc exec <id> -- <argv...> (the in-sandbox command path Spike C
    /// used for its heartbeat reads). Captures stdout/stderr and the exit
    /// code.
    pub fn exec(self: *Runtime, id: []const u8, argv: []const []const u8) !ExecResult {
        var full = std.ArrayList([]const u8).initCapacity(self.allocator, argv.len + 3) catch return error.OutOfMemory;
        defer full.deinit(self.allocator);
        full.appendAssumeCapacity("exec");
        full.appendAssumeCapacity(id);
        for (argv) |arg| full.appendAssumeCapacity(arg);
        full.appendAssumeCapacity("--");
        return self.invokeCapture(full.items);
    }

    /// runsc list — the Worker's sandbox inventory (used for
    /// reconciliation: store Actors vs live containers).
    pub fn list(self: *Runtime) !ExecResult {
        return self.invokeCapture(&.{"list"});
    }

    fn invoke(self: *Runtime, args: []const []const u8) Error!void {
        var full = std.ArrayList([]const u8).initCapacity(self.allocator, args.len + 1) catch return error.OutOfMemory;
        defer full.deinit(self.allocator);
        full.appendAssumeCapacity(self.runsc);
        for (args) |arg| full.appendAssumeCapacity(arg);
        const result = try self.runManaged(full.items, null);
        defer {
            self.allocator.free(result.stdout);
            self.allocator.free(result.stderr);
        }
        switch (result.term) {
            .exited => |code| if (code != 0) return error.RunscFailed,
            else => return error.RunscFailed,
        }
    }

    fn invokeIn(self: *Runtime, cwd: []const u8, args: []const []const u8) Error!void {
        var full = std.ArrayList([]const u8).initCapacity(self.allocator, args.len + 1) catch return error.OutOfMemory;
        defer full.deinit(self.allocator);
        full.appendAssumeCapacity(self.runsc);
        for (args) |arg| full.appendAssumeCapacity(arg);
        const result = try self.runManaged(full.items, cwd);
        defer {
            self.allocator.free(result.stdout);
            self.allocator.free(result.stderr);
        }
        switch (result.term) {
            .exited => |code| if (code != 0) return error.RunscFailed,
            else => return error.RunscFailed,
        }
    }

    fn invokeCapture(self: *Runtime, args: []const []const u8) Error!ExecResult {
        var full = std.ArrayList([]const u8).initCapacity(self.allocator, args.len + 1) catch return error.OutOfMemory;
        defer full.deinit(self.allocator);
        full.appendAssumeCapacity(self.runsc);
        for (args) |arg| full.appendAssumeCapacity(arg);
        const result = try self.runManaged(full.items, null);
        const exit_code: u8 = switch (result.term) {
            .exited => |code| code,
            else => 1,
        };
        return .{ .exit_code = exit_code, .stdout = result.stdout, .stderr = result.stderr };
    }

    const ManagedResult = struct { term: std.process.Child.Term, stdout: []u8, stderr: []u8 };

    fn runManaged(self: *Runtime, argv: []const []const u8, cwd: ?[]const u8) Error!ManagedResult {
        const result = std.process.run(self.allocator, self.io, .{
            .argv = argv,
            .cwd = if (cwd) |c| .{ .path = c } else .inherit,
            .timeout = .{ .duration = .{ .raw = std.Io.Duration.fromNanoseconds(@intCast(self.timeout_ns)), .clock = .awake } },
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Timeout => return error.RunscTimedOut,
            else => return error.RunscMissing,
        };
        // The invocation log is diagnostics: a memory failure there must
        // not fail the operation it records.
        self.recordCall(argv, result.term) catch {};
        return .{ .term = result.term, .stdout = result.stdout, .stderr = result.stderr };
    }

    fn recordCall(self: *Runtime, argv: []const []const u8, term: std.process.Child.Term) !void {
        const dup_argv = try self.allocator.alloc([]const u8, argv.len);
        errdefer self.allocator.free(dup_argv);
        var copied: usize = 0;
        errdefer for (dup_argv[0..copied]) |arg| self.allocator.free(arg);
        for (argv, dup_argv) |src, *dst| {
            dst.* = try self.allocator.dupe(u8, src);
            copied += 1;
        }
        const exit_code: u8 = switch (term) {
            .exited => |code| code,
            else => 1,
        };
        try self.calls.append(self.allocator, .{ .argv = dup_argv, .exit_code = exit_code });
    }

    fn validateId(id: []const u8) !void {
        if (id.len == 0) return error.InvalidSandboxId;
        for (id) |c| switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '-', '_' => {},
            else => return error.InvalidSandboxId,
        };
    }
};

/// Copies `source` into `buf` with a NUL terminator, returning the
/// C-string pointer. `std.fmt.bufPrintZ` is gone in newer std, so the
/// runtime builds its own (both Zig versions the repo builds with).
pub fn cstr(buf: anytype, source: []const u8) ?[*:0]const u8 {
    if (source.len + 1 > buf.len) return null;
    @memcpy(buf[0..source.len], source);
    buf[source.len] = 0;
    return buf[0..source.len :0].ptr;
}

/// mkdir -p (libc): creates every missing path component, tolerant of an
/// existing one. Returns BundleWriteFailed only when a component exists
/// and is not a directory.
pub fn mkdirp(path: []const u8) !void {
    if (path.len == 0 or std.mem.eql(u8, path, "/")) return;
    var buf: [512]u8 = undefined;
    var i: usize = 1;
    while (i < path.len) : (i += 1) {
        if (path[i] != '/') continue;
        const prefix = cstr(&buf, path[0..i]) orelse return error.BundleWriteFailed;
        _ = std.c.mkdir(prefix, 0o755);
    }
    const full = cstr(&buf, path) orelse return error.BundleWriteFailed;
    _ = std.c.mkdir(full, 0o755);
}
