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
//!
//! Alpha boundaries the installer/controller must close before this
//! path accepts traffic:
//!   - Isolation is NOT enforced here. These Pods expose sandboxd on
//!     TCP 2024 to whoever can reach the Pod IP; the cluster installer
//!     must apply the same per-session network policy the orchestrator
//!     applies (selecting these Pods) before they start serving.
//!   - The Actor→Pod binding is by name only (no UID pinning yet): a
//!     409 is reclaimed only while the existing Pod is live and not
//!     terminating, but a deleted-then-recreated Pod with the same name
//!     is indistinguishable from the original until the controller
//!     pins instance identities (follow-up).

const std = @import("std");
const kube = @import("kube.zig");
const runtime = @import("runtime.zig");
const config = @import("config.zig");
const takeover = @import("node_takeover.zig");
const state_mod = @import("state.zig");

/// How many 409-driven create retries schedule() makes while a
/// terminating Pod's name frees up.
const max_reclaim_attempts: usize = 3;

// ── the Backend seam (KIP-35 D4) ─────────────────────────────────────────

/// The cluster view of the Worker seam: Pod lifecycle over the k8s API.
/// createBundle schedules the Pod and waits for Running (the standalone
/// pair createBundle+start collapses into one create-and-wait); start is
/// a no-op after that. The rootfs argument is the image override: ""
/// and the standalone staged default (config.default_rootfs) map to the
/// configured cluster image (K8E_SANDBOX_IMAGE) — a host filesystem
/// path is not a Pod image. checkpoint/restore are gVisor host features
/// the cluster path does not expose — Unsupported until the GA item
/// lands (cluster Actors get delete + recreate). The workbench proxy
/// rides the pod network (core → Pod IP:8796) instead of a runsc exec.
pub fn backend(self: *ClusterRuntime) runtime.Backend {
    return .{ .ctx = self, .vtable = &.{
        .createBundle = createBundleThunk,
        .start = startThunk,
        .stop = stopThunk,
        .removeSandboxFiles = removeFilesThunk,
        .listSandboxes = listSandboxesThunk,
        .checkpoint = unsupportedThunk,
        .restore = unsupportedThunk,
        .checkpointDir = unsupportedDirThunk,
        .workbenchRequest = workbenchThunk,
        .workbenchRequestObserved = workbenchObservedThunk,
    } };
}

fn createBundleThunk(ctx: *anyopaque, id: []const u8, rootfs: []const u8) anyerror!void {
    const self: *ClusterRuntime = @ptrCast(@alignCast(ctx));
    // The shared callers (api.zig, warm_pool.zig) default the rootfs
    // argument to the standalone staged path (config.default_rootfs) or
    // "" — both mean "the default image". On the cluster path that is
    // the configured cluster image (K8E_SANDBOX_IMAGE), never a host
    // filesystem path: a path as the Pod image pulls nothing, burns the
    // whole wait budget before failing, and leaks the created Pod for
    // reconcile to sweep. An explicit image override rides through.
    const image = if (rootfs.len == 0 or std.mem.eql(u8, rootfs, config.default_rootfs))
        self.client.image
    else
        rootfs;
    const ip = self.scheduleWithImage(id, image) catch |err| {
        // scheduleWithImage creates the Pod before waiting for Running:
        // a wait/reclaim failure can leave a Pod behind. The Backend
        // owns rollback of its own create so the caller's
        // .nothing_created rollback (which only removes local bundle
        // files) stays valid. One wait budget covers both the DELETE
        // round trip and the removal wait; if absence cannot be
        // confirmed, signal PodCleanupIncomplete so the caller retains
        // Actor tracking.
        const deadline = monotonicNow() +| self.wait_timeout_ns;
        self.deleteWithDeadline(id, deadline) catch {};
        self.waitForRemoval(id, deadline) catch return error.PodCleanupIncomplete;
        return err;
    };
    self.allocator.free(ip);
}

fn startThunk(ctx: *anyopaque, id: []const u8) anyerror!void {
    _ = ctx;
    _ = id;
    // createBundle already waited for Running.
}

fn stopThunk(ctx: *anyopaque, id: []const u8) anyerror!runtime.StopOutcome {
    const self: *ClusterRuntime = @ptrCast(@alignCast(ctx));
    // A 200/202 only means Kubernetes accepted deletion, not that the
    // Pod is gone: the shared stop contract answers .gone only once
    // absence is confirmed (404). One wait budget covers both the
    // DELETE round trip and the removal wait; if it expires, return
    // the error so callers retain tracking instead of dropping
    // ownership while the Pod still exists.
    const deadline = monotonicNow() +| self.wait_timeout_ns;
    try self.deleteWithDeadline(id, deadline);
    try self.waitForRemoval(id, deadline);
    return .gone;
}

fn removeFilesThunk(ctx: *anyopaque, id: []const u8) void {
    _ = ctx;
    _ = id;
    // No bundle files exist for a Pod — the API server owns the state.
}

fn listSandboxesThunk(ctx: *anyopaque, allocator: std.mem.Allocator) anyerror![]runtime.Container {
    const self: *ClusterRuntime = @ptrCast(@alignCast(ctx));
    // The same wait budget the lifecycle ops use: a hung API server
    // must not hold the reconcile route thread forever.
    const deadline = monotonicNow() +| self.wait_timeout_ns;
    const res = try self.client.listPods(deadline);
    defer self.allocator.free(res.body);
    if (res.status != 200) return error.RunscFailed;
    const Parsed = struct {
        items: ?[]const struct {
            metadata: ?struct { name: ?[]const u8 = null } = null,
            status: ?struct { phase: ?[]const u8 = null } = null,
        } = null,
    };
    const parsed = std.json.parseFromSlice(Parsed, allocator, res.body, .{ .ignore_unknown_fields = true }) catch
        return error.RunscFailed;
    defer parsed.deinit();
    var rows = try std.ArrayList(runtime.Container).initCapacity(allocator, 0);
    // A failed dupe or append must release the rows already built:
    // rows.deinit frees only the backing array, and freeContainersAlloc
    // is the success-path release.
    errdefer for (rows.items) |built| {
        allocator.free(built.id);
        allocator.free(built.state);
    };
    if (parsed.value.items) |items| {
        for (items) |item| {
            const name = if (item.metadata) |m| (m.name orelse "") else "";
            const phase = if (item.status) |st| (st.phase orelse "") else "";
            if (name.len == 0) continue;
            const id_dup = try allocator.dupe(u8, name);
            errdefer allocator.free(id_dup);
            const state_dup = try stateWord(allocator, phase);
            errdefer allocator.free(state_dup);
            try rows.append(allocator, .{ .id = id_dup, .state = state_dup });
        }
    }
    return try rows.toOwnedSlice(allocator);
}

/// The Backend inventory shares runsc's status vocabulary: the
/// reconcile classifier compares the state word against "running"
/// (lowercase), so the Pod phase is normalized into the same shape
/// ("Running" → "running") instead of leaking Kubernetes's capitalized
/// phase names into the drift report.
fn stateWord(allocator: std.mem.Allocator, phase: []const u8) ![]u8 {
    const out = try allocator.dupe(u8, phase);
    for (out) |*ch| ch.* = std.ascii.toLower(ch.*);
    return out;
}

fn unsupportedThunk(ctx: *anyopaque, id: []const u8) anyerror!void {
    _ = ctx;
    _ = id;
    return error.UnsupportedByCluster;
}

fn unsupportedDirThunk(ctx: *anyopaque, allocator: std.mem.Allocator, id: []const u8) anyerror![]u8 {
    _ = ctx;
    _ = allocator;
    _ = id;
    return error.UnsupportedByCluster;
}

fn workbenchObservedThunk(ctx: *anyopaque, allocator: std.mem.Allocator, id: []const u8, method: []const u8, path: []const u8, body: []const u8, observed_code: ?*u16) anyerror!runtime.WorkbenchResponse {
    if (observed_code) |o| o.* = 0;
    return workbenchThunkObserved(ctx, allocator, id, method, path, body, observed_code);
}

fn workbenchThunk(ctx: *anyopaque, allocator: std.mem.Allocator, id: []const u8, method: []const u8, path: []const u8, body: []const u8) anyerror!runtime.WorkbenchResponse {
    return workbenchThunkObserved(ctx, allocator, id, method, path, body, null);
}

fn workbenchThunkObserved(ctx: *anyopaque, allocator: std.mem.Allocator, id: []const u8, method: []const u8, path: []const u8, body: []const u8, observed_code: ?*u16) anyerror!runtime.WorkbenchResponse {
    _ = allocator;
    const self: *ClusterRuntime = @ptrCast(@alignCast(ctx));
    // The workbench rides the pod network: resolve the Pod IP, then a
    // plain HTTP request to <ip>:8796 with the shared bearer.
    const ip = try podIP(self, id);
    defer self.allocator.free(ip);
    var resp = try workbenchOverPodNetwork(self.allocator, self.workbench_token, ip, method, path, body, observed_code);
    errdefer resp.deinit(self.allocator);
    if (resp.location) |loc| {
        const rewritten = try proxyLocation(self.allocator, id, ip, loc);
        errdefer self.allocator.free(rewritten);
        self.allocator.free(loc);
        resp.location = rewritten;
    }
    return resp;
}

/// Rewrites a Pod workbench's Location to the /w/{id}/ proxy surface:
/// an absolute URL to the Pod's own :8796 becomes a proxy-relative
/// path, and an absolute path is prefixed with /w/{id}. Cross-origin
/// destinations stay as-is so the client sees the upstream target
/// (the bearer is never forwarded on redirects).
fn proxyLocation(allocator: std.mem.Allocator, id: []const u8, pod_ip: []const u8, location: []const u8) ![]u8 {
    const origin = try podURL(allocator, pod_ip, 8796, "");
    defer allocator.free(origin);
    var target = location;
    if (std.mem.startsWith(u8, target, origin)) {
        target = target[origin.len..];
        if (target.len == 0) target = "/";
    }
    if (target[0] == '/') {
        return std.fmt.allocPrint(allocator, "/w/{s}{s}", .{ id, target });
    }
    return allocator.dupe(u8, location);
}

/// The Pod's IP for an existing Pod (the workbench proxy's address).
pub fn podIP(self: *ClusterRuntime, id: []const u8) ![]u8 {
    // The wait budget bounds the resolve: a hung API server must not
    // hold the workbench proxy thread forever.
    const deadline = monotonicNow() +| self.wait_timeout_ns;
    const res = try self.client.getPod(id, deadline);
    defer self.allocator.free(res.body);
    if (res.status != 200) return error.PodNotFound;
    const st = try kube.parsePodStatus(self.allocator, res.body);
    defer self.allocator.free(st.phase);
    defer self.allocator.free(st.pod_ip);
    defer self.allocator.free(st.deletion_timestamp);
    if (st.pod_ip.len == 0) return error.PodNotRunning;
    return try self.allocator.dupe(u8, st.pod_ip);
}

/// Caps a buffered workbench proxy response (matches httpio's request
/// cap): a Pod that streams an unbounded body must not exhaust the
/// controller's memory.
const max_workbench_response_bytes: usize = 8 * 1024 * 1024;

