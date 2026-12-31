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
//!   exec      -> runsc exec <id> <argv...>  (helper surface: the Actor
//!                HTTP routes do not expose exec; it is the driver
//!                primitive for the reconciliation/heartbeat work)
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

/// The workbench token's minimum length: a K8E_SANDBOX_WORKBENCH_TOKEN
/// shorter than this is treated as unset (no Bearer header on proxied
/// /w/{id}/ requests) instead of trusted.
const min_workbench_token_len = 16;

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

/// One runsc invocation's recorded argv + outcome, for tests and logs.
/// `result` uses explicit failure kinds rather than invented exit codes:
/// a timeout or a spawn failure never exited, so it has no exit code.
pub const Call = struct {
    argv: [][]const u8,
    result: Result,

    pub const Result = union(enum) {
        exited: u8,
        signal,
        timed_out,
        spawn_failed,
    };
};

/// Blocking lock over std.atomic.Mutex, spin + yield: the repo's Zig
/// 0.17.1 std exposes no portable blocking Mutex for this use (std.Io
/// needs an Io instance; the spin+yield shape mirrors state.StoreLock).
/// Held only around the short append to `calls`, never while a
/// subprocess runs.
const Lock = struct {
    state: std.atomic.Mutex = .unlocked,

    fn lock(self: *Lock) void {
        while (!self.state.tryLock()) {
            std.Thread.yield() catch {};
        }
    }

    fn unlock(self: *Lock) void {
        self.state.unlock();
    }
};

pub const StopOutcome = enum { gone, present };

pub const WorkbenchResponse = struct {
    status: []const u8,
    body: []u8,
    /// Upstream Content-Type copied out of the capture; "" when the
    /// workbench sent none (or on a transport failure).
    content_type: []const u8 = "",
    /// Allocations backing `status`/`content_type` when they are not
    /// static strings; freed by deinit (or transferred to the HTTP
    /// Response, whose owner frees them).
    status_alloc: ?[]u8 = null,
    content_type_alloc: ?[]u8 = null,
    /// Upstream Content-Length for HEAD responses (the body is empty,
    /// but the representation length is meaningful); null otherwise.
    content_length: ?u64 = null,
    /// Redirect destination, already rewritten as a proxy path when
    /// set; caller-owned and transferred to the HTTP Response.
    location: ?[]u8 = null,

    pub fn deinit(self: WorkbenchResponse, allocator: std.mem.Allocator) void {
        allocator.free(self.body);
        if (self.status_alloc) |s| allocator.free(s);
        if (self.content_type_alloc) |c| allocator.free(c);
        if (self.location) |l| allocator.free(l);
    }
};

pub const Container = struct { id: []const u8, state: []const u8 };

/// Maps a numeric HTTP status code to its reason phrase — the shared
/// WorkbenchResponse.status contract, so both workbench proxies
/// (standalone runsc exec and cluster pod network) present the same
/// status-line shape. Common codes map to their phrases as static
/// strings; any other valid code keeps its numeric value (a bare code
/// is a legal HTTP status line) in a caller-owned allocation.
pub fn statusPhraseFromCode(allocator: std.mem.Allocator, code: []const u8, alloc_out: *?[]u8) ![]const u8 {
    const known = [_]struct { code: []const u8, status: []const u8 }{
        .{ .code = "100", .status = "100 Continue" },
        .{ .code = "101", .status = "101 Switching Protocols" },
        .{ .code = "200", .status = "200 OK" },
        .{ .code = "201", .status = "201 Created" },
        .{ .code = "202", .status = "202 Accepted" },
        .{ .code = "204", .status = "204 No Content" },
        .{ .code = "301", .status = "301 Moved Permanently" },
        .{ .code = "302", .status = "302 Found" },
        .{ .code = "400", .status = "400 Bad Request" },
        .{ .code = "401", .status = "401 Unauthorized" },
        .{ .code = "403", .status = "403 Forbidden" },
        .{ .code = "404", .status = "404 Not Found" },
        .{ .code = "405", .status = "405 Method Not Allowed" },
        .{ .code = "409", .status = "409 Conflict" },
        .{ .code = "422", .status = "422 Unprocessable Content" },
        .{ .code = "429", .status = "429 Too Many Requests" },
        .{ .code = "500", .status = "500 Internal Server Error" },
        .{ .code = "502", .status = "502 Bad Gateway" },
        .{ .code = "503", .status = "503 Service Unavailable" },
    };
    for (known) |entry| {
        if (std.mem.eql(u8, code, entry.code)) return entry.status;
    }
    const owned = try std.fmt.allocPrint(allocator, "{s}", .{code});
    alloc_out.* = owned;
    return owned;
}