/// One HTTP request to the workbench on a Pod's IP (the cluster
/// workbench proxy's transport — the core service reaches the Pod
/// network directly; no runsc exec involved). The response mirrors the
/// standalone proxy's contract: the upstream status line (phrase
/// included, via the shared status mapping) and the upstream
/// Content-Type. Alpha boundary: the k8s API calls are deadline-bounded
/// (the wait budget), but the pod-network HTTP read has no client-side
/// deadline yet — std's HTTP client exposes none, and SO_RCVTIMEO on
/// std.Io.Threaded hits a Zig 0.16 debug-mode errnoBug panic on EAGAIN
/// — so a Pod that accepts the connection but never answers can hold
/// the connection thread (the GA item alongside per-sandbox tokens).
fn workbenchOverPodNetwork(allocator: std.mem.Allocator, token: []const u8, pod_ip: []const u8, method: []const u8, path: []const u8, body: []const u8, observed_code: ?*u16) !runtime.WorkbenchResponse {
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var client = std.http.Client{ .allocator = allocator, .io = threaded.io() };
    defer client.deinit();
    const url = try podURL(allocator, pod_ip, 8796, path);
    defer allocator.free(url);
    const uri = try std.Uri.parse(url);
    // The proxy is transparent: forward every standard HTTP method so
    // the workbench's own method handling (e.g. 405) is preserved
    // instead of becoming a local 502.
    const m = std.meta.stringToEnum(std.http.Method, method) orelse return error.UnsupportedMethod;
    // The bearer token rides privileged_headers (std strips those when
    // a redirect crosses domains) and redirect_behavior = .unhandled
    // keeps 3xx responses for the caller without following them at all.
    // Owned at function scope so the value outlives client.request and
    // req.deinit() — a block-scoped defer would free it too early.
    const auth: ?[]u8 = if (token.len > 0)
        try std.fmt.allocPrint(allocator, "Bearer {s}", .{token})
    else
        null;
    defer if (auth) |a| allocator.free(a);
    var privileged: [1]std.http.Header = undefined;
    var privileged_len: usize = 0;
    if (auth) |a| {
        privileged[0] = .{ .name = "authorization", .value = a };
        privileged_len = 1;
    }
    var req = try client.request(m, uri, .{
        .privileged_headers = privileged[0..privileged_len],
        .redirect_behavior = .unhandled,
        .headers = .{ .content_type = .{ .override = "application/json" } },
    });
    defer req.deinit();
    if (body.len > 0) {
        req.transfer_encoding = .{ .content_length = body.len };
        var send_body = try req.sendBodyUnflushed(&.{});
        try send_body.writer.writeAll(body);
        try send_body.end();
        try req.connection.?.flush();
    } else {
        try req.sendBodiless();
    }
    var redirect_buf: [2048]u8 = undefined;
    var resp = try req.receiveHead(&redirect_buf);
    // Record the observed status immediately after the head: Content-Type
    // copying, body reads and response-size checks below can all fail, but
    // the workbench has already answered and may have accepted the goal.
    if (observed_code) |o| o.* = @intFromEnum(resp.head.status);
    // resp.reader() calls invalidateStrings() on resp.head, clearing
    // content_type and location to undefined: copy both (and capture
    // the HEAD Content-Length) before reading the body.
    var content_type_alloc: ?[]u8 = null;
    errdefer if (content_type_alloc) |c| allocator.free(c);
    if (resp.head.content_type) |ct| {
        if (ct.len > 0) content_type_alloc = try allocator.dupe(u8, ct);
    }
    var location_alloc: ?[]u8 = null;
    errdefer if (location_alloc) |l| allocator.free(l);
    if (resp.head.location) |loc| {
        if (loc.len > 0) location_alloc = try allocator.dupe(u8, loc);
    }
    const head_content_length = if (m == .HEAD) resp.head.content_length else null;
    var transfer_buf: [16384]u8 = undefined;
    const reader = resp.reader(&transfer_buf);
    var out = try std.ArrayList(u8).initCapacity(allocator, 0);
    errdefer out.deinit(allocator);
    var chunk: [4096]u8 = undefined;
    while (true) {
        // A mid-body transport error is a failed proxy request, not a
        // short body: propagate it (the route answers 502) instead of
        // returning truncated bytes under the upstream status.
        const n = reader.readSliceShort(&chunk) catch return error.WorkbenchTransportFailed;
        if (n == 0) break;
        if (out.items.len + n > max_workbench_response_bytes) return error.WorkbenchResponseTooLarge;
        try out.appendSlice(allocator, chunk[0..n]);
    }
    // The status line uses the shared phrase mapping: a bare numeric
    // code is a legal status line, but the standalone proxy answers
    // "200 OK" — both proxies must present one shape.
    var code_buf: [8]u8 = undefined;
    const code = try std.fmt.bufPrint(&code_buf, "{d}", .{@intFromEnum(resp.head.status)});
    var status_alloc: ?[]u8 = null;
    errdefer if (status_alloc) |s| allocator.free(s);
    const status = try runtime.statusPhraseFromCode(allocator, code, &status_alloc);
    return .{
        .status = status,
        .body = try out.toOwnedSlice(allocator),
        .content_type = if (content_type_alloc) |c| c else "",
        .status_alloc = status_alloc,
        .content_type_alloc = content_type_alloc,
        .content_length = head_content_length,
        .location = location_alloc,
    };
}

/// Formats a Pod-network URL: an IPv6 Pod IP must be bracketed in the
/// authority (RFC 3986); IPv4 addresses and hostnames must not be.
fn podURL(allocator: std.mem.Allocator, pod_ip: []const u8, port: u16, path: []const u8) ![]u8 {
    if (std.mem.indexOfScalar(u8, pod_ip, ':') != null) {
        return std.fmt.allocPrint(allocator, "http://[{s}]:{d}{s}", .{ pod_ip, port, path });
    }
    return std.fmt.allocPrint(allocator, "http://{s}:{d}{s}", .{ pod_ip, port, path });
}

/// Monotonic nanoseconds (kube.monotonicNowNs — the same clock the
/// transport checks deadlines against): the wait budget must measure
/// elapsed time — counting polls lets a slow getPod spend the budget
/// without the clock noticing.
fn monotonicNow() u64 {
    return kube.monotonicNowNs();
}

pub const ClusterRuntime = struct {
    allocator: std.mem.Allocator,
    client: kube.Client,
    /// How long schedule() polls for Running before giving up.
    wait_timeout_ns: u64,
    /// Poll interval between getPod calls (injected: tests use 0).
    poll_ns: u64 = 1_000_000_000,
    /// Per-node Actor budget (pillar 2's density target): when > 0,
    /// schedule pins each Pod to the least-loaded node that is under
    /// the budget, spilling to the next node as each fills. 0 (default)
    /// leaves placement to the scheduler.
    nodes_budget: u32 = 0,
    /// Resource-aware placement (roadmap Phase 2: high-density
    /// scheduling and resource oversubscription control). When either
    /// request is non-zero, pickNode accounts each node's allocatable
    /// capacity * oversubscription_pct instead of the Pod-count budget:
    /// the Pod's requests are emitted in its spec and the node's used
    /// capacity is the sum of this controller's Pods' requests. Zero
    /// (default) keeps the count-based budget path unchanged.
    cpu_request_millis: u64 = 0,
    memory_request_bytes: u64 = 0,
    /// Percent of node allocatable the scheduler may commit: 100 = no
    /// oversubscription, 200 = 2x overcommit (gVisor sandboxes are
    /// mostly idle; the operator chooses the ratio). Only used when a
    /// resource request is configured.
    oversubscription_pct: u32 = 100,
    /// Transport for sandboxd HTTP calls (exec), addressed per-Pod.
    ///
    /// ExecTransport contract: roundtripFn receives the FULL sandboxd
    /// URL ("http://<pod-ip>:2024/exec") as its `path` argument, so the
    /// transport's own base URL must be empty and it must carry no
    /// bearer token — the sandboxd surface is plain HTTP on the Pod
    /// network, and an HttpTransport built from the API client's Config
    /// (server set, token set) would reject or misroute it. Production
    /// wiring must construct a dedicated transport for this field.
    exec_transport: kube.Transport,

    /// Workbench bearer token (K8E_SANDBOX_WORKBENCH_TOKEN, the
    /// k8e-sandbox-workbench Secret's value) injected into every
    /// scheduled Pod's container env, so each sandbox's sandboxd can
    /// forward it to the embedded workbench. Empty disables the
    /// injection (Pods boot without the credential).
    workbench_token: []const u8,

    pub fn init(
        allocator: std.mem.Allocator,
        transport: kube.Transport,
        exec_transport: kube.Transport,
        cfg: kube.Config,
        image: []const u8,
        workbench_token: []const u8,
        wait_timeout_ns: u64,
    ) ClusterRuntime {
        return .{
            .allocator = allocator,
            .client = kube.Client.init(allocator, transport, cfg, image),
            .wait_timeout_ns = wait_timeout_ns,
            .exec_transport = exec_transport,
            .workbench_token = workbench_token,
        };
    }

    pub fn deinit(self: *ClusterRuntime) void {
        _ = self;
    }

    /// Creates the sandbox Pod and waits for it to become Running.
    /// Returns the Pod IP (sandboxd's address). A Pod that stays
    /// non-Running past the budget is an error — the Pod is NOT deleted
    /// (the caller decides: retry or reconcile).
    ///
    /// A 409 (name taken) is a reclaim only while the existing Pod is
    /// live and NOT terminating: a Pod whose deletionTimestamp is set
    /// is tearing down, and adopting its name would hand back an
    /// address that is about to be recycled. schedule waits for the
    /// name to free (bounded by the wait budget) and retries the create.
    pub fn schedule(self: *ClusterRuntime, id: []const u8) ![]u8 {
        return self.scheduleWithImage(id, self.client.image);
    }

    /// schedule with an explicit image (the Backend's createBundle
    /// passes the staged image name as the rootfs argument).
    pub fn scheduleWithImage(self: *ClusterRuntime, id: []const u8, image: []const u8) ![]u8 {
        // One deadline for the whole call: create, any 409 reclaim
        // cycles, removal waits and the Running poll all spend the
        // same budget instead of each starting a fresh one.
        const deadline = monotonicNow() +| self.wait_timeout_ns;
        // Per-node placement: pin to the least-loaded node under the
        // budget (pillar 2's density target — fill nodes to their Actor
        // budget before spilling to the next). A budget of 0 leaves
        // placement to the scheduler; a cluster with no nodes under an
        // active budget is a loud failure, not an unpinned spill.
        // Resource-aware placement activates pickNode on its own (a
        // configured request is the switch); otherwise the count
        // budget (> 0) is the switch.
        const resource_mode = self.cpu_request_millis > 0 or self.memory_request_bytes > 0;
        const picked_node: ?[]const u8 = if (resource_mode or self.nodes_budget > 0)
            try self.pickNode(id, deadline)
        else
            null;
        defer if (picked_node) |n| self.allocator.free(n);
        const node_name: []const u8 = if (picked_node) |n| n else "";
        var reclaim_attempts: usize = 0;
        while (true) {
            const cpu_req = try self.cpuRequestString();
            defer if (cpu_req.len > 0) self.allocator.free(cpu_req);
            const mem_req = try self.memoryRequestString();
            defer if (mem_req.len > 0) self.allocator.free(mem_req);
            const res = self.client.createPod(.{
                .name = id,
                .image = image,
                .workbench_token = self.workbench_token,
                .node_name = node_name,
                .cpu_request = cpu_req,
                .memory_request = mem_req,
            }, deadline) catch |err| {
                if (err == error.DeadlineExceeded) return error.PodCreateFailed;
                return err;
            };
            defer self.allocator.free(res.body);
            switch (res.status) {
                201 => break,
                409 => {
                    reclaim_attempts += 1;
                    if (reclaim_attempts > max_reclaim_attempts) return error.PodCreateFailed;
                    switch (try self.existingPodState(id, deadline)) {
                        .gone => continue, // vanished after the 409: retry the create
                        .deleting => {
                            try self.waitForRemoval(id, deadline);
                            continue; // the name is free again: retry the create
                        },
                        .live => break, // live Pod: the reclaim path
                    }
                },
                else => return error.PodCreateFailed,
            }
        }
        return self.waitForRunning(id, deadline);
    }

    /// The CPU request as a Kubernetes quantity string ("500m" or
    /// "2"), empty when no request is configured. Caller frees.
    fn cpuRequestString(self: *ClusterRuntime) ![]u8 {
        if (self.cpu_request_millis == 0) return self.allocator.dupe(u8, "");
        if (self.cpu_request_millis % 1000 == 0) {
            return std.fmt.allocPrint(self.allocator, "{d}", .{self.cpu_request_millis / 1000});
        }
        return std.fmt.allocPrint(self.allocator, "{d}m", .{self.cpu_request_millis});
    }

    /// The memory request as a Kubernetes quantity string ("512Mi" or
    /// plain bytes), empty when no request is configured. Caller frees.
    fn memoryRequestString(self: *ClusterRuntime) ![]u8 {
        if (self.memory_request_bytes == 0) return self.allocator.dupe(u8, "");
        if (self.memory_request_bytes % (1024 * 1024) == 0) {
            return std.fmt.allocPrint(self.allocator, "{d}Mi", .{self.memory_request_bytes / (1024 * 1024)});
        }
        return std.fmt.allocPrint(self.allocator, "{d}", .{self.memory_request_bytes});
    }

    /// Picks the node for a new Pod: the least-loaded node with
    /// headroom. Two modes:
    ///   - resource-aware (a CPU or memory request is configured):
    ///     each Ready node's allocatable capacity * oversubscription_pct
    ///     is compared with the sum of this controller's Pods' requests
    ///     on it. A node without parseable allocatable is skipped
    ///     (unknown capacity is never assumed unlimited); the least
    ///     loaded by max(cpu, memory) utilisation wins, ties by node
    ///     list order.
    ///   - count-based (no request configured): the Pod-count budget
    ///     (nodes_budget), unchanged from #719.
    /// Errors NodeCapacityExhausted when no node has headroom — the
    /// Worker never silently overloads a node.
    fn pickNode(self: *ClusterRuntime, id: []const u8, deadline: u64) ![]const u8 {
        _ = id;
        if (self.cpu_request_millis > 0 or self.memory_request_bytes > 0) {
            return self.pickNodeByResources(deadline);
        }
        return self.pickNodeByCount(deadline);
    }

    /// Count-based placement (the pre-oversubscription path).
    fn pickNodeByCount(self: *ClusterRuntime, deadline: u64) ![]const u8 {
        // Only Ready nodes can host a new Pod (fail-closed).
        const ready_nodes = try self.fetchReadyNodes(deadline);
        defer {
            for (ready_nodes) |n| self.allocator.free(n);
            self.allocator.free(ready_nodes);
        }
        if (ready_nodes.len == 0) return error.NoReadyNodes;
        const node_list = ready_nodes;

        // Count this controller's Pods per node (the inventory the
        // budget applies to — other workloads on the node are the
        // scheduler's concern, not ours).
        const pods_res = try self.client.listPods(deadline);
        defer self.allocator.free(pods_res.body);
        const PodsParsed = struct {
            items: ?[]const struct {
                spec: ?struct { nodeName: ?[]const u8 = null } = null,
            } = null,
        };
        var counts = std.StringHashMap(u32).init(self.allocator);
        defer {
            var kit = counts.keyIterator();
            while (kit.next()) |k| self.allocator.free(k.*);
            counts.deinit();
        }
        if (pods_res.status == 200) {
            const pods = std.json.parseFromSlice(PodsParsed, self.allocator, pods_res.body, .{ .ignore_unknown_fields = true }) catch
                return error.NodeListFailed;
            defer pods.deinit();
            if (pods.value.items) |items| {
                for (items) |item| {
                    const node = if (item.spec) |sp| (sp.nodeName orelse "") else "";
                    if (node.len == 0) continue;
                    const key_copy = try self.allocator.dupe(u8, node);
                    const gop = counts.getOrPut(key_copy) catch |err| {
                        self.allocator.free(key_copy);
                        return err;
                    };
                    if (gop.found_existing) self.allocator.free(key_copy);
                    if (!gop.found_existing) gop.value_ptr.* = 0;
                    gop.value_ptr.* += 1;
                }
            }
        }

        // Least-loaded node with headroom; ties break by node list
        // order (deterministic).
        var best: ?[]const u8 = null;
        var best_count: u32 = std.math.maxInt(u32);
        for (node_list) |name| {
            const count = counts.get(name) orelse 0;
            if (count < self.nodes_budget and count < best_count) {
                best = name;
                best_count = count;
            }
        }
        if (best) |name| return try self.allocator.dupe(u8, name);
        return error.NodeCapacityExhausted;
    }

    /// Resource-aware placement with oversubscription (Phase 2).
    fn pickNodeByResources(self: *ClusterRuntime, deadline: u64) ![]const u8 {
        const nodes_res = try self.client.listNodes(deadline);
        defer self.allocator.free(nodes_res.body);
        if (nodes_res.status != 200) return error.NodeListFailed;

        const readiness = takeover.parseNodeReadiness(self.allocator, nodes_res.body) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.NodeListFailed,
        };
        defer {
            for (readiness) |n| self.allocator.free(n.name);
            self.allocator.free(readiness);
        }
        const allocs = kube.parseNodeAllocatable(self.allocator, nodes_res.body) catch
            return error.NodeListFailed;
        defer {
            for (allocs) |a| self.allocator.free(a.name);
            self.allocator.free(allocs);
        }
        // Only Ready nodes are candidates (fail-closed); a Ready node
        // without a parseable allocatable is skipped too — unknown
        // capacity is never treated as unlimited.
        var ready_count: usize = 0;
        for (readiness) |n| {
            if (n.state == .ready) ready_count += 1;
        }
        if (ready_count == 0) return error.NoReadyNodes;

        // Used resources per node: sum of this controller's
        // non-terminating Pods' requests (a Pod with no requests —
        // e.g. created before the request was configured — counts the
        // configured default, the conservative choice).
        const pods_res = try self.client.listPods(deadline);
        defer self.allocator.free(pods_res.body);
        if (pods_res.status != 200) return error.NodeListFailed;
        const PodsParsed = struct {
            items: ?[]const struct {
                metadata: ?struct { deletionTimestamp: ?[]const u8 = null } = null,
                status: ?struct { phase: ?[]const u8 = null } = null,
                spec: ?struct {
                    nodeName: ?[]const u8 = null,
                    containers: ?[]const struct {
                        resources: ?struct {
                            requests: ?struct {
                                cpu: ?[]const u8 = null,
                                memory: ?[]const u8 = null,
                            } = null,
                        } = null,
                    } = null,
                } = null,
            } = null,
        };
        const pods = std.json.parseFromSlice(PodsParsed, self.allocator, pods_res.body, .{ .ignore_unknown_fields = true }) catch
            return error.PodListFailed;
        defer pods.deinit();

        const Usage = struct { cpu_millis: u64 = 0, memory_bytes: u64 = 0 };
        var usage = std.StringHashMap(Usage).init(self.allocator);
        defer {
            var kit = usage.keyIterator();
            while (kit.next()) |k| self.allocator.free(k.*);
            usage.deinit();
        }
        if (pods.value.items) |items| {
            for (items) |item| {
                const node = if (item.spec) |sp| (sp.nodeName orelse "") else "";
                if (node.len == 0) continue;
                const deleting = if (item.metadata) |m| (m.deletionTimestamp orelse "") else "";
                if (deleting.len > 0) continue;
                // A terminated Pod (Succeeded/Failed) no longer holds
                // capacity: it is "non-terminating" only while it has
                // neither a deletionTimestamp nor a terminal phase.
                const pod_phase = if (item.status) |st| (st.phase orelse "") else "";
                if (std.mem.eql(u8, pod_phase, "Succeeded") or std.mem.eql(u8, pod_phase, "Failed")) continue;
                // Per-dimension: a dimension the Pod declares (and
                // parses) counts; one it omits or that fails to parse
                // falls back to the configured default — the
                // conservative choice, never zero.
                var pod_cpu: ?u64 = null;
                var pod_mem: ?u64 = null;
                if (item.spec) |sp| {
                    if (sp.containers) |cs| {
                        for (cs) |c| {
                            if (c.resources) |r| {
                                if (r.requests) |req| {
                                    if (req.cpu) |v| {
                                        if (kube.parseCpuMillis(v)) |m| {
                                            pod_cpu = (pod_cpu orelse 0) +| m;
                                        }
                                    }
                                    if (req.memory) |v| {
                                        if (kube.parseMemoryBytes(v)) |b| {
                                            pod_mem = (pod_mem orelse 0) +| b;
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                const used_cpu = pod_cpu orelse self.cpu_request_millis;
                const used_mem = pod_mem orelse self.memory_request_bytes;
                // Dupe BEFORE getOrPut: the map's keys are freed by
                // the deferred keyIterator, and a borrowed JSON slice
                // stored there would be an invalid free on OOM.
                const key_copy = try self.allocator.dupe(u8, node);
                const gop = usage.getOrPut(key_copy) catch |err| {
                    self.allocator.free(key_copy);
                    return err;
                };
                if (gop.found_existing) self.allocator.free(key_copy);
                if (!gop.found_existing) gop.value_ptr.* = .{};
                gop.value_ptr.cpu_millis +|= used_cpu;
                gop.value_ptr.memory_bytes +|= used_mem;
            }
        }

        var best: ?[]const u8 = null;
        var best_load: u64 = std.math.maxInt(u64);
        for (readiness) |n| {
            if (n.state != .ready) continue;
            // Join the allocatable by name.
            var alloc: ?kube.NodeAllocatable = null;
            for (allocs) |a| {
                if (std.mem.eql(u8, a.name, n.name)) {
                    alloc = a;
                    break;
                }
            }
            const a = alloc orelse continue; // capacity unknown: skip
            const used = usage.get(n.name) orelse Usage{};

            var load: u64 = 0;
            if (self.cpu_request_millis > 0) {
                // Scaling overflow means the node's capacity is not
                // representable — skip it (fail-closed), never treat
                // it as unlimited.
                const scaled_cpu = std.math.mul(u64, a.cpu_millis, self.oversubscription_pct) catch continue;
                const cap_cpu = scaled_cpu / 100;
                if (cap_cpu == 0) continue; // no declared CPU capacity
                if (used.cpu_millis +| self.cpu_request_millis > cap_cpu) continue; // no headroom
                const ratio: u64 = @intCast(@as(u128, used.cpu_millis) * 1000 / cap_cpu);
                if (ratio > load) load = ratio;
            }
            if (self.memory_request_bytes > 0) {
                const scaled_mem = std.math.mul(u64, a.memory_bytes, self.oversubscription_pct) catch continue;
                const cap_mem = scaled_mem / 100;
                if (cap_mem == 0) continue;
                if (used.memory_bytes +| self.memory_request_bytes > cap_mem) continue;
                const ratio: u64 = @intCast(@as(u128, used.memory_bytes) * 1000 / cap_mem);
                if (ratio > load) load = ratio;
            }
            if (load < best_load) {
                best = n.name;
                best_load = load;
            }
        }
        if (best) |name| return try self.allocator.dupe(u8, name);
        return error.NodeCapacityExhausted;
    }

    /// Executes node takeover (Cluster GA): find this controller's
    /// non-terminating Pods pinned to non-Ready nodes, delete them, and
    /// reschedule the ones whose Actor is still active in the core's
    /// ledger onto a Ready node under the normal placement policy.
    ///
    /// Fetches the node inventory and returns the Ready node names.
    /// Shared by pickNode and takeOver (one parsing/fail-closed rule).
    fn fetchReadyNodes(self: *ClusterRuntime, deadline: u64) ![][]u8 {
        const nodes_res = try self.client.listNodes(deadline);
        defer self.allocator.free(nodes_res.body);
        if (nodes_res.status != 200) return error.NodeListFailed;
        const nodes = takeover.parseNodeReadiness(self.allocator, nodes_res.body) catch
            return error.NodeListFailed;
        defer {
            for (nodes) |n| self.allocator.free(n.name);
            self.allocator.free(nodes);
        }
        return takeover.readyNodes(self.allocator, nodes);
    }

    /// Executes node takeover (Cluster GA): find this controller's
    /// non-terminating Pods pinned to EXPLICITLY non-Ready nodes,
    /// delete them, and reschedule the ones whose Actor is still
    /// active in the core's ledger onto a Ready node under the normal
    /// placement policy. Pods on nodes absent from the node inventory
    /// are unknown and are never evicted (fail-closed).
    ///
    /// Fail-closed: node/Pod inventory failures, or a cluster with no
    /// Ready nodes at all, return an error without touching any Pod.
    /// Each Actor is locked for its whole delete+reschedule cycle
    /// (the same lifecycle gate single-Actor routes use) and its
    /// ledger state re-checked before recreating, so a concurrent
    /// DELETE/sleep cannot race the takeover. Per-Actor failures are
    /// reported in the JSON outcome body without aborting the batch.
    /// No store mutation occurs (Actor records keep their running
    /// status and worker id), so no persist is needed.
    pub fn takeOver(
        self: *ClusterRuntime,
        allocator: std.mem.Allocator,
        store: *state_mod.Store,
        active_ids: *const std.StringHashMap(void),
    ) !takeover.Report {
        const deadline = monotonicNow() +| self.wait_timeout_ns;
        const nodes_res = try self.client.listNodes(deadline);
        defer self.allocator.free(nodes_res.body);
        if (nodes_res.status != 200) return error.NodeListFailed;
        const nodes = takeover.parseNodeReadiness(self.allocator, nodes_res.body) catch
            return error.NodeListFailed;
        defer {
            for (nodes) |n| self.allocator.free(n.name);
            self.allocator.free(nodes);
        }
        const ready_nodes = try takeover.readyNodes(allocator, nodes);
        defer {
            for (ready_nodes) |n| allocator.free(n);
            allocator.free(ready_nodes);
        }
        if (ready_nodes.len == 0) return error.NoReadyNodes;

        const pods_res = try self.client.listPods(deadline);
        defer self.allocator.free(pods_res.body);
        if (pods_res.status != 200) return error.PodListFailed;
        const pods = takeover.parsePodLocations(self.allocator, pods_res.body) catch
            return error.PodListFailed;
        defer {
            for (pods) |p| {
                allocator.free(p.name);
                allocator.free(p.node);
            }
            allocator.free(pods);
        }

        var plan = try takeover.plan(allocator, nodes, pods, active_ids);
        defer plan.deinit(allocator);

        var outcomes = std.ArrayList(takeover.Outcome).initCapacity(allocator, 0) catch return error.OutOfMemory;
        errdefer {
            for (outcomes.items) |o| {
                allocator.free(o.actor_id);
                allocator.free(o.result);
                allocator.free(o.stage);
                allocator.free(o.err);
            }
            outcomes.deinit(allocator);
        }
        for (plan.takeovers) |t| {
            // One lifecycle operation per Actor at a time (see the
            // single-Actor routes). Hold the gate across the entire
            // delete + wait + recreate cycle.
            const id = try allocator.dupe(u8, t.actor_id);
            errdefer allocator.free(id);
            store.lockActor(t.actor_id);
            // Owned by the Outcome appended below (an errdefer scoped
            // to the loop body would fire on normal iteration end and
            // free the id while the Outcome still holds it).
            const del = self.deleteWithDeadline(t.actor_id, deadline);
            if (del) |_| {} else |del_err| {
                store.unlockActor(t.actor_id);
                try appendOutcome(allocator, &outcomes, id, "failed", "delete", @errorName(del_err));
                continue;
            }
            // Wait until the name is free before recreating it (a
            // terminating Pod on a dead node can still hold the name
            // briefly in the API). A wait failure is a per-Actor
            // outcome, not a batch-aborting 502: earlier deletions
            // have already happened.
            const removed = self.waitForRemoval(t.actor_id, deadline);
            if (removed) |_| {} else |rem_err| {
                store.unlockActor(t.actor_id);
                try appendOutcome(allocator, &outcomes, id, "failed", "delete", @errorName(rem_err));
                continue;
            }
            // Only a running Actor may be recreated: a sleeping or
            // warm-pool Actor has no Pod in cluster mode, so reviving
            // one would resurrect a stale sandbox.
            if (!t.reschedule or store.actorState(t.actor_id) != .running) {
                store.unlockActor(t.actor_id);
                try appendOutcome(allocator, &outcomes, id, "deleted_orphan", "", "");
                continue;
            }
            const recreated = self.scheduleWithImage(t.actor_id, self.client.image);
            store.unlockActor(t.actor_id);
            if (recreated) |ip| {
                self.allocator.free(ip);
                try appendOutcome(allocator, &outcomes, id, "taken_over", "", "");
            } else |sched_err| {
                try appendOutcome(allocator, &outcomes, id, "failed", "reschedule", @errorName(sched_err));
            }
        }
        const items = try outcomes.toOwnedSlice(allocator);
        outcomes.deinit(allocator);
        // reportJSON borrows the Outcome strings; free them on both
        // success and error (the body itself is owned by the caller).
        errdefer {
            for (items) |o| {
                allocator.free(o.actor_id);
                allocator.free(o.result);
                allocator.free(o.stage);
                allocator.free(o.err);
            }
            allocator.free(items);
        }
        const body_json = try takeover.reportJSON(allocator, items, ready_nodes.len, plan.healthy, plan.draining);
        for (items) |o| {
            allocator.free(o.actor_id);
            allocator.free(o.result);
            allocator.free(o.stage);
            allocator.free(o.err);
        }
        allocator.free(items);
        return .{ .body = body_json };
    }

    fn appendOutcome(
        allocator: std.mem.Allocator,
        out: *std.ArrayList(takeover.Outcome),
        id: []u8,
        result: []const u8,
        stage: []const u8,
        err_name: []const u8,
    ) !void {
        // `id` is owned by the loop's errdefer (a second errdefer
        // here would double-free it on OOM); only the local copies
        // are owned by this function.
        const res_copy = try allocator.dupe(u8, result);
        errdefer allocator.free(res_copy);
        const stage_copy = try allocator.dupe(u8, stage);
        errdefer allocator.free(stage_copy);
        const err_copy = try allocator.dupe(u8, err_name);
        errdefer allocator.free(err_copy);
        try out.append(allocator, .{
            .actor_id = id,
            .result = res_copy,
            .stage = stage_copy,
            .err = err_copy,
        });
    }

    const ExistingPodState = enum { live, deleting, gone };

    /// Classifies the Pod holding `id`'s name after a 409. The three
    /// answers drive different schedule paths: a gone Pod (404 —
    /// removed between the 409 and this GET) retries the create, a
    /// deleting Pod waits for removal, and only a live Pod is
    /// reclaimed. Any other status is an error, never silently
    /// treated as live.
    fn existingPodState(self: *ClusterRuntime, id: []const u8, deadline: u64) !ExistingPodState {
        const res = self.client.getPod(id, deadline) catch |err| {
            if (err == error.DeadlineExceeded) return error.PodNotRunning;
            return err;
        };
        defer self.allocator.free(res.body);
        if (res.status == 404) return .gone;
        if (res.status != 200) return error.PodStatusFailed;
        const st = try kube.parsePodStatus(self.allocator, res.body);
        defer self.allocator.free(st.phase);
        defer self.allocator.free(st.pod_ip);
        defer self.allocator.free(st.deletion_timestamp);
        return if (st.deletion_timestamp.len > 0) .deleting else .live;
    }

    /// Polls until the Pod is gone (404). The wait budget bounds the
    /// poll; a Pod that outlives it fails the schedule instead of
    /// letting the caller adopt a recycled address.
    fn waitForRemoval(self: *ClusterRuntime, id: []const u8, deadline: u64) !void {
        // Test mode (poll_ns == 0): never sleep; one retry, then the
        // budget is exhausted — the fake transport drives removal.
        const test_mode = self.poll_ns == 0;
        var retries: usize = 0;
        while (true) {
            // The remaining budget rides into the request: a poll that
            // starts near the deadline cannot have a late 404 accepted
            // as removal once the transport reports DeadlineExceeded.
            const res = self.client.getPod(id, deadline) catch |err| {
                if (err == error.DeadlineExceeded) return error.PodNotGone;
                return err;
            };
            defer self.allocator.free(res.body);
            if (res.status == 404) return;
            if (test_mode) {
                retries += 1;
                if (retries > 1) return error.PodNotGone;
                continue;
            }
            const now = monotonicNow();
            if (now >= deadline) return error.PodNotGone;
            sleepNs(@min(self.poll_ns, deadline - now));
        }
    }

    /// Polls getPod until phase Running; returns the Pod IP.
    fn waitForRunning(self: *ClusterRuntime, id: []const u8, deadline: u64) ![]u8 {
        // Test mode (poll_ns == 0): never sleep; one retry, then the
        // budget is exhausted — the fake transport drives phase
        // transitions directly and no real clock runs.
        const test_mode = self.poll_ns == 0;
        var retries: usize = 0;
        while (true) {
            // The remaining budget rides into the request: a poll that
            // starts near the deadline cannot have a late Running
            // response accepted once the transport reports
            // DeadlineExceeded (the post-response check below is the
            // second line of defence for transports that ignore it).
            const res = self.client.getPod(id, deadline) catch |err| {
                if (err == error.DeadlineExceeded) return error.PodNotRunning;
                return err;
            };
            defer self.allocator.free(res.body);
            if (res.status == 200) {
                const st = try kube.parsePodStatus(self.allocator, res.body);
                defer self.allocator.free(st.phase);
                defer self.allocator.free(st.pod_ip);
                defer self.allocator.free(st.deletion_timestamp);
                // A terminating Pod can still report Running + IP
                // during its grace period; its address is about to be
                // recycled, so it is never adopted as a live sandbox.
                // Polling continues: the Pod either disappears (404) or
                // the shared budget expires.
                if (std.mem.eql(u8, st.phase, "Running") and st.pod_ip.len > 0 and st.deletion_timestamp.len == 0) {
                    // A success that arrives after the budget expired
                    // does not extend the operation.
                    if (monotonicNow() >= deadline) return error.PodNotRunning;
                    return try self.allocator.dupe(u8, st.pod_ip);
                }
                if (std.mem.eql(u8, st.phase, "Failed") or std.mem.eql(u8, st.phase, "Succeeded")) {
                    return error.PodTerminalPhase;
                }
            }
            if (test_mode) {
                retries += 1;
                if (retries > 1) return error.PodNotRunning;
                continue;
            }
            const now = monotonicNow();
            if (now >= deadline) return error.PodNotRunning;
            // Each sleep is capped to the remaining budget so the poll
            // loop cannot oversleep past the deadline.
            sleepNs(@min(self.poll_ns, deadline - now));
        }
    }

    /// One exec through sandboxd's HTTP surface. `pod_ip` comes from
    /// schedule(); a Pod that restarted has a new IP — callers re-resolve
    /// via getPod when exec fails with connection errors.
    pub const ExecResult = struct {
        stdout: []u8,
        stderr: []u8,
        exit_code: i32,
        /// sandboxd cut the captured output at its limit: stdout/stderr
        /// are partial, and a caller must not treat them as complete.
        truncated: bool,
    };

    pub fn exec(self: *ClusterRuntime, pod_ip: []const u8, command: []const u8, timeout_secs: u32) !ExecResult {
        // The command rides a JSON string: escape it so quotes,
        // backslashes and control characters in the command cannot break
        // the request body or inject extra JSON fields.
        const command_json = try kube.jsonEscape(self.allocator, command);
        defer self.allocator.free(command_json);
        const body = try std.fmt.allocPrint(
            self.allocator,
            "{{\"command\":\"{s}\",\"timeout\":{d},\"workdir\":\"/workspace\"}}",
            .{ command_json, timeout_secs },
        );
        defer self.allocator.free(body);
        const path = try podURL(self.allocator, pod_ip, 2024, "/exec");
        defer self.allocator.free(path);

        // exec_transport.roundtrip's path is appended to the server URL;
        // for the plain-HTTP sandboxd call the "server" IS the pod URL,
        // so the path here is just the query-less suffix the transport
        // expects — the full URL rides as the path when the transport's
        // server is empty (the ExecTransport contract, see the field
        // doc on exec_transport).
        // No transport deadline here: sandboxd enforces timeout_secs
        // itself (its runner kills the command at the deadline), so
        // the response is the result of that enforcement, not a race
        // against a client-side clock.
        const res = try self.exec_transport.roundtrip(self.allocator, "POST", path, body, null);
        defer self.allocator.free(res.body);
        if (res.status != 200) return error.ExecFailed;
        return parseExecResult(self.allocator, res.body);
    }

    /// Deletes the sandbox Pod (graceful; the API server's default
    /// grace period applies). 202 means the deletion was accepted and
    /// the object is finalizing asynchronously — the Pod is going away
    /// either way.
    pub fn delete(self: *ClusterRuntime, id: []const u8) !void {
        return self.deleteRoundtrip(id, null);
    }

    /// Bounded delete for Backend cleanup: the same deadline covers
    /// the DELETE round trip and the subsequent removal wait.
    fn deleteWithDeadline(self: *ClusterRuntime, id: []const u8, deadline: u64) !void {
        return self.deleteRoundtrip(id, deadline);
    }

    fn deleteRoundtrip(self: *ClusterRuntime, id: []const u8, deadline_ns: ?u64) !void {
        const res = try self.client.deletePod(id, deadline_ns);
        defer self.allocator.free(res.body);
        switch (res.status) {
            200, 202, 404 => {}, // deleted, accepted, or already gone
            else => return error.PodDeleteFailed,
        }
    }

    /// The Pod's phase, or an empty string when the Pod is gone (404).
    /// Caller frees.
    pub fn phase(self: *ClusterRuntime, id: []const u8) ![]const u8 {
        const res = try self.client.getPod(id, null);
        defer self.allocator.free(res.body);
        if (res.status == 404) return try self.allocator.dupe(u8, "");
        if (res.status != 200) return error.PodStatusFailed;
        const st = try kube.parsePodStatus(self.allocator, res.body);
        self.allocator.free(st.pod_ip);
        self.allocator.free(st.deletion_timestamp);
        return st.phase;
    }

    pub fn isRunning(self: *ClusterRuntime, id: []const u8) !bool {
        // Not via phase(): a terminating Pod still reports Running
        // during its grace period, but it is not a live sandbox.
        const res = try self.client.getPod(id, null);
        defer self.allocator.free(res.body);
        if (res.status == 404) return false;
        if (res.status != 200) return error.PodStatusFailed;
        const st = try kube.parsePodStatus(self.allocator, res.body);
        defer self.allocator.free(st.phase);
        defer self.allocator.free(st.pod_ip);
        defer self.allocator.free(st.deletion_timestamp);
        return std.mem.eql(u8, st.phase, "Running") and st.deletion_timestamp.len == 0;
    }
};

/// Parses sandboxd's /exec response:
/// {"stdout":"...","stderr":"...","exit_code":N,"duration_ms":N,"truncated":bool}
pub fn parseExecResult(allocator: std.mem.Allocator, body: []const u8) !ClusterRuntime.ExecResult {
    const Parsed = struct {
        stdout: ?[]const u8 = null,
        stderr: ?[]const u8 = null,
        exit_code: ?i32 = null,
        truncated: ?bool = null,
    };
    const parsed = std.json.parseFromSlice(Parsed, allocator, body, .{ .ignore_unknown_fields = true }) catch
        return error.ExecResponseUnparseable;
    defer parsed.deinit();
    // Staged dupes: a failed stderr allocation must release the copied
    // stdout instead of leaking it.
    const stdout = try allocator.dupe(u8, parsed.value.stdout orelse "");
    errdefer allocator.free(stdout);
    const stderr = try allocator.dupe(u8, parsed.value.stderr orelse "");
    errdefer allocator.free(stderr);
    return .{
        .stdout = stdout,
        .stderr = stderr,
        .exit_code = parsed.value.exit_code orelse -1,
        .truncated = parsed.value.truncated orelse false,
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

    fn roundtripFn(ctx: *anyopaque, allocator: std.mem.Allocator, method: []const u8, path: []const u8, body: ?[]const u8, deadline_ns: ?u64) anyerror!kube.RoundtripResult {
        _ = deadline_ns; // the fake answers instantly; deadline behaviour is HttpTransport's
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
            // getOrPut: re-putting an advancing sequence must not dupe a
            // second key (the map keeps the first; the second would leak).
            const gop = try self.sequence_idx.getOrPut(key);
            if (!gop.found_existing) {
                gop.key_ptr.* = try self.allocator.dupe(u8, key);
            }
            gop.value_ptr.* = idx + 1;
        }
        return .{ .status = r.status, .body = try allocator.dupe(u8, r.body) };
    }

    fn transport(self: *FakeTransport) kube.Transport {
        return .{ .ctx = self, .roundtripFn = roundtripFn };
    }
};

const PENDING_BODY = "{\"status\":{\"phase\":\"Pending\"}}";
const RUNNING_BODY = "{\"status\":{\"phase\":\"Running\",\"podIP\":\"10.42.0.5\"}}";
const DELETING_BODY = "{\"metadata\":{\"deletionTimestamp\":\"2026-12-23T05:46:00Z\"},\"status\":{\"phase\":\"Running\",\"podIP\":\"10.42.0.5\"}}";

test "schedule creates the Pod and waits for Running, returning the IP" {
    var fake = FakeTransport.init(testing.allocator);
    defer fake.deinit();
    try fake.push("POST", "/api/v1/namespaces/sandbox-matrix/pods", 201, "{\"kind\":\"Pod\"}");
    try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods/sb-1", 200, PENDING_BODY);
    try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods/sb-1", 200, RUNNING_BODY);

    const cfg: kube.Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    var fake_exec = FakeTransport.init(testing.allocator);
    defer fake_exec.deinit();
    var rt = ClusterRuntime.init(testing.allocator, fake.transport(), fake_exec.transport(), cfg, "img", "{{SECRET_p0vteyjn}}", 10_000_000_000);
    defer rt.deinit();
    rt.poll_ns = 0; // test mode: no sleeping

    const ip = try rt.schedule("sb-1");
    defer testing.allocator.free(ip);
    try testing.expectEqualStrings("10.42.0.5", ip);
    // Three calls: create + two polls. The create body carries the
    // workbench token as the container env (the cluster leg of the
    // runtime-injection path: the Pod env reaches sandboxd's /proc scan).
    try testing.expectEqual(@as(usize, 3), fake.calls.items.len);
    try testing.expect(std.mem.indexOf(u8, fake.calls.items[0], "\"env\":[{\"name\":\"LOOPX_WORKBENCH_TOKEN\",\"value\":\"{{SECRET_p0vteyjn}}\"}]") != null);
}

test "schedule fails after the wait budget with the Pod still Pending" {
    var fake = FakeTransport.init(testing.allocator);
    defer fake.deinit();
    try fake.push("POST", "/api/v1/namespaces/sandbox-matrix/pods", 201, "{\"kind\":\"Pod\"}");
    try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods/sb-1", 200, PENDING_BODY);

    const cfg: kube.Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    var fake_exec = FakeTransport.init(testing.allocator);
    defer fake_exec.deinit();
    var rt = ClusterRuntime.init(testing.allocator, fake.transport(), fake_exec.transport(), cfg, "img", "", 10_000_000_000);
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
    var rt = ClusterRuntime.init(testing.allocator, fake.transport(), fake_exec.transport(), cfg, "img", "", 10_000_000_000);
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
    var rt = ClusterRuntime.init(testing.allocator, fake.transport(), fake_exec.transport(), cfg, "img", "", 10_000_000_000);
    defer rt.deinit();
    rt.poll_ns = 0;

    const ip = try rt.schedule("sb-1");
    defer testing.allocator.free(ip);
    try testing.expectEqualStrings("10.42.0.5", ip);
}

test "schedule waits out a terminating Pod and recreates (409 with deletionTimestamp)" {
    var fake = FakeTransport.init(testing.allocator);
    defer fake.deinit();
    // The name is taken by a Pod that is already terminating: reclaiming
    // it would adopt an address that is about to be recycled.
    try fake.push("POST", "/api/v1/namespaces/sandbox-matrix/pods", 409, "{\"kind\":\"Status\",\"reason\":\"AlreadyExists\"}");
    try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods/sb-1", 200, DELETING_BODY);
    try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods/sb-1", 404, "{\"kind\":\"Status\"}");
    // The name is free: the create succeeds and the Pod goes Ready.
    try fake.push("POST", "/api/v1/namespaces/sandbox-matrix/pods", 201, "{\"kind\":\"Pod\"}");
    try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods/sb-1", 200, PENDING_BODY);
    try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods/sb-1", 200, RUNNING_BODY);

    const cfg: kube.Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    var fake_exec = FakeTransport.init(testing.allocator);
    defer fake_exec.deinit();
    var rt = ClusterRuntime.init(testing.allocator, fake.transport(), fake_exec.transport(), cfg, "img", "", 10_000_000_000);
    defer rt.deinit();
    rt.poll_ns = 0;

    const ip = try rt.schedule("sb-1");
    defer testing.allocator.free(ip);
    try testing.expectEqualStrings("10.42.0.5", ip);
}

test "schedule refuses to reclaim a Pod that never leaves deletion" {
    var fake = FakeTransport.init(testing.allocator);
    defer fake.deinit();
    try fake.push("POST", "/api/v1/namespaces/sandbox-matrix/pods", 409, "{\"kind\":\"Status\",\"reason\":\"AlreadyExists\"}");
    try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods/sb-1", 200, DELETING_BODY);
    try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods/sb-1", 200, DELETING_BODY);

    const cfg: kube.Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    var fake_exec = FakeTransport.init(testing.allocator);
    defer fake_exec.deinit();
    var rt = ClusterRuntime.init(testing.allocator, fake.transport(), fake_exec.transport(), cfg, "img", "", 10_000_000_000);
    defer rt.deinit();
    rt.poll_ns = 0;

    try testing.expectError(error.PodNotGone, rt.schedule("sb-1"));
}

test "delete tolerates 200 and 404" {
    var fake = FakeTransport.init(testing.allocator);
    defer fake.deinit();
    try fake.push("DELETE", "/api/v1/namespaces/sandbox-matrix/pods/sb-1", 200, "{}");
    try fake.push("DELETE", "/api/v1/namespaces/sandbox-matrix/pods/sb-2", 404, "{\"kind\":\"Status\"}");

    const cfg: kube.Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    var fake_exec = FakeTransport.init(testing.allocator);
    defer fake_exec.deinit();
    var rt = ClusterRuntime.init(testing.allocator, fake.transport(), fake_exec.transport(), cfg, "img", "", 10_000_000_000);
    defer rt.deinit();

    try rt.delete("sb-1");
    try rt.delete("sb-2");
}

test "delete treats 202 as an accepted deletion" {
    var fake = FakeTransport.init(testing.allocator);
    defer fake.deinit();
    try fake.push("DELETE", "/api/v1/namespaces/sandbox-matrix/pods/sb-202", 202, "{\"kind\":\"Status\"}");

    const cfg: kube.Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    var fake_exec = FakeTransport.init(testing.allocator);
    defer fake_exec.deinit();
    var rt = ClusterRuntime.init(testing.allocator, fake.transport(), fake_exec.transport(), cfg, "img", "", 10_000_000_000);
    defer rt.deinit();

    try rt.delete("sb-202");
}

test "phase answers empty for a gone Pod and Running for a live one" {
    var fake = FakeTransport.init(testing.allocator);
    defer fake.deinit();
    try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods/sb-gone", 404, "{\"kind\":\"Status\"}");
    try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods/sb-live", 200, RUNNING_BODY);

    const cfg: kube.Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    var fake_exec = FakeTransport.init(testing.allocator);
    defer fake_exec.deinit();
    var rt = ClusterRuntime.init(testing.allocator, fake.transport(), fake_exec.transport(), cfg, "img", "", 10_000_000_000);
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
    var rt = ClusterRuntime.init(testing.allocator, fake.transport(), fake.transport(), cfg, "img", "", 10_000_000_000);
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

test "exec JSON-escapes the command" {
    var fake = FakeTransport.init(testing.allocator);
    defer fake.deinit();

    const cfg: kube.Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    var rt = ClusterRuntime.init(testing.allocator, fake.transport(), fake.transport(), cfg, "img", "", 10_000_000_000);
    defer rt.deinit();

    try fake.push("POST", "http://10.42.0.5:2024/exec", 200, "{\"stdout\":\"\",\"stderr\":\"\",\"exit_code\":0}");

    // Quotes in the command must arrive JSON-escaped, not break the body.
    const result = try rt.exec("10.42.0.5", "echo \"hi\"", 5);
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    try testing.expect(std.mem.indexOf(u8, fake.calls.items[0], "\"command\":\"echo \\\"hi\\\"\"") != null);
}

test "exec brackets an IPv6 Pod IP in the sandboxd URL" {
    var fake = FakeTransport.init(testing.allocator);
    defer fake.deinit();

    const cfg: kube.Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    var rt = ClusterRuntime.init(testing.allocator, fake.transport(), fake.transport(), cfg, "img", "", 10_000_000_000);
    defer rt.deinit();

    try fake.push("POST", "http://[fd00::5]:2024/exec", 200, "{\"stdout\":\"ok\",\"stderr\":\"\",\"exit_code\":0}");

    const result = try rt.exec("fd00::5", "echo hi", 5);
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    try testing.expect(std.mem.indexOf(u8, fake.calls.items[0], "http://[fd00::5]:2024/exec") != null);
    // IPv4 stays unbracketed (covered by the round-trip test above).
}

test "parseExecResult defaults a missing exit code to -1" {
    const result = try parseExecResult(testing.allocator, "{\"stdout\":\"x\"}");
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    try testing.expectEqual(@as(i32, -1), result.exit_code);
    try testing.expectEqualStrings("x", result.stdout);
    try testing.expect(!result.truncated);
}

test "parseExecResult preserves the truncated flag" {
    const result = try parseExecResult(testing.allocator, "{\"stdout\":\"x\",\"truncated\":true}");
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    try testing.expect(result.truncated);
}

test "schedule does not adopt a terminating Pod that still reports Running" {
    var fake = FakeTransport.init(testing.allocator);
    defer fake.deinit();
    try fake.push("POST", "/api/v1/namespaces/sandbox-matrix/pods", 201, "{\"kind\":\"Pod\"}");
    try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods/sb-term", 200, DELETING_BODY);

    const cfg: kube.Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    var fake_exec = FakeTransport.init(testing.allocator);
    defer fake_exec.deinit();
    var rt = ClusterRuntime.init(testing.allocator, fake.transport(), fake_exec.transport(), cfg, "img", "", 10_000_000_000);
    defer rt.deinit();
    rt.poll_ns = 0;

    try testing.expectError(error.PodNotRunning, rt.schedule("sb-term"));
    // isRunning agrees: terminating is not running.
    try testing.expect(!try rt.isRunning("sb-term"));
}

test "schedule retries the create when the conflicting Pod is already gone" {
    var fake = FakeTransport.init(testing.allocator);
    defer fake.deinit();
    // 409, then the old Pod vanishes before the classification GET
    // (404): schedule must retry the create, not poll a ghost.
    try fake.push("POST", "/api/v1/namespaces/sandbox-matrix/pods", 409, "{\"kind\":\"Status\",\"reason\":\"AlreadyExists\"}");
    try fake.push("POST", "/api/v1/namespaces/sandbox-matrix/pods", 201, "{\"kind\":\"Pod\"}");
    try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods/sb-gone-race", 404, "{\"kind\":\"Status\"}");
    try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods/sb-gone-race", 200, RUNNING_BODY);

    const cfg: kube.Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    var fake_exec = FakeTransport.init(testing.allocator);
    defer fake_exec.deinit();
    var rt = ClusterRuntime.init(testing.allocator, fake.transport(), fake_exec.transport(), cfg, "img", "", 10_000_000_000);
    defer rt.deinit();
    rt.poll_ns = 0;

    const ip = try rt.schedule("sb-gone-race");
    defer testing.allocator.free(ip);
    try testing.expectEqualStrings("10.42.0.5", ip);
}

test "parseExecResult accepts sandboxd output sanitized by the producer" {
    // A command emitting raw 0xff: kube.jsonEscape (the producer
    // encoding) replaces the invalid byte with U+FFFD, so the body
    // handed to the parser is valid JSON and the result survives.
    const escaped = try kube.jsonEscape(testing.allocator, "\xff");
    defer testing.allocator.free(escaped);
    const body = try std.fmt.allocPrint(testing.allocator, "{{\"stdout\":\"{s}\",\"stderr\":\"\",\"exit_code\":0}}", .{escaped});
    defer testing.allocator.free(body);
    const result = try parseExecResult(testing.allocator, body);
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    try testing.expectEqualStrings("\u{fffd}", result.stdout);
}

// ── backend tests ─────────────────────────────────────────────────────────

test "backend createBundle schedules the Pod; start is a no-op; stop deletes" {
    var fake = FakeTransport.init(testing.allocator);
    defer fake.deinit();
    try fake.push("POST", "/api/v1/namespaces/sandbox-matrix/pods", 201, "{\"kind\":\"Pod\"}");
    try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods/sb-1", 200, RUNNING_BODY);
    try fake.push("DELETE", "/api/v1/namespaces/sandbox-matrix/pods/sb-1", 200, "{}");
    // stop confirms absence (404) within the wait budget before .gone.
    try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods/sb-1", 404, "{\"kind\":\"Status\"}");

    const cfg: kube.Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    var fake_exec = FakeTransport.init(testing.allocator);
    defer fake_exec.deinit();
    var rt = ClusterRuntime.init(testing.allocator, fake.transport(), fake_exec.transport(), cfg, "img", "wb-token-0123456789", 10_000_000_000);
    defer rt.deinit();
    rt.poll_ns = 0;

    const b = backend(&rt);
    // createBundle → the create-and-wait schedule (the standalone pair
    // collapses into one operation on the cluster path).
    try b.createBundle("sb-1", "img-override");
    // start: nothing to do — the Pod is already Running.
    try b.start("sb-1");
    // stop → deletePod, confirmed gone.
    const outcome = try b.stop("sb-1");
    try std.testing.expectEqual(runtime.StopOutcome.gone, outcome);
}

test "backend listSandboxes maps Pod items to containers; sleep/wake refuse" {
    var fake = FakeTransport.init(testing.allocator);
    defer fake.deinit();
    try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods?labelSelector=app%3Dk8e-sandbox,k8e-sandbox%2Fmanaged%3Dtrue", 200,
        \\{"items":[
        \\  {"metadata":{"name":"sb-1"},"status":{"phase":"Running"}},
        \\  {"metadata":{"name":"sb-2"},"status":{"phase":"Pending"}}
        \\]}
    );

    const cfg: kube.Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    var fake_exec = FakeTransport.init(testing.allocator);
    defer fake_exec.deinit();
    var rt = ClusterRuntime.init(testing.allocator, fake.transport(), fake_exec.transport(), cfg, "img", "", 10_000_000_000);
    defer rt.deinit();
    rt.poll_ns = 0;

    const b = backend(&rt);
    const rows = try b.listSandboxes(testing.allocator);
    defer runtime.Runtime.freeContainersAlloc(testing.allocator, rows);
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqualStrings("sb-1", rows[0].id);
    // Pod phases are normalized into runsc's lowercase status
    // vocabulary — the reconcile classifier compares against "running".
    try std.testing.expectEqualStrings("running", rows[0].state);
    try std.testing.expectEqualStrings("pending", rows[1].state);

    // checkpoint/restore are gVisor host features the cluster path
    // does not expose: a loud Unsupported, never a silent success.
    try std.testing.expectError(error.UnsupportedByCluster, b.checkpoint("sb-1"));
    try std.testing.expectError(error.UnsupportedByCluster, b.restore("sb-1"));
}

test "backend createBundle maps the standalone default rootfs to the cluster image" {
    var fake = FakeTransport.init(testing.allocator);
    defer fake.deinit();
    try fake.push("POST", "/api/v1/namespaces/sandbox-matrix/pods", 201, "{\"kind\":\"Pod\"}");
    try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods/sb-1", 200, RUNNING_BODY);

    const cfg: kube.Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    var fake_exec = FakeTransport.init(testing.allocator);
    defer fake_exec.deinit();
    var rt = ClusterRuntime.init(testing.allocator, fake.transport(), fake_exec.transport(), cfg, "cluster-image", "", 10_000_000_000);
    defer rt.deinit();
    rt.poll_ns = 0;

    const b = backend(&rt);
    // The shared callers default the rootfs argument to "" or the
    // standalone staged path: both mean the configured cluster image
    // (K8E_SANDBOX_IMAGE), never a host filesystem path as the Pod
    // image.
    try b.createBundle("sb-1", "");
    try testing.expect(std.mem.indexOf(u8, fake.calls.items[0], "\"image\":\"cluster-image\"") != null);
    // The create sequence replays its last canned responses: POST +
    // the Running poll again.
    try b.createBundle("sb-1", config.default_rootfs);
    try testing.expect(std.mem.indexOf(u8, fake.calls.items[2], "\"image\":\"cluster-image\"") != null);
    // An explicit image override rides through unchanged.
    try b.createBundle("sb-1", "registry.example/agent:v1");
    try testing.expect(std.mem.indexOf(u8, fake.calls.items[4], "\"image\":\"registry.example/agent:v1\"") != null);
}

test "reconcile.collect reads a healthy cluster Actor as zero drift" {
    const reconcile = @import("reconcile.zig");
    const state = @import("state.zig");

    var fake = FakeTransport.init(testing.allocator);
    defer fake.deinit();
    try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods?labelSelector=app%3Dk8e-sandbox,k8e-sandbox%2Fmanaged%3Dtrue", 200,
        \\{"items":[{"metadata":{"name":"ac-000001"},"status":{"phase":"Running"}}]}
    );

    const cfg: kube.Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    var fake_exec = FakeTransport.init(testing.allocator);
    defer fake_exec.deinit();
    var rt = ClusterRuntime.init(testing.allocator, fake.transport(), fake_exec.transport(), cfg, "img", "", 10_000_000_000);
    defer rt.deinit();
    rt.poll_ns = 0;

    var store = state.Store.init(testing.allocator);
    defer store.deinit();
    const worker_id = try store.createWorker(2, 0);
    defer testing.allocator.free(worker_id);
    const scheduled = try store.scheduleActor("t", "agent", 0);
    defer testing.allocator.free(scheduled.id);
    defer testing.allocator.free(scheduled.worker_id);

    // A running Actor whose Pod lists Running must read as matched:
    // the Pod phase is normalized into runsc's lowercase status
    // vocabulary, or every healthy cluster Actor reports as drift.
    const report = try reconcile.collect(testing.allocator, &store, backend(&rt));
    defer report.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), report.items.len);
}

test "podURL brackets IPv6 Pod IPs and leaves IPv4 unbracketed" {
    const v6 = try podURL(testing.allocator, "fd00::1", 8796, "/chat");
    defer testing.allocator.free(v6);
    try testing.expectEqualStrings("http://[fd00::1]:8796/chat", v6);
    const v4 = try podURL(testing.allocator, "10.42.0.5", 8796, "/chat");
    defer testing.allocator.free(v4);
    try testing.expectEqualStrings("http://10.42.0.5:8796/chat", v4);
}

test "proxyLocation rewrites Pod workbench redirects to the /w/{id}/ surface" {
    const v4 = try proxyLocation(testing.allocator, "ac-1", "10.42.0.5", "http://10.42.0.5:8796/chat?x=1");
    defer testing.allocator.free(v4);
    try testing.expectEqualStrings("/w/ac-1/chat?x=1", v4);

    const v6 = try proxyLocation(testing.allocator, "ac-1", "fd00::1", "http://[fd00::1]:8796/");
    defer testing.allocator.free(v6);
    try testing.expectEqualStrings("/w/ac-1/", v6);

    const path = try proxyLocation(testing.allocator, "ac-1", "10.42.0.5", "/chat");
    defer testing.allocator.free(path);
    try testing.expectEqualStrings("/w/ac-1/chat", path);

    const external = try proxyLocation(testing.allocator, "ac-1", "10.42.0.5", "https://elsewhere.example/x");
    defer testing.allocator.free(external);
    try testing.expectEqualStrings("https://elsewhere.example/x", external);
}

test "backend stop requires confirmed absence before answering gone" {
    var fake = FakeTransport.init(testing.allocator);
    defer fake.deinit();
    try fake.push("DELETE", "/api/v1/namespaces/sandbox-matrix/pods/sb-1", 202, "{}");
    // The Pod still lists: accepted deletion is not confirmed absence.
    try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods/sb-1", 200, RUNNING_BODY);

    const cfg: kube.Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    var fake_exec = FakeTransport.init(testing.allocator);
    defer fake_exec.deinit();
    var rt = ClusterRuntime.init(testing.allocator, fake.transport(), fake_exec.transport(), cfg, "img", "", 10_000_000_000);
    defer rt.deinit();
    rt.poll_ns = 0;

    try testing.expectError(error.PodNotGone, backend(&rt).stop("sb-1"));
}

test "backend createBundle rolls back a Pod whose Running wait failed" {
    const cfg: kube.Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };

    // Cleanup confirms 404: the caller's .nothing_created rollback is
    // valid and the original wait error is returned.
    {
        var fake = FakeTransport.init(testing.allocator);
        defer fake.deinit();
        try fake.push("POST", "/api/v1/namespaces/sandbox-matrix/pods", 201, "{\"kind\":\"Pod\"}");
        try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods/sb-1", 200, PENDING_BODY);
        try fake.push("DELETE", "/api/v1/namespaces/sandbox-matrix/pods/sb-1", 200, "{}");
        try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods/sb-1", 404, "{\"kind\":\"Status\"}");

        var fake_exec = FakeTransport.init(testing.allocator);
        defer fake_exec.deinit();
        var rt = ClusterRuntime.init(testing.allocator, fake.transport(), fake_exec.transport(), cfg, "img", "", 10_000_000_000);
        defer rt.deinit();
        rt.poll_ns = 0;

        try testing.expectError(error.PodNotRunning, backend(&rt).createBundle("sb-1", "img"));
        // The rollback deleted the Pod and polled for its absence
        // (returning the original error, not PodCleanupIncomplete,
        // proves the 404 was observed).
        var saw_delete = false;
        for (fake.calls.items) |call| {
            if (std.mem.startsWith(u8, call, "DELETE ")) saw_delete = true;
        }
        try testing.expect(saw_delete);
        try testing.expect(std.mem.startsWith(u8, fake.calls.items[fake.calls.items.len - 1], "GET "));
    }

    // Cleanup cannot confirm absence: signal PodCleanupIncomplete so
    // api.zig/warm_pool retain Actor tracking rather than orphaning a
    // surviving Pod.
    {
        var fake = FakeTransport.init(testing.allocator);
        defer fake.deinit();
        try fake.push("POST", "/api/v1/namespaces/sandbox-matrix/pods", 201, "{\"kind\":\"Pod\"}");
        try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods/sb-1", 200, PENDING_BODY);
        try fake.push("DELETE", "/api/v1/namespaces/sandbox-matrix/pods/sb-1", 200, "{}");

        var fake_exec = FakeTransport.init(testing.allocator);
        defer fake_exec.deinit();
        var rt = ClusterRuntime.init(testing.allocator, fake.transport(), fake_exec.transport(), cfg, "img", "", 10_000_000_000);
        defer rt.deinit();
        rt.poll_ns = 0;

        try testing.expectError(error.PodCleanupIncomplete, backend(&rt).createBundle("sb-1", "img"));
    }
}

test "resource-aware scheduling picks the least-loaded node by utilisation" {
    var fake = FakeTransport.init(testing.allocator);
    defer fake.deinit();
    // node-a: 8 CPU / 16Gi; node-b: 4 CPU / 8Gi with one Pod using
    // 500m/512Mi. A 500m/512Mi Pod has lower utilisation on node-a.
    try fake.push("GET", "/api/v1/nodes", 200,
        \\{"items":[
        \\  {"metadata":{"name":"node-a"},"status":{"conditions":[{"type":"Ready","status":"True"}],"allocatable":{"cpu":"8","memory":"16Gi"}}},
        \\  {"metadata":{"name":"node-b"},"status":{"conditions":[{"type":"Ready","status":"True"}],"allocatable":{"cpu":"4","memory":"8Gi"}}}
        \\]}
    );
    try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods?labelSelector=app%3Dk8e-sandbox,k8e-sandbox%2Fmanaged%3Dtrue", 200,
        \\{"items":[
        \\  {"metadata":{"name":"sb-old"},"spec":{"nodeName":"node-b","containers":[{"resources":{"requests":{"cpu":"500m","memory":"512Mi"}}}]},"status":{"phase":"Running"}}
        \\]}
    );
    try fake.push("POST", "/api/v1/namespaces/sandbox-matrix/pods", 201, "{\"kind\":\"Pod\"}");
    try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods/sb-1", 200, RUNNING_BODY);

    const cfg: kube.Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    var fake_exec = FakeTransport.init(testing.allocator);
    defer fake_exec.deinit();
    var rt = ClusterRuntime.init(testing.allocator, fake.transport(), fake_exec.transport(), cfg, "img", "", 10_000_000_000);
    defer rt.deinit();
    rt.poll_ns = 0;
    rt.cpu_request_millis = 500;
    rt.memory_request_bytes = 512 * 1024 * 1024;

    const ip = try rt.schedule("sb-1");
    defer testing.allocator.free(ip);
    // Pinned to node-a; the create body carries the resource requests.
    const body = fake.calls.items[2];
    try testing.expect(std.mem.indexOf(u8, body, "\"nodeName\":\"node-a\"") != null);
    try testing.expect(std.mem.indexOf(u8, body, "\"cpu\":\"500m\"") != null);
    try testing.expect(std.mem.indexOf(u8, body, "\"memory\":\"512Mi\"") != null);
}

test "oversubscription lets a node commit beyond allocatable" {
    // One node, 4 CPU / 8Gi. A 500m/512Mi Pod: at 100% the 8th Pod
    // (used 3500m) leaves 500m → fits exactly; the 9th does not.
    // At 200% capacity is 8000m, so the 9th fits.
    const make_rt = struct {
        fn make(fake: *FakeTransport, exec: *FakeTransport, pct: u32) ClusterRuntime {
            const cfg: kube.Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
            var rt = ClusterRuntime.init(testing.allocator, fake.transport(), exec.transport(), cfg, "img", "", 10_000_000_000);
            rt.poll_ns = 0;
            rt.cpu_request_millis = 500;
            rt.memory_request_bytes = 512 * 1024 * 1024;
            rt.oversubscription_pct = pct;
            return rt;
        }
    };
    const node_json =
        \\{"items":[{"metadata":{"name":"node-a"},"status":{"conditions":[{"type":"Ready","status":"True"}],"allocatable":{"cpu":"4","memory":"8Gi"}}}]}
    ;
    // 7 existing Pods on node-a = 3500m / 3.5Gi.
    const seven_pods =
        \\{"items":[
        \\  {"metadata":{"name":"p1"},"spec":{"nodeName":"node-a","containers":[{"resources":{"requests":{"cpu":"500m","memory":"512Mi"}}}]}},
        \\  {"metadata":{"name":"p2"},"spec":{"nodeName":"node-a","containers":[{"resources":{"requests":{"cpu":"500m","memory":"512Mi"}}}]}},
        \\  {"metadata":{"name":"p3"},"spec":{"nodeName":"node-a","containers":[{"resources":{"requests":{"cpu":"500m","memory":"512Mi"}}}]}},
        \\  {"metadata":{"name":"p4"},"spec":{"nodeName":"node-a","containers":[{"resources":{"requests":{"cpu":"500m","memory":"512Mi"}}}]}},
        \\  {"metadata":{"name":"p5"},"spec":{"nodeName":"node-a","containers":[{"resources":{"requests":{"cpu":"500m","memory":"512Mi"}}}]}},
        \\  {"metadata":{"name":"p6"},"spec":{"nodeName":"node-a","containers":[{"resources":{"requests":{"cpu":"500m","memory":"512Mi"}}}]}},
        \\  {"metadata":{"name":"p7"},"spec":{"nodeName":"node-a","containers":[{"resources":{"requests":{"cpu":"500m","memory":"512Mi"}}}]}}
        \\]}
    ;
    // 8 existing Pods = 4000m: at 100% a new Pod does not fit.
    const eight_pods =
        \\{"items":[
        \\  {"metadata":{"name":"p1"},"spec":{"nodeName":"node-a","containers":[{"resources":{"requests":{"cpu":"500m","memory":"512Mi"}}}]}},
        \\  {"metadata":{"name":"p2"},"spec":{"nodeName":"node-a","containers":[{"resources":{"requests":{"cpu":"500m","memory":"512Mi"}}}]}},
        \\  {"metadata":{"name":"p3"},"spec":{"nodeName":"node-a","containers":[{"resources":{"requests":{"cpu":"500m","memory":"512Mi"}}}]}},
        \\  {"metadata":{"name":"p4"},"spec":{"nodeName":"node-a","containers":[{"resources":{"requests":{"cpu":"500m","memory":"512Mi"}}}]}},
        \\  {"metadata":{"name":"p5"},"spec":{"nodeName":"node-a","containers":[{"resources":{"requests":{"cpu":"500m","memory":"512Mi"}}}]}},
        \\  {"metadata":{"name":"p6"},"spec":{"nodeName":"node-a","containers":[{"resources":{"requests":{"cpu":"500m","memory":"512Mi"}}}]}},
        \\  {"metadata":{"name":"p7"},"spec":{"nodeName":"node-a","containers":[{"resources":{"requests":{"cpu":"500m","memory":"512Mi"}}}]}},
        \\  {"metadata":{"name":"p8"},"spec":{"nodeName":"node-a","containers":[{"resources":{"requests":{"cpu":"500m","memory":"512Mi"}}}]}}
        \\]}
    ;

    // 100%: 8 existing + new = 4500m > 4000m → exhausted.
    {
        var fake = FakeTransport.init(testing.allocator);
        defer fake.deinit();
        try fake.push("GET", "/api/v1/nodes", 200, node_json);
        try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods?labelSelector=app%3Dk8e-sandbox,k8e-sandbox%2Fmanaged%3Dtrue", 200, eight_pods);
        var fake_exec = FakeTransport.init(testing.allocator);
        defer fake_exec.deinit();
        var rt = make_rt.make(&fake, &fake_exec, 100);
        defer rt.deinit();
        try testing.expectError(error.NodeCapacityExhausted, rt.pickNode("sb-1", std.math.maxInt(u64)));
    }
    // 200%: capacity 8000m → the 9th Pod fits.
    {
        var fake = FakeTransport.init(testing.allocator);
        defer fake.deinit();
        try fake.push("GET", "/api/v1/nodes", 200, node_json);
        try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods?labelSelector=app%3Dk8e-sandbox,k8e-sandbox%2Fmanaged%3Dtrue", 200, eight_pods);
        var fake_exec = FakeTransport.init(testing.allocator);
        defer fake_exec.deinit();
        var rt = make_rt.make(&fake, &fake_exec, 200);
        defer rt.deinit();
        const picked = try rt.pickNode("sb-1", std.math.maxInt(u64));
        defer testing.allocator.free(picked);
        try testing.expectEqualStrings("node-a", picked);
    }
    // 100% with 7 existing Pods: 3500m + 500m = 4000m fits.
    {
        var fake = FakeTransport.init(testing.allocator);
        defer fake.deinit();
        try fake.push("GET", "/api/v1/nodes", 200, node_json);
        try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods?labelSelector=app%3Dk8e-sandbox,k8e-sandbox%2Fmanaged%3Dtrue", 200, seven_pods);
        var fake_exec = FakeTransport.init(testing.allocator);
        defer fake_exec.deinit();
        var rt = make_rt.make(&fake, &fake_exec, 100);
        defer rt.deinit();
        const picked = try rt.pickNode("sb-1", std.math.maxInt(u64));
        defer testing.allocator.free(picked);
        try testing.expectEqualStrings("node-a", picked);
    }
}

test "resource-aware scheduling ignores terminal Pods and defaults missing requests" {
    var fake = FakeTransport.init(testing.allocator);
    defer fake.deinit();
    // node-a: 1 CPU / 1Gi. Pods:
    //   - one Failed Pod (does not count)
    //   - one Succeeded Pod (does not count)
    //   - one Pod with no requests (counts the configured default
    //     500m/512Mi)
    //   - one Pod with only cpu (memory defaults to 512Mi)
    // So used = 1000m CPU (2 pods × 500m) and 1024Mi memory.
    // A new 500m/512Mi Pod would exceed 1000m → exhausted.
    try fake.push("GET", "/api/v1/nodes", 200,
        \\{"items":[{"metadata":{"name":"node-a"},"status":{"conditions":[{"type":"Ready","status":"True"}],"allocatable":{"cpu":"1","memory":"1Gi"}}}]}
    );
    try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods?labelSelector=app%3Dk8e-sandbox,k8e-sandbox%2Fmanaged%3Dtrue", 200,
        \\{"items":[
        \\  {"metadata":{"name":"p-failed"},"spec":{"nodeName":"node-a"},"status":{"phase":"Failed"}},
        \\  {"metadata":{"name":"p-done"},"spec":{"nodeName":"node-a"},"status":{"phase":"Succeeded"}},
        \\  {"metadata":{"name":"p-noreq"},"spec":{"nodeName":"node-a"},"status":{"phase":"Running"}},
        \\  {"metadata":{"name":"p-cpuonly"},"spec":{"nodeName":"node-a","containers":[{"resources":{"requests":{"cpu":"500m"}}}]},"status":{"phase":"Running"}}
        \\]}
    );
    const cfg: kube.Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    var fake_exec = FakeTransport.init(testing.allocator);
    defer fake_exec.deinit();
    var rt = ClusterRuntime.init(testing.allocator, fake.transport(), fake_exec.transport(), cfg, "img", "", 10_000_000_000);
    defer rt.deinit();
    rt.poll_ns = 0;
    rt.cpu_request_millis = 500;
    rt.memory_request_bytes = 512 * 1024 * 1024;

    try testing.expectError(error.NodeCapacityExhausted, rt.pickNode("sb-1", std.math.maxInt(u64)));
}