/// The Worker seam both runtimes implement (KIP-35 D4): the Actor
/// lifecycle operations the core service performs, as a vtable so the
/// routes, warm pool, and reconciliation drive either the standalone
/// runsc driver (Runtime) or the cluster driver (ClusterRuntime)
/// without knowing which one is attached. Types from Runtime
/// (StopOutcome, Container, WorkbenchResponse) are the shared contract.
/// The inventory's state words share runsc's vocabulary (lowercase:
/// "running", "stopped", ...) — the cluster backend normalizes Pod
/// phases into it, so reconciliation classifies both backends the same
/// way.
pub const Backend = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        createBundle: *const fn (ctx: *anyopaque, id: []const u8, rootfs: []const u8) anyerror!void,
        start: *const fn (ctx: *anyopaque, id: []const u8) anyerror!void,
        stop: *const fn (ctx: *anyopaque, id: []const u8) anyerror!StopOutcome,
        removeSandboxFiles: *const fn (ctx: *anyopaque, id: []const u8) void,
        listSandboxes: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) anyerror![]Container,
        checkpoint: *const fn (ctx: *anyopaque, id: []const u8) anyerror!void,
        restore: *const fn (ctx: *anyopaque, id: []const u8) anyerror!void,
        checkpointDir: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, id: []const u8) anyerror![]u8,
        workbenchRequest: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, id: []const u8, method: []const u8, path: []const u8, body: []const u8) anyerror!WorkbenchResponse,
        /// Same as workbenchRequest, plus an out-parameter that records the
        /// upstream HTTP status as soon as it is parsed — even if copying the
        /// status phrase, Content-Type or body fails afterwards. 0 when no
        /// valid status was observed.
        workbenchRequestObserved: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, id: []const u8, method: []const u8, path: []const u8, body: []const u8, observed_code: ?*u16) anyerror!WorkbenchResponse,
    };

    pub fn createBundle(self: Backend, id: []const u8, rootfs: []const u8) !void {
        return self.vtable.createBundle(self.ctx, id, rootfs);
    }
    pub fn start(self: Backend, id: []const u8) !void {
        return self.vtable.start(self.ctx, id);
    }
    pub fn stop(self: Backend, id: []const u8) !StopOutcome {
        return self.vtable.stop(self.ctx, id);
    }
    pub fn removeSandboxFiles(self: Backend, id: []const u8) void {
        return self.vtable.removeSandboxFiles(self.ctx, id);
    }
    pub fn listSandboxes(self: Backend, allocator: std.mem.Allocator) ![]Container {
        return self.vtable.listSandboxes(self.ctx, allocator);
    }
    pub fn checkpoint(self: Backend, id: []const u8) !void {
        return self.vtable.checkpoint(self.ctx, id);
    }
    pub fn restore(self: Backend, id: []const u8) !void {
        return self.vtable.restore(self.ctx, id);
    }
    /// The canonical checkpoint directory for one Actor (the clone
    /// route's copy source/destination). Caller frees.
    pub fn checkpointDir(self: Backend, allocator: std.mem.Allocator, id: []const u8) ![]u8 {
        return self.vtable.checkpointDir(self.ctx, allocator, id);
    }
    pub fn workbenchRequest(self: Backend, allocator: std.mem.Allocator, id: []const u8, method: []const u8, path: []const u8, body: []const u8) !WorkbenchResponse {
        return self.workbenchRequestObserved(allocator, id, method, path, body, null);
    }
    pub fn workbenchRequestObserved(self: Backend, allocator: std.mem.Allocator, id: []const u8, method: []const u8, path: []const u8, body: []const u8, observed_code: ?*u16) !WorkbenchResponse {
        return self.vtable.workbenchRequestObserved(self.ctx, allocator, id, method, path, body, observed_code);
    }
};