test "resource-aware scheduling skips a node with no declared allocatable" {
    var fake = FakeTransport.init(testing.allocator);
    defer fake.deinit();
    try fake.push("GET", "/api/v1/nodes", 200,
        \\{"items":[
        \\  {"metadata":{"name":"node-a"},"status":{"conditions":[{"type":"Ready","status":"True"}]}},
        \\  {"metadata":{"name":"node-b"},"status":{"conditions":[{"type":"Ready","status":"True"}],"allocatable":{"cpu":"2","memory":"4Gi"}}}
        \\]}
    );
    try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods?labelSelector=app%3Dk8e-sandbox,k8e-sandbox%2Fmanaged%3Dtrue", 200, "{\"items\":[]}");

    const cfg: kube.Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    var fake_exec = FakeTransport.init(testing.allocator);
    defer fake_exec.deinit();
    var rt = ClusterRuntime.init(testing.allocator, fake.transport(), fake_exec.transport(), cfg, "img", "", 10_000_000_000);
    defer rt.deinit();
    rt.poll_ns = 0;
    rt.cpu_request_millis = 500;

    const picked = try rt.pickNode("sb-1", std.math.maxInt(u64));
    defer testing.allocator.free(picked);
    // node-a has no allocatable: unknown capacity is never treated as
    // unlimited — node-b is the only candidate.
    try testing.expectEqualStrings("node-b", picked);
}

test "backend scheduling pins to the least-loaded node under the budget" {
    var fake = FakeTransport.init(testing.allocator);
    defer fake.deinit();
    // Two nodes; two Pods already on node-b (from the inventory scan),
    // none on node-a.
    try fake.push("GET", "/api/v1/nodes", 200,
        \\{"items":[
        \\  {"metadata":{"name":"node-a"},"status":{"conditions":[{"type":"Ready","status":"True"}]}},
        \\  {"metadata":{"name":"node-b"},"status":{"conditions":[{"type":"Ready","status":"True"}]}}
        \\]}
    );
    try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods?labelSelector=app%3Dk8e-sandbox,k8e-sandbox%2Fmanaged%3Dtrue", 200,
        \\{"items":[
        \\  {"spec":{"nodeName":"node-b"},"status":{"phase":"Running"}},
        \\  {"spec":{"nodeName":"node-b"},"status":{"phase":"Running"}}
        \\]}
    );
    try fake.push("POST", "/api/v1/namespaces/sandbox-matrix/pods", 201, "{\"kind\":\"Pod\"}");
    try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods/sb-1", 200, RUNNING_BODY);

    const cfg: kube.Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    var fake_exec = FakeTransport.init(testing.allocator);
    defer fake_exec.deinit();
    var rt = ClusterRuntime.init(testing.allocator, fake.transport(), fake_exec.transport(), cfg, "img", "", 10_000_000_000);
    defer rt.deinit();
    rt.poll_ns = 0;
    rt.nodes_budget = 4;

    const ip = try rt.schedule("sb-1");
    defer testing.allocator.free(ip);
    // The create body pins node-a (the least-loaded node).
    try testing.expect(std.mem.indexOf(u8, fake.calls.items[2], "\"nodeName\":\"node-a\"") != null);
}