pub const Runtime = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    /// Sandboxes live under <sandbox_root>/<id>/ (bundle + checkpoint).
    sandbox_root: []const u8,
    /// Resolved runsc binary path (or "runsc" for PATH lookup).
    runsc: []const u8,
    timeout_ns: u64,
    /// The sandbox image's workbench token (LOOPX_WORKBENCH_TOKEN): the
    /// /w/{id}/ proxy presents it as the Bearer credential so the
    /// embedded workbench accepts proxied requests. Read from the core
    /// service's environment at init; null disables the header (a
    /// workbench that trusts loopback still answers). Alpha model: one
    /// image-level shared token — every sandbox built from the image
    /// carries it, so a leak opens the workbench of every sandbox that
    /// can reach :8796. The image registry must stay private and :8796
    /// must stay pod-internal; per-sandbox tokens are the cluster-GA
    /// hardening item.
    workbench_token: ?[]const u8 = null,
    /// Every invocation is appended here for diagnostics and tests.
    calls: std.ArrayList(Call),
    /// Guards `calls` appends: the server shares one Runtime across
    /// detached request threads, so completions can append concurrently.
    calls_mutex: Lock = .{},

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        sandbox_root: []const u8,
        runsc_override: ?[]const u8,
        timeout_ns: u64,
    ) !Runtime {
        const runsc = try resolveRunsc(allocator, runsc_override);
        errdefer allocator.free(runsc);
        var workbench_token: ?[]const u8 = null;
        if (std.c.getenv("K8E_SANDBOX_WORKBENCH_TOKEN")) |tok| {
            const t = std.mem.sliceTo(tok, 0);
            if (t.len >= min_workbench_token_len) workbench_token = try allocator.dupe(u8, t);
        }
        // The struct literal below can still fail (sandbox_root dupe,
        // calls capacity): release the token on those paths too.
        errdefer if (workbench_token) |tok| allocator.free(tok);
        return .{
            .allocator = allocator,
            .io = io,
            .sandbox_root = try allocator.dupe(u8, sandbox_root),
            .runsc = runsc,
            .timeout_ns = timeout_ns,
            .workbench_token = workbench_token,
            .calls = try std.ArrayList(Call).initCapacity(allocator, 0),
        };
    }

    pub fn deinit(self: *Runtime) void {
        self.calls_mutex.lock();
        defer self.calls_mutex.unlock();
        for (self.calls.items) |call| {
            for (call.argv) |arg| self.allocator.free(arg);
            self.allocator.free(call.argv);
        }
        self.calls.deinit(self.allocator);
        self.allocator.free(self.sandbox_root);
        self.allocator.free(self.runsc);
        if (self.workbench_token) |tok| self.allocator.free(tok);
    }

    /// The Backend view of this runtime: what the routes, warm pool,
    /// and reconciliation drive (KIP-35 D4's one-seam-two-backends).
    /// The vtable thunks cast ctx back to *Runtime; the caller keeps
    /// the Runtime alive for the Backend's lifetime.
    pub fn backend(self: *Runtime) Backend {
        return .{ .ctx = self, .vtable = &.{
            .createBundle = createBundleThunk,
            .start = startThunk,
            .stop = stopThunk,
            .removeSandboxFiles = removeSandboxFilesThunk,
            .listSandboxes = listSandboxesThunk,
            .checkpoint = checkpointThunk,
            .restore = restoreThunk,
            .checkpointDir = checkpointDirThunk,
            .workbenchRequest = workbenchRequestThunk,
            .workbenchRequestObserved = workbenchRequestObservedThunk,
        } };
    }

    fn createBundleThunk(ctx: *anyopaque, id: []const u8, rootfs: []const u8) anyerror!void {
        const self: *Runtime = @ptrCast(@alignCast(ctx));
        return self.createBundle(id, rootfs);
    }
    fn startThunk(ctx: *anyopaque, id: []const u8) anyerror!void {
        const self: *Runtime = @ptrCast(@alignCast(ctx));
        return self.start(id);
    }
    fn stopThunk(ctx: *anyopaque, id: []const u8) anyerror!StopOutcome {
        const self: *Runtime = @ptrCast(@alignCast(ctx));
        return self.stop(id);
    }
    fn removeSandboxFilesThunk(ctx: *anyopaque, id: []const u8) void {
        const self: *Runtime = @ptrCast(@alignCast(ctx));
        return self.removeSandboxFiles(id);
    }
    fn listSandboxesThunk(ctx: *anyopaque, allocator: std.mem.Allocator) anyerror![]Container {
        const self: *Runtime = @ptrCast(@alignCast(ctx));
        return self.listSandboxesAlloc(allocator);
    }
    fn checkpointThunk(ctx: *anyopaque, id: []const u8) anyerror!void {
        const self: *Runtime = @ptrCast(@alignCast(ctx));
        return self.checkpoint(id);
    }
    fn restoreThunk(ctx: *anyopaque, id: []const u8) anyerror!void {
        const self: *Runtime = @ptrCast(@alignCast(ctx));
        return self.restore(id);
    }
    fn checkpointDirThunk(ctx: *anyopaque, allocator: std.mem.Allocator, id: []const u8) anyerror![]u8 {
        _ = allocator;
        const self: *Runtime = @ptrCast(@alignCast(ctx));
        return self.checkpointDir(id);
    }
    fn workbenchRequestThunk(ctx: *anyopaque, allocator: std.mem.Allocator, id: []const u8, method: []const u8, path: []const u8, body: []const u8) anyerror!WorkbenchResponse {
        const self: *Runtime = @ptrCast(@alignCast(ctx));
        return self.workbenchRequestObserved(allocator, id, method, path, body, null);
    }
    fn workbenchRequestObservedThunk(ctx: *anyopaque, allocator: std.mem.Allocator, id: []const u8, method: []const u8, path: []const u8, body: []const u8, observed_code: ?*u16) anyerror!WorkbenchResponse {
        const self: *Runtime = @ptrCast(@alignCast(ctx));
        return self.workbenchRequestObserved(allocator, id, method, path, body, observed_code);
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
        //
        // The process env carries the workbench token: sandboxd reads
        // LOOPX_WORKBENCH_TOKEN from its own environ and forwards it to
        // the supervised workbench, so the /w/{id}/ proxy and the
        // workbench share the credential WITHOUT it living in the image
        // config (every image reader would see a build-arg value; the
        // env reaches only this one sandbox's PID 1). The fixed entries
        // mirror the image's own PATH/HOME/VIRTUAL_ENV.
        const env_json = if (self.workbench_token) |tok| blk: {
            // The token is 48-hex by construction; still, refuse to
            // embed anything JSON-hostile rather than produce a config
            // the runtime rejects at create time.
            for (tok) |ch| {
                if (ch == '"' or ch == '\\' or ch < 0x20) return error.BundleWriteFailed;
            }
            break :blk try std.fmt.allocPrint(self.allocator, ",\"env\":[\"LOOPX_WORKBENCH_TOKEN={s}\",\"PATH=/workspace/.venv/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\",\"HOME=/home/node\",\"VIRTUAL_ENV=/workspace/.venv\"]", .{tok});
        } else try self.allocator.dupe(u8, "");
        defer self.allocator.free(env_json);
        const config = try std.fmt.allocPrint(self.allocator,
            \\{{"ociVersion":"1.0.2","process":{{"terminal":false,"user":{{"uid":0,"gid":0}},"args":["/usr/local/bin/sandboxd"],"cwd":"/"{s}}},"root":{{"path":"rootfs"}},"linux":{{"namespaces":[{{"type":"pid"}},{{"type":"network"}}]}}}}
        , .{env_json});
        defer self.allocator.free(config);
        const config_path = try std.fmt.allocPrint(self.allocator, "{s}/config.json", .{bundle});
        defer self.allocator.free(config_path);
        var c_buf: [512]u8 = undefined;
        const config_c = cstr(&c_buf, config_path) orelse return error.BundleWriteFailed;
        // 0o600, not 0o644: the config carries the workbench token when one
        // is configured — owner read is enough (runsc and the tests read it
        // back as the same user), so the credential must not be world-readable
        // on the host.
        const fd = std.c.open(config_c, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(c_uint, 0o600));
        if (fd < 0) return error.BundleWriteFailed;
        defer _ = std.c.close(@intCast(fd));
        // The open mode applies only at creation: a config.json left by an
        // earlier build (e.g. the pre-fix 0o644 bundles) keeps its mode —
        // force 0o600 before the token lands.
        _ = std.c.fchmod(@intCast(fd), @as(std.c.mode_t, 0o600));
        var written: usize = 0;
        while (written < config.len) {
            const n = std.c.write(@intCast(fd), config.ptr + written, config.len - written);
            if (n < 0) return error.BundleWriteFailed;
            written += @intCast(n);
        }
    }

    /// runsc create <id> + runsc start <id> (Spike C's two-step: the
    /// backgrounded start lets a supervisor poll runsc list for running).
    /// If create succeeded but start did not, the created container is
    /// deleted so no runtime resource outlives its Actor; the original
    /// start error is returned and a failed cleanup is recorded in the
    /// invocation log rather than masking it.
    pub fn start(self: *Runtime, id: []const u8) !void {
        // create must run from the bundle directory (runsc reads
        // config.json from cwd).
        const bundle = try self.bundleDir(id);
        defer self.allocator.free(bundle);
        try self.invokeIn(bundle, &.{ "create", id });
        self.invokeIn(bundle, &.{ "start", id }) catch |err| {
            self.invoke(&.{ "delete", id }) catch {};
            return err;
        };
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

    /// What stop() observed about the container: `gone` when runsc list
    /// confirms no container with this id remains, `present` when one
    /// still shows (or could not be verified). Only .gone licenses the
    /// caller to drop the Actor record: with .present the live sandbox
    /// must stay tracked.
    /// runsc kill <id> then runsc delete (Actor deletion); tolerant of an
    /// already-absent container. The kill and delete invocations are best
    /// effort — the deciding evidence is `runsc list`: a container that
    /// still lists (or a list that cannot run) answers .present so the
    /// caller keeps the Actor record and answers 502 instead of
    /// acknowledging a deletion that did not happen. Once the container
    /// is confirmed gone, the Actor-owned files (bundle + checkpoint)
    /// under <sandbox_root>/<id> are removed; incomplete removal is
    /// logged and left for reconciliation rather than blocking the
    /// delete.
    pub fn stop(self: *Runtime, id: []const u8) !StopOutcome {
        self.invoke(&.{ "kill", id }) catch {};
        self.invoke(&.{ "delete", id }) catch {};
        if (try self.containerExists(id)) return .present;
        self.removeSandboxFiles(id);
        return .gone;
    }

    /// runsc exec <id> <argv...> (the in-sandbox command path Spike C used
    /// for its heartbeat reads). Captures stdout/stderr and the exit code.
    pub fn exec(self: *Runtime, id: []const u8, argv: []const []const u8) !ExecResult {
        var full = std.ArrayList([]const u8).initCapacity(self.allocator, argv.len + 2) catch return error.OutOfMemory;
        defer full.deinit(self.allocator);
        full.appendAssumeCapacity("exec");
        full.appendAssumeCapacity(id);
        for (argv) |arg| full.appendAssumeCapacity(arg);
        return self.invokeCapture(full.items);
    }

    /// Proxies one HTTP request to the sandbox's embedded LoopX
    /// Workbench (KIP-35 D2): runsc exec + an in-sandbox curl to
    /// localhost:8796, the port the workbench supervises (sandboxd's
    /// agent.zig). `method`/`path`/`body` come from the core service's
    /// /w/{id}/... route; the workbench sees the path after /w/{id}.
    /// The response is the workbench's body; the caller owns it. A
    /// non-2xx from curl still returns the body (the proxy is
    /// transparent); only transport failures are errors.
    pub fn workbenchRequest(
        self: *Runtime,
        id: []const u8,
        method: []const u8,
        path: []const u8,
        body: []const u8,
    ) !WorkbenchResponse {
        return self.workbenchRequestObserved(self.allocator, id, method, path, body, null);
    }

    /// Same as workbenchRequest, but reports the parsed upstream HTTP code
    /// through `observed_code` before any response-buffer allocation: a
    /// later OutOfMemory copying status, Content-Type or body must not erase
    /// the fact that the workbench already answered (and may have accepted).
    pub fn workbenchRequestObserved(
        self: *Runtime,
        allocator: std.mem.Allocator,
        id: []const u8,
        method: []const u8,
        path: []const u8,
        body: []const u8,
        observed_code: ?*u16,
    ) !WorkbenchResponse {
        _ = allocator;
        if (observed_code) |o| o.* = 0;
        // curl writes the response body plus a "\n<code> <type>" suffix
        // to stdout (see --write-out below). A GET has no body (-X with
        // a body on GET is what the workbench rejects).
        // 11 fixed entries + the optional -H pair + the optional
        // --data-raw pair = 15 max.
        var argv = std.ArrayList([]const u8).initCapacity(self.allocator, 15) catch return error.OutOfMemory;
        defer argv.deinit(self.allocator);
        argv.appendAssumeCapacity("exec");
        argv.appendAssumeCapacity(id);
        argv.appendAssumeCapacity("/usr/bin/curl");
        argv.appendAssumeCapacity("-s");
        argv.appendAssumeCapacity("-o");
        argv.appendAssumeCapacity("-");
        // A newline separator precedes the suffix so the parser removes
        // only that separator and preserves any trailing newline that
        // belongs to the body itself (and handles an empty 204 body).
        const write_out = try std.fmt.allocPrint(self.allocator, "\n%{{http_code}} %{{content_type}}", .{});
        defer self.allocator.free(write_out);
        argv.appendAssumeCapacity("--write-out");
        argv.appendAssumeCapacity(write_out);
        argv.appendAssumeCapacity("-X");
        argv.appendAssumeCapacity(method);
        // The embedded workbench's Bearer credential (the image ENV
        // sets the same value). Alpha model: one image-level shared
        // token — a leak opens the workbench of every sandbox that can
        // reach :8796, so the image registry must stay private and
        // :8796 must stay pod-internal (per-sandbox tokens are the
        // cluster-GA item). Allocated at
        // function scope: a block-scoped defer would free the header
        // before the child exec reads it (0xAA in the argv log).
        const wb_header: ?[]u8 = if (self.workbench_token) |tok|
            try std.fmt.allocPrint(self.allocator, "Authorization: Bearer {s}", .{tok})
        else
            null;
        defer if (wb_header) |h| self.allocator.free(h);
        if (wb_header) |h| {
            argv.appendAssumeCapacity("-H");
            argv.appendAssumeCapacity(h);
        }
        if (body.len > 0) {
            // --data-raw, not --data-binary: the latter interprets a
            // leading '@' as a file reference inside the sandbox, which
            // would turn literal body bytes into a file read by curl.
            argv.appendAssumeCapacity("--data-raw");
            argv.appendAssumeCapacity(body);
        }
        const url = try std.fmt.allocPrint(self.allocator, "http://127.0.0.1:8796{s}", .{path});
        defer self.allocator.free(url);
        argv.appendAssumeCapacity(url);
        // Record a redacted argv: the shared call history must not retain
        // the request URL/query or body outside the sandbox.
        const recorded = [_][]const u8{ self.runsc, "exec", id, "curl", "<redacted>" };
        const result = try self.invokeCaptureRecorded(argv.items, &recorded);
        // stderr is this function's scratch on every path; only the
        // stdout-derived body (copied below) transfers to the caller.
        defer self.allocator.free(result.stderr);
        defer self.allocator.free(result.stdout);

        // curl's -w suffix follows a separator newline: the last line is
        // "<code> <content_type>". Only a valid numeric upstream status
        // (100-599) is preserved; anything else is a transport failure
        // and answers 502 with the full capture as the body.
        var body_slice: []const u8 = result.stdout;
        var status: []const u8 = "502 Bad Gateway";
        var status_alloc: ?[]u8 = null;
        var content_type: []const u8 = "";
        var content_type_alloc: ?[]u8 = null;
        // Function-scope cleanup: inner-block errdefers would be popped
        // at block exit and miss a later failure (e.g. the body dupe
        // below). On success these never fire — ownership of both
        // allocations transfers to the caller with the response.
        errdefer if (status_alloc) |s| self.allocator.free(s);
        errdefer if (content_type_alloc) |c| self.allocator.free(c);
        const suffix_split = std.mem.lastIndexOfScalar(u8, result.stdout, '\n');
        const suffix = if (suffix_split) |split|
            std.mem.trim(u8, result.stdout[split + 1 ..], " \r\n")
        else
            "";
        const space = std.mem.indexOfScalar(u8, suffix, ' ') orelse suffix.len;
        const code = suffix[0..space];
        const valid_code = validHttpCode(code);
        // Curl can exit nonzero (e.g. 18 on a truncated body) after the
        // workbench already sent a 200 status line. Record any valid status
        // before the exit-code gate and before the fallible copies below,
        // so a buffering/transport error is not mistaken for a failed
        // delivery; body and status-phrase handling stay behind the gate.
        if (observed_code) |o| {
            o.* = if (valid_code) (std.fmt.parseInt(u16, code, 10) catch 0) else 0;
        }
        if (result.exit_code == 0 and valid_code) {
            if (suffix_split) |split| {
                body_slice = result.stdout[0..split];
                status = try self.statusFromCode(code, &status_alloc);
                const ct = std.mem.trim(u8, suffix[space..], " \r\n");
                if (ct.len > 0) {
                    content_type_alloc = try self.allocator.dupe(u8, ct);
                    content_type = content_type_alloc.?;
                }
            }
        }
        // Independently owned body: callers free exactly this allocation,
        // never a shortened slice of the stdout capture.
        const body_out = try self.allocator.dupe(u8, body_slice);
        return .{
            .status = status,
            .body = body_out,
            .content_type = content_type,
            .status_alloc = status_alloc,
            .content_type_alloc = content_type_alloc,
        };
    }

    fn validHttpCode(code: []const u8) bool {
        if (code.len != 3) return false;
        for (code) |ch| {
            if (ch < '0' or ch > '9') return false;
        }
        const n = std.fmt.parseInt(u16, code, 10) catch return false;
        return n >= 100 and n <= 599;
    }

    fn statusFromCode(self: *Runtime, code: []const u8, alloc_out: *?[]u8) ![]const u8 {
        return statusPhraseFromCode(self.allocator, code, alloc_out);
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
        const result = try self.runManaged(full.items, null, null);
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
        const result = try self.runManaged(full.items, cwd, null);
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
        return self.invokeCaptureRecorded(args, null);
    }

    /// invokeCapture with the argv recorded in the call history replaced
    /// by `recorded` (null records the real argv): the workbench proxy
    /// passes a redacted shape so request data stays out of the history.
    fn invokeCaptureRecorded(self: *Runtime, args: []const []const u8, recorded: ?[]const []const u8) Error!ExecResult {
        var full = std.ArrayList([]const u8).initCapacity(self.allocator, args.len + 1) catch return error.OutOfMemory;
        defer full.deinit(self.allocator);
        full.appendAssumeCapacity(self.runsc);
        for (args) |arg| full.appendAssumeCapacity(arg);
        const result = try self.runManaged(full.items, null, recorded);
        const exit_code: u8 = switch (result.term) {
            .exited => |code| code,
            else => 1,
        };
        return .{ .exit_code = exit_code, .stdout = result.stdout, .stderr = result.stderr };
    }

    /// Parses `runsc list` for one container id: the authoritative
    /// existence check used by stop to decide whether a deletion really
    /// happened. A failed list cannot verify anything and answers
    /// RunscFailed — an empty stdout off a broken runsc must never read
    /// as "container gone".
    /// One row of `runsc list`: the container id and runsc's own status
    /// word for it. Owned by the caller.
    /// `runsc list` — the Worker's sandbox inventory, the ground truth
    /// reconciliation compares the Actor state machine against. Rows are
    /// `<id> <pid> <status> ...` (Spike C greps field 1 and awk's field
    /// 3); anything too short to carry both is skipped. A failing list
    /// is RunscFailed — reconciliation must never read silence as "no
    /// containers".
    pub fn listSandboxes(self: *Runtime) Error![]Container {
        return self.listSandboxesAlloc(self.allocator);
    }

    /// listSandboxes with the caller's allocator: the Backend vtable's
    /// inventory shape — rows are allocated and released with the same
    /// allocator the caller passes (freeContainersAlloc).
    pub fn listSandboxesAlloc(self: *Runtime, allocator: std.mem.Allocator) Error![]Container {
        const result = try self.invokeCapture(&.{"list"});
        defer result.deinit(self.allocator);
        if (result.exit_code != 0) return error.RunscFailed;
        var rows = std.ArrayList(Container).initCapacity(allocator, 0) catch return error.OutOfMemory;
        defer rows.deinit(allocator);
        // A failed dupe, append or toOwnedSlice must release the strings
        // of every row already built: rows.deinit frees only the backing
        // array, and freeContainers is the success-path release.
        errdefer for (rows.items) |built| {
            allocator.free(built.id);
            allocator.free(built.state);
        };
        var it = std.mem.splitScalar(u8, result.stdout, '\n');
        while (it.next()) |line| {
            var fields = std.mem.tokenizeAny(u8, line, " \t");
            const id = fields.next() orelse continue;
            const pid = fields.next() orelse continue;
            // Real `runsc list` prints an "ID PID STATUS" header row —
            // its three tokens would parse as a phantom container, so
            // skip it by its first two tokens before allocating.
            if (std.mem.eql(u8, id, "ID") and std.mem.eql(u8, pid, "PID")) continue;
            const state = fields.next() orelse continue;
            // The current row's copies stay scoped here until append
            // transfers ownership to rows.
            const id_dup = allocator.dupe(u8, id) catch return error.OutOfMemory;
            errdefer allocator.free(id_dup);
            const state_dup = allocator.dupe(u8, state) catch return error.OutOfMemory;
            errdefer allocator.free(state_dup);
            rows.append(allocator, .{ .id = id_dup, .state = state_dup }) catch return error.OutOfMemory;
        }
        return rows.toOwnedSlice(allocator) catch return error.OutOfMemory;
    }

    /// Frees a listSandboxes inventory.
    pub fn freeContainers(self: *Runtime, rows: []Container) void {
        Runtime.freeContainersAlloc(self.allocator, rows);
    }

    pub fn freeContainersAlloc(allocator: std.mem.Allocator, rows: []Container) void {
        for (rows) |row| {
            allocator.free(row.id);
            allocator.free(row.state);
        }
        allocator.free(rows);
    }

    fn containerExists(self: *Runtime, id: []const u8) Error!bool {
        const containers = try self.listSandboxes();
        defer self.freeContainers(containers);
        for (containers) |row| {
            if (std.mem.eql(u8, row.id, id)) return true;
        }
        return false;
    }

    /// Recursively removes the Actor-owned directory <sandbox_root>/<id>
    /// (bundle + checkpoint) — no container interaction: call it after
    /// the container is confirmed gone (stop) or when none ever ran (the
    /// create-failure paths). Best effort: an incomplete removal is
    /// logged and left for the reconciliation pass; it never blocks an
    /// Actor delete whose container is already gone.
    pub fn removeSandboxFiles(self: *Runtime, id: []const u8) void {
        const dir = self.sandboxDir(id) catch return;
        defer self.allocator.free(dir);
        removeTree(dir);
    }

    const ManagedResult = struct { term: std.process.Child.Term, stdout: []u8, stderr: []u8 };

    fn runManaged(self: *Runtime, argv: []const []const u8, cwd: ?[]const u8, recorded: ?[]const []const u8) Error!ManagedResult {
        const record_argv = recorded orelse argv;
        const result = std.process.run(self.allocator, self.io, .{
            .argv = argv,
            .cwd = if (cwd) |c| .{ .path = c } else .inherit,
            .timeout = .{ .duration = .{ .raw = std.Io.Duration.fromNanoseconds(@intCast(self.timeout_ns)), .clock = .awake } },
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Timeout => {
                // Record the attempt: KIP-35 promises every invocation is
                // logged, including the ones that never exited.
                self.recordCallFailure(record_argv, .timed_out) catch {};
                return error.RunscTimedOut;
            },
            else => {
                self.recordCallFailure(record_argv, .spawn_failed) catch {};
                return error.RunscMissing;
            },
        };
        // The invocation log is diagnostics: a memory failure there must
        // not fail the operation it records.
        self.recordCall(record_argv, result.term) catch {};
        return .{ .term = result.term, .stdout = result.stdout, .stderr = result.stderr };
    }

    fn recordCall(self: *Runtime, argv: []const []const u8, term: std.process.Child.Term) !void {
        const dup_argv = try self.dupArgv(argv);
        errdefer self.freeDupArgv(dup_argv);
        // The run happened: classify how it ended, without inventing an
        // exit code for the outcomes that have none.
        const result: Call.Result = switch (term) {
            .exited => |code| .{ .exited = code },
            .signal => .signal,
            // .stopped/.unknown: the subprocess neither exited nor was
            // signalled in a recognizable way; report it like a signal
            // (a run that did not exit) rather than a fake exit code.
            else => .signal,
        };
        try self.appendCall(.{ .argv = dup_argv, .result = result });
    }

    fn recordCallFailure(self: *Runtime, argv: []const []const u8, outcome: Call.Result) !void {
        const dup_argv = try self.dupArgv(argv);
        errdefer self.freeDupArgv(dup_argv);
        try self.appendCall(.{ .argv = dup_argv, .result = outcome });
    }

    fn dupArgv(self: *Runtime, argv: []const []const u8) ![][]const u8 {
        const dup_argv = try self.allocator.alloc([]const u8, argv.len);
        errdefer self.allocator.free(dup_argv);
        var copied: usize = 0;
        errdefer for (dup_argv[0..copied]) |arg| self.allocator.free(arg);
        for (argv, dup_argv) |src, *dst| {
            dst.* = try self.allocator.dupe(u8, src);
            copied += 1;
        }
        return dup_argv;
    }

    fn freeDupArgv(self: *Runtime, dup_argv: [][]const u8) void {
        for (dup_argv) |arg| self.allocator.free(arg);
        self.allocator.free(dup_argv);
    }

    /// Retained call-history bound: diagnostics stay available without
    /// unbounded growth when ordinary traffic (e.g. workbench proxy
    /// requests) appends entries for the daemon's whole lifetime.
    const max_retained_calls: usize = 1024;

    fn appendCall(self: *Runtime, call: Call) !void {
        self.calls_mutex.lock();
        defer self.calls_mutex.unlock();
        try self.calls.append(self.allocator, call);
        while (self.calls.items.len > max_retained_calls) {
            const evicted = self.calls.orderedRemove(0);
            self.freeDupArgv(evicted.argv);
        }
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
/// C-string pointer. `std.fmt.bufPrintZ` is gone in the repo's Zig
/// 0.17.1 std, so the runtime builds its own.
pub fn cstr(buf: anytype, source: []const u8) ?[*:0]const u8 {
    if (source.len + 1 > buf.len) return null;
    @memcpy(buf[0..source.len], source);
    buf[source.len] = 0;
    return buf[0..source.len :0].ptr;
}

/// mkdir -p (libc): creates every missing path component. A component
/// that already exists is accepted only after confirming it is a
/// directory, so a path below a regular file (or a failed mkdir) fails
/// here instead of returning success and breaking later in createBundle.
pub fn mkdirp(path: []const u8) !void {
    if (path.len == 0 or std.mem.eql(u8, path, "/")) return;
    var buf: [512]u8 = undefined;
    var i: usize = 1;
    while (i < path.len) : (i += 1) {
        if (path[i] != '/') continue;
        const prefix = cstr(&buf, path[0..i]) orelse return error.BundleWriteFailed;
        try mkdirComponent(prefix);
    }
    const full = cstr(&buf, path) orelse return error.BundleWriteFailed;
    try mkdirComponent(full);
}

/// One mkdir -p component: create it, or accept an existing component
/// only when it is verifiably a directory.
fn mkdirComponent(dir_c: [*:0]const u8) !void {
    if (std.c.mkdir(dir_c, 0o755) == 0) return;
    // mkdir failed: the only acceptable cause is an existing directory
    // (including one raced into being by a concurrent caller). O_DIRECTORY
    // confirms that — it fails for regular files, symlinks and anything
    // else, so a bad path fails at the component instead of silently
    // returning success.
    const fd = std.c.open(dir_c, .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, @as(c_uint, 0));
    if (fd < 0) return error.BundleWriteFailed;
    _ = std.c.close(@intCast(fd));
}

// Recursive directory removal with libc opendir/readdir: std.fs is
// reworked in the repo's Zig 0.17.1 (no portable recursive-delete path
// remains). Symlinks are unlinked as links, never followed (a bundle's
// rootfs link to the staged image is removed, not descended).
fn removeTree(path: []const u8) void {
    _removeTree(path, 0);
    var buf: [512]u8 = undefined;
    const path_c = cstr(&buf, path) orelse return;
    if (std.c.access(path_c, 0) == 0) {
        std.log.warn("sandbox file cleanup incomplete under {s}; files remain for reconciliation", .{path});
    }
}

fn _removeTree(path: []const u8, depth: u8) void {
    if (depth > 8) return;
    var buf: [512]u8 = undefined;
    const path_c = cstr(&buf, path) orelse return;

    // Files and symlinks go directly: unlink never follows a symlink —
    // the link itself is removed, the staged image it points to is
    // never touched.
    if (std.c.unlink(path_c) == 0) return;

    // The unlink failed. The only thing safe to recurse into is a real
    // directory: opendir FOLLOWS symlinks, so a rootfs link whose unlink
    // failed must never reach it — O_NOFOLLOW|O_DIRECTORY is the gate
    // (it refuses the link itself with ELOOP, and non-directories with
    // ENOTDIR). rmdir likewise refuses both, keeping the walk honest.
    const fd = std.c.open(path_c, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true }, @as(c_uint, 0));
    if (fd < 0) {
        // Not a real directory (regular file, or a symlink that could
        // not be unlinked): the entry stays put — the root's existence
        // check below reports the incomplete cleanup, and the symlink's
        // target is never traversed.
        std.log.warn("sandbox file cleanup could not remove {s}; left for reconciliation", .{path});
        return;
    }
    _ = std.c.close(@intCast(fd));

    // A confirmed real directory: enumerate and recurse. An unreadable
    // directory is left in place rather than aborting the walk.
    const dir = std.c.opendir(path_c) orelse return;
    defer _ = std.c.closedir(dir);
    while (std.c.readdir(dir)) |entry| {
        const name: [*:0]const u8 = @ptrCast(&entry.name);
        const name_slice = std.mem.span(name);
        if (std.mem.eql(u8, name_slice, ".") or std.mem.eql(u8, name_slice, "..")) continue;
        var child_buf: [512]u8 = undefined;
        const child = std.fmt.bufPrint(&child_buf, "{s}/{s}", .{ path, name_slice }) catch return;
        _removeTree(child, depth + 1);
    }
    _ = std.c.rmdir(path_c);
}