test "takeOver fails closed on inventory errors and on no Ready nodes" {
    var store = state_mod.Store.init(testing.allocator);
    defer store.deinit();
    var active = std.StringHashMap(void).init(testing.allocator);
    defer active.deinit();

    // Inventory failure: no Pod is deleted.
    var fake = FakeTransport.init(testing.allocator);
    defer fake.deinit();
    try fake.push("GET", "/api/v1/nodes", 500, "{}");
    const cfg: kube.Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    var fake_exec = FakeTransport.init(testing.allocator);
    defer fake_exec.deinit();
    var rt = ClusterRuntime.init(testing.allocator, fake.transport(), fake_exec.transport(), cfg, "img", "", 10_000_000_000);
    defer rt.deinit();
    rt.poll_ns = 0;
    try testing.expectError(error.NodeListFailed, rt.takeOver(testing.allocator, &store, &active));
    for (fake.calls.items) |call| {
        try testing.expect(!std.mem.startsWith(u8, call, "DELETE "));
    }

    // No Ready nodes at all: fail-closed rather than evicting Pods
    // with nowhere to schedule them.
    var fake2 = FakeTransport.init(testing.allocator);
    defer fake2.deinit();
    try fake2.push("GET", "/api/v1/nodes", 200,
        \\{"items":[{"metadata":{"name":"n1"},"status":{"conditions":[{"type":"Ready","status":"False"}]}}]}
    );
    var rt2 = ClusterRuntime.init(testing.allocator, fake2.transport(), fake_exec.transport(), cfg, "img", "", 10_000_000_000);
    defer rt2.deinit();
    rt2.poll_ns = 0;
    try testing.expectError(error.NoReadyNodes, rt2.takeOver(testing.allocator, &store, &active));
    for (fake2.calls.items) |call| {
        try testing.expect(!std.mem.startsWith(u8, call, "DELETE "));
    }
}

test "takeOver deletes dead-node Pods and reschedules active Actors on Ready nodes" {
    var fake = FakeTransport.init(testing.allocator);
    defer fake.deinit();
    const nodes_path = "/api/v1/nodes";
    const pods_path = "/api/v1/namespaces/sandbox-matrix/pods?labelSelector=app%3Dk8e-sandbox,k8e-sandbox%2Fmanaged%3Dtrue";
    const NODES = "{\"items\":[{\"metadata\":{\"name\":\"node-a\"},\"status\":{\"conditions\":[{\"type\":\"Ready\",\"status\":\"True\"}]}},{\"metadata\":{\"name\":\"node-dead\"},\"status\":{\"conditions\":[{\"type\":\"Ready\",\"status\":\"False\"}]}}]}";
    // First inventory: node-dead is NotReady; ac-000001 (active) is
    // pinned to it.
    try fake.push("GET", nodes_path, 200, NODES);
    try fake.push("GET", pods_path, 200,
        \\{"items":[
        \\  {"metadata":{"name":"ac-000001"},"spec":{"nodeName":"node-dead"},"status":{"phase":"Running"}}
        \\]}
    );
    try fake.push("DELETE", "/api/v1/namespaces/sandbox-matrix/pods/ac-000001", 200, "{}");
    try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods/ac-000001", 404, "{\"kind\":\"Status\"}");
    // The reschedule's pickNode inventory: only node-a is Ready.
    try fake.push("GET", nodes_path, 200, NODES);
    try fake.push("GET", pods_path, 200, "{\"items\":[]}");
    try fake.push("POST", "/api/v1/namespaces/sandbox-matrix/pods", 201, "{\"kind\":\"Pod\"}");
    try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods/ac-000001", 200, RUNNING_BODY);

    const cfg: kube.Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    var fake_exec = FakeTransport.init(testing.allocator);
    defer fake_exec.deinit();
    var rt = ClusterRuntime.init(testing.allocator, fake.transport(), fake_exec.transport(), cfg, "img", "", 10_000_000_000);
    defer rt.deinit();
    rt.poll_ns = 0;
    rt.nodes_budget = 4;

    var store = state_mod.Store.init(testing.allocator);
    defer store.deinit();
    const wid = try store.createWorker(4, 0);
    testing.allocator.free(wid);
    const actor = try store.scheduleActor("t", "a", 0);
    defer testing.allocator.free(actor.id);
    defer testing.allocator.free(actor.worker_id);
    var active = try store.activeActorIds(testing.allocator);
    defer {
        var it = active.keyIterator();
        while (it.next()) |k| testing.allocator.free(k.*);
        active.deinit();
    }

    const report = try rt.takeOver(testing.allocator, &store, &active);
    defer testing.allocator.free(report.body);
    try testing.expect(std.mem.indexOf(u8, report.body, "\"readyNodes\":1") != null);
    try testing.expect(std.mem.indexOf(u8, report.body, "\"takenOver\":1") != null);
    try testing.expect(std.mem.indexOf(u8, report.body, "\"failed\":0") != null);
    try testing.expect(std.mem.indexOf(u8, report.body, "\"result\":\"taken_over\"") != null);
    // The replacement Pod was pinned to the Ready node.
    var saw_pin = false;
    for (fake.calls.items) |call| {
        if (std.mem.startsWith(u8, call, "POST ") and std.mem.indexOf(u8, call, "\"nodeName\":\"node-a\"") != null) saw_pin = true;
    }
    try testing.expect(saw_pin);
}

test "backend scheduling refuses to overload a full cluster" {
    var fake = FakeTransport.init(testing.allocator);
    defer fake.deinit();
    // One node already at the budget of 1.
    try fake.push("GET", "/api/v1/nodes", 200,
        \\{"items":[{"metadata":{"name":"node-a"},"status":{"conditions":[{"type":"Ready","status":"True"}]}}]}
    );
    try fake.push("GET", "/api/v1/namespaces/sandbox-matrix/pods?labelSelector=app%3Dk8e-sandbox,k8e-sandbox%2Fmanaged%3Dtrue", 200,
        \\{"items":[{"spec":{"nodeName":"node-a"},"status":{"phase":"Running"}}]}
    );

    const cfg: kube.Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    var fake_exec = FakeTransport.init(testing.allocator);
    defer fake_exec.deinit();
    var rt = ClusterRuntime.init(testing.allocator, fake.transport(), fake_exec.transport(), cfg, "img", "", 10_000_000_000);
    defer rt.deinit();
    rt.poll_ns = 0;
    rt.nodes_budget = 1;

    try std.testing.expectError(error.NodeCapacityExhausted, rt.schedule("sb-1"));
}
