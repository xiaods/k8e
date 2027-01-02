//! k8e-sandbox core service — Phase 0 skeleton (KIP-35).
//!
//! One process that owns the sandbox lifecycle (KIP-35 D1). This skeleton
//! ships the shape, not the Worker: an HTTP fleet plane (register/list/
//! get/delete sandboxes, fleet index, workbench proxy seam) over an
//! in-memory store persisted to a JSON state file. The standalone
//! containerd/gVisor Worker (Spike A) and the authenticated workbench
//! proxy (Spike B) land on top of this.
//!
//! Commit protocol: a mutating request is persisted BEFORE it is
//! acknowledged. Only a change recoverable from the state file may be
//! answered with 201/200; when the persist fails, the in-memory mutation
//! is rolled back and the client gets a 500 instead of a false success.
//! Snapshots are published under a persist lock with a mutation sequence,
//! so concurrent handlers can neither share the tmp file nor publish an
//! older snapshot over a newer one. And only a missing state file is a
//! first boot: any other load failure stops startup with the existing
//! file untouched, so a broken restore can never be "fixed" by an empty
//! registry overwriting the last good snapshot.
//!
//! Linux-only, like sandboxd: the socket loop and state-file I/O use raw
//! std.os.linux syscalls because the std file/socket API is in flux; the
//! repo builds with Zig 0.17.1 everywhere (CI, release, and local).
//! Everything testable lives in host-portable modules (state.zig, api.zig,
//! httpio.zig) and is covered by `zig build test`.

const std = @import("std");
const api = @import("api.zig");
const images = @import("images.zig");
const registry = @import("registry.zig");
const runtime = @import("runtime.zig");
const config = @import("config.zig");
const httpio = @import("httpio.zig");
const state = @import("state.zig");
const cluster_runtime = @import("cluster_runtime.zig");
const kube = @import("kube.zig");
const leader_election = @import("leader_election.zig");
const warm_pool = @import("warm_pool.zig");
const reconcile = @import("reconcile.zig");

/// syscallErrno decodes a raw std.os.linux syscall result into its errno,
/// or null when the syscall succeeded. socket/bind/listen/accept4 return
/// usize with the errno encoded as the unsigned two's-complement
/// negation in Zig 0.17.1: narrowing the raw value before decoding hides
/// failures (an occupied port silently bypasses the bind check) and traps
/// in ReleaseSafe.
fn syscallErrno(rc: anytype) ?std.posix.E {
    const T = @TypeOf(rc);
    const info = @typeInfo(T);
    if (info != .int) @compileError("syscallErrno: expected int, got " ++ @typeName(T));
    const signed: isize = if (info.int.signedness == .signed) rc else @bitCast(rc);
    if (signed >= 0) return null;
    // @enumFromInt (not 0.17's @fromBackingInt) is the spelling the
    // repo's Zig 0.17.1 std documents for enum-from-tag conversion; the
    // backing int is spelled out because @intCast cannot infer it
    // through @enumFromInt.
    const Errno = std.posix.E;
    const Backing = @typeInfo(Errno).@"enum".tag_type;
    // @enumFromInt with an explicit @as on the backing type: portable
    // across the two supported Zig versions (0.17 renamed the builtin
    // that used to do this directly).
    return @enumFromInt(@as(Backing, @intCast(-signed)));
}

/// parseIPv4 parses a dotted-quad address into the big-endian u32 the raw
/// socket bind expects, or null when the text is not a valid IPv4 address.
fn parseIPv4(text: []const u8) ?u32 {
    var out: u32 = 0;
    var it = std.mem.splitScalar(u8, text, '.');
    var count: usize = 0;
    while (it.next()) |part| {
        if (count == 4) return null;
        count += 1;
        const octet = std.fmt.parseInt(u8, part, 10) catch return null;
        out = (out << 8) | octet;
    }
    if (count != 4) return null;
    return out;
}

/// listenAddr resolves the bind address: K8E_SANDBOX_LISTEN_ADDR overrides
/// config.listen_addr (127.0.0.1). The standalone default stays loopback —
/// the listener is plaintext HTTP with no auth yet — while the cluster
/// install sets 0.0.0.0 so the kubelet probe and the Service can reach the
/// Pod IP. An invalid explicit value fails startup rather than silently
/// binding somewhere the operator did not ask for.
fn listenAddr() !u32 {
    const default = parseIPv4(config.listen_addr) orelse return error.InvalidListenAddr;
    const raw = std.c.getenv("K8E_SANDBOX_LISTEN_ADDR") orelse return default;
    const text = std.mem.sliceTo(raw, 0);
    if (text.len == 0) return default;
    return parseIPv4(text) orelse error.InvalidListenAddr;
}

pub fn main() !void {
    // Production runs on a page allocator: the DebugAllocator here costs
    // ~2x memory for a long-lived daemon (same trade-off as sandboxd).
    // Debug builds keep the guarded allocator so CI unit tests still catch
    // ownership bugs.
    var gpa_state: std.heap.DebugAllocator(.{}) = undefined;
    const allocator: std.mem.Allocator = if (std.debug.runtime_safety) blk: {
        gpa_state = .{};
        break :blk gpa_state.allocator();
    } else std.heap.page_allocator;
    defer {
        if (std.debug.runtime_safety) _ = gpa_state.deinit();
    }

    // A response write to a peer that already hung up must not kill the
    // daemon: SIGPIPE's default disposition terminates the process before
    // persistStore can run. Ignore it; write() then fails with EPIPE and
    // is logged like any other error.
    ignoreSigpipe();

    // Load persisted state. Only a missing state file is a first boot.
    var store: state.Store = blk: {
        const maybe_bytes = loadStateFile(allocator, config.state_dir) catch |err| {
            std.log.err("state file {s} unreadable ({s}); refusing to start with an empty registry — fix or remove the file first", .{ config.state_dir, @errorName(err) });
            return err;
        };
        if (maybe_bytes) |bytes| {
            defer allocator.free(bytes);
            const loaded = state.Store.fromJSON(allocator, bytes) catch |err| {
                std.log.err("state file {s} corrupt ({s}); refusing to start and overwrite it — fix or remove the file first", .{ config.state_dir, @errorName(err) });
                return err;
            };
            std.log.info("loaded {d} sandbox(es) from {s}", .{ loaded.sandboxes.items.len, config.state_dir });
            break :blk loaded;
        }
        std.log.info("no state file at {s}; starting with an empty registry", .{config.state_dir});
        break :blk state.Store.init(allocator);
    };
    defer store.deinit();

    // The service-side Worker switch (KIP-35 D4): K8E_SANDBOX_KUBE_API
    // set → cluster mode (Pod-per-Actor over the k8s API); unset →
    // standalone (runsc subprocesses). One seam, two backends — the
    // routes, warm pool, and reconciliation drive either through
    // runtime.Backend.
    var threaded_rt = std.Io.Threaded.init(allocator, .{});
    defer threaded_rt.deinit();

    // The workbench credential the /w/{id}/ proxy presents (cluster:
    // injected from the k8e-sandbox-workbench Secret; standalone: the
    // operator's env — the same value the sandbox launchers inject).
    var workbench_token: []const u8 = "";
    if (std.c.getenv("K8E_SANDBOX_WORKBENCH_TOKEN")) |tok| {
        const t = std.mem.sliceTo(tok, 0);
        if (t.len >= 16) workbench_token = try allocator.dupe(u8, t);
    }
    defer if (workbench_token.len > 0) allocator.free(workbench_token);

    // The sandbox image cluster Actors run (the standalone path stages
    // rootfs tarballs through /v1/images instead).
    var cluster_image: []const u8 = "ghcr.io/xiaods/k8e-sandbox:latest";
    if (std.c.getenv("K8E_SANDBOX_IMAGE")) |img| {
        const v = std.mem.sliceTo(img, 0);
        if (v.len > 0) cluster_image = try allocator.dupe(u8, v);
    }
    defer if (!std.mem.eql(u8, cluster_image, "ghcr.io/xiaods/k8e-sandbox:latest")) allocator.free(cluster_image);

    var cluster_cfg: ?kube.Config = try kube.configFromEnv(allocator);
    // ClusterRuntime (and the connection threads that receive its
    // Backend) holds pointers to these transports for the entire
    // serving lifetime: they must be owned by main, not the startup
    // block below.
    var http_transport: ?kube.HttpTransport = null;
    var exec_transport: ?kube.HttpTransport = null;
    var rt_cluster: ?cluster_runtime.ClusterRuntime = null;
    if (cluster_cfg) |*cfg| {
        // The API-server transport (bearer = the mounted ServiceAccount
        // token, CA = the mounted cluster CA).
        http_transport = kube.HttpTransport.init(allocator, threaded_rt.io(), cfg.*);
        // The sandboxd transport: an empty server makes the path the
        // full URL (http://<pod-ip>:2024/exec).
        var sandboxd_cfg = cfg.*;
        sandboxd_cfg.server = try allocator.dupe(u8, "");
        exec_transport = kube.HttpTransport.init(allocator, threaded_rt.io(), sandboxd_cfg);
        rt_cluster = cluster_runtime.ClusterRuntime.init(
            allocator,
            http_transport.?.transport(),
            exec_transport.?.transport(),
            cfg.*,
            cluster_image,
            workbench_token,
            config.runsc_timeout_ns,
        );
        // The per-node Actor budget (pillar 2's density target): 0 (the
        // default) leaves placement to the scheduler; a value pins each
        // Pod to the least-loaded node under the budget.
        if (std.c.getenv("K8E_SANDBOX_NODES_BUDGET")) |budget| {
            const b = std.mem.sliceTo(budget, 0);
            if (b.len > 0) {
                rt_cluster.?.nodes_budget = std.fmt.parseInt(u32, b, 10) catch |err| {
                    std.log.err("K8E_SANDBOX_NODES_BUDGET={s} is not a number: {s}", .{ b, @errorName(err) });
                    return error.InvalidNodesBudget;
                };
            }
        }
        // Resource-aware placement (roadmap Phase 2: high-density
        // scheduling and resource oversubscription control). A CPU or
        // memory request switches pickNode to allocatable*ratio
        // accounting; the requests are also emitted in each Pod spec.
        // Invalid values refuse startup (a typo must not silently fall
        // back to a different scheduling policy).
        if (std.c.getenv("K8E_SANDBOX_CPU_REQUEST")) |raw| {
            const v = std.mem.sliceTo(raw, 0);
            if (v.len > 0) {
                const millis = kube.parseCpuMillis(v) orelse {
                    std.log.err("K8E_SANDBOX_CPU_REQUEST={s} is not a CPU quantity (e.g. 500m, 2)", .{v});
                    return error.InvalidCpuRequest;
                };
                if (millis == 0) {
                    std.log.err("K8E_SANDBOX_CPU_REQUEST={s} must be greater than zero (0 would silently disable resource mode)", .{v});
                    return error.InvalidCpuRequest;
                }
                rt_cluster.?.cpu_request_millis = millis;
            }
        }
        if (std.c.getenv("K8E_SANDBOX_MEMORY_REQUEST")) |raw| {
            const v = std.mem.sliceTo(raw, 0);
            if (v.len > 0) {
                const bytes = kube.parseMemoryBytes(v) orelse {
                    std.log.err("K8E_SANDBOX_MEMORY_REQUEST={s} is not a memory quantity (e.g. 512Mi, 2Gi)", .{v});
                    return error.InvalidMemoryRequest;
                };
                if (bytes == 0) {
                    std.log.err("K8E_SANDBOX_MEMORY_REQUEST={s} must be greater than zero (0 would silently disable resource mode)", .{v});
                    return error.InvalidMemoryRequest;
                }
                rt_cluster.?.memory_request_bytes = bytes;
            }
        }
        if (std.c.getenv("K8E_SANDBOX_OVERSUBSCRIPTION")) |raw| {
            const v = std.mem.sliceTo(raw, 0);
            if (v.len > 0) {
                const pct = std.fmt.parseInt(u32, v, 10) catch |err| {
                    std.log.err("K8E_SANDBOX_OVERSUBSCRIPTION={s} is not a percentage: {s}", .{ v, @errorName(err) });
                    return error.InvalidOversubscription;
                };
                if (pct < 100 or pct > 1000) {
                    std.log.err("K8E_SANDBOX_OVERSUBSCRIPTION={d} must be between 100 and 1000 (a ratio below 1 undercommits capacity; above 10x is a typo)", .{pct});
                    return error.InvalidOversubscription;
                }
                rt_cluster.?.oversubscription_pct = pct;
            }
        }
        // The workbench credential the proxies present (the Secret's
        // value — the launchers inject the same into each sandbox).
        rt_cluster.?.workbench_token = workbench_token;
        std.log.info("cluster worker runtime ready (api: {s}, namespace: {s}, image: {s})", .{ cfg.server, cfg.namespace, cluster_image });
    }

    // Standalone Worker runtime (KIP-35 Phase 1): drives the gVisor
    // sandboxes directly via runsc — no containerd, no Kubernetes. runsc
    // is resolved lazily (flag/env/conventional install/PATH), so this
    // never fails short of allocation; Actor routes answer 502 when a
    // sandbox operation itself cannot run.
    var rt = runtime.Runtime.init(allocator, threaded_rt.io(), config.sandbox_root, null, config.runsc_timeout_ns) catch |err| {
        std.log.err("runtime init failed: {s}", .{@errorName(err)});
        return err;
    };
    defer rt.deinit();
    std.log.info("standalone worker runtime ready (runsc: {s}, sandbox root: {s})", .{ rt.runsc, config.sandbox_root });

    // Image stager: unpacks sandbox image tarballs into the images dir
    // (the rootfs a Worker bundle consumes), and pulls them from an OCI
    // Distribution registry reference (the image streaming MVP). The
    // HTTP transport borrows this scope's io, so it is constructed
    // beside the Stager it serves.
    var reg_http = registry.HttpTransport.init(threaded_rt.io());
    var st = images.Stager.init(allocator, threaded_rt.io(), config.images_dir, null, config.runsc_timeout_ns) catch |err| {
        std.log.err("image stager init failed: {s}", .{@errorName(err)});
        return err;
    };
    defer st.deinit();
    st.attachPullTransport(reg_http.transport());

    // Raw socket: create, bind, listen (sandboxd's proven loop), with the
    // syscall results decoded before any narrowing.
    const sock_rc = std.os.linux.socket(
        std.os.linux.AF.INET,
        std.os.linux.SOCK.STREAM | std.os.linux.SOCK.CLOEXEC,
        0,
    );
    if (syscallErrno(sock_rc)) |e| {
        std.log.err("socket failed: {s}", .{@tagName(e)});
        return error.SocketFailed;
    }
    const sockfd: i32 = @intCast(sock_rc);
    defer _ = std.os.linux.close(sockfd);

    const one: i32 = 1;
    _ = std.os.linux.setsockopt(sockfd, std.os.linux.SOL.SOCKET, std.os.linux.SO.REUSEADDR, @ptrCast(&one), @sizeOf(i32));

    const listen_addr = try listenAddr();
    var addr = std.os.linux.sockaddr.in{
        .family = std.os.linux.AF.INET,
        .port = std.mem.nativeToBig(u16, config.listen_port),
        .addr = std.mem.nativeToBig(u32, listen_addr),
    };
    const bind_rc = std.os.linux.bind(sockfd, @ptrCast(&addr), @sizeOf(std.os.linux.sockaddr.in));
    if (syscallErrno(bind_rc)) |e| {
        std.log.err("bind failed on {d}.{d}.{d}.{d}:{d}: {s}", .{
            (listen_addr >> 24) & 0xff, (listen_addr >> 16) & 0xff,
            (listen_addr >> 8) & 0xff,  listen_addr & 0xff,
            config.listen_port,         @tagName(e),
        });
        return error.BindFailed;
    }

    const listen_rc = std.os.linux.listen(sockfd, 128);
    if (syscallErrno(listen_rc)) |e| {
        std.log.err("listen failed: {s}", .{@tagName(e)});
        return error.ListenFailed;
    }

    std.log.info("k8e-sandbox core {s} listening on {d}.{d}.{d}.{d}:{d} (state: {s})", .{
        config.version,            (listen_addr >> 24) & 0xff, (listen_addr >> 16) & 0xff,
        (listen_addr >> 8) & 0xff, listen_addr & 0xff,         config.listen_port,
        config.state_dir,
    });

    // Background maintenance (Cluster GA): warm-pool reclaim + safe
    // reconcile heals on a timer. Cluster mode gates it behind a Lease
    // (one replica acts; every replica keeps serving the fleet API);
    // standalone runs it unconditionally. Off by default
    // (K8E_SANDBOX_MAINTENANCE_INTERVAL_SECS=0): the on-demand routes
    // stay the explicit path until an operator opts in.
    if (std.c.getenv("K8E_SANDBOX_MAINTENANCE_INTERVAL_SECS")) |raw| {
        const v = std.mem.sliceTo(raw, 0);
        if (v.len > 0) {
            const secs = std.fmt.parseInt(u64, v, 10) catch |err| {
                std.log.err("K8E_SANDBOX_MAINTENANCE_INTERVAL_SECS={s} is not a number: {s}", .{ v, @errorName(err) });
                return error.InvalidMaintenanceInterval;
            };
            if (secs > 0) {
                const active_backend: runtime.Backend = if (rt_cluster) |*c| cluster_runtime.backend(c) else rt.backend();
                var elector: ?leader_election.Elector = null;
                if (rt_cluster) |*c| {
                    // Lease identity: K8E_SANDBOX_IDENTITY, else the Pod
                    // name (POD_NAME), else the hostname. Never a shared
                    // constant — two replicas with the same identity
                    // would both consider the lease their own and both
                    // run maintenance.
                    var identity: []const u8 = "";
                    var hostname_buf: [128]u8 = undefined;
                    if (std.c.getenv("K8E_SANDBOX_IDENTITY")) |id| {
                        const idv = std.mem.sliceTo(id, 0);
                        if (idv.len > 0) identity = idv;
                    } else if (std.c.getenv("POD_NAME")) |pn| {
                        const pnv = std.mem.sliceTo(pn, 0);
                        if (pnv.len > 0) identity = pnv;
                    }
                    if (identity.len == 0) {
                        if (std.c.gethostname(&hostname_buf, hostname_buf.len) == 0) {
                            hostname_buf[hostname_buf.len - 1] = 0;
                            const hn = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&hostname_buf)), 0);
                            if (hn.len > 0) identity = hn;
                        }
                    }
                    if (identity.len == 0) {
                        std.log.err("leader election needs an identity: set K8E_SANDBOX_IDENTITY, POD_NAME, or a hostname", .{});
                        return error.MissingIdentity;
                    }
                    var lease_name: []const u8 = "k8e-sandbox-controller";
                    if (std.c.getenv("K8E_SANDBOX_LEASE_NAME")) |ln| {
                        const lnv = std.mem.sliceTo(ln, 0);
                        if (lnv.len > 0) lease_name = lnv;
                    }
                    elector = leader_election.Elector.init(allocator, c.client, identity, lease_name);
                    std.log.info("maintenance every {d}s under lease {s} (identity: {s})", .{ secs, lease_name, identity });
                } else {
                    std.log.info("maintenance every {d}s (standalone: no leader election)", .{secs});
                }
                // Heap-allocated: the thread outlives this block and
                // needs a stable *Maintenance (the elector is mutated
                // each tick).
                const maintenance = allocator.create(Maintenance) catch |err| {
                    std.log.err("maintenance init failed: {s}", .{@errorName(err)});
                    return err;
                };
                maintenance.* = .{
                    .allocator = allocator,
                    .store = &store,
                    .backend = active_backend,
                    .interval_ns = secs * std.time.ns_per_s,
                    .elector = elector,
                };
                _ = std.Thread.spawn(.{}, maintenanceLoop, .{maintenance}) catch |err| {
                    std.log.warn("maintenance thread spawn failed: {s}", .{@errorName(err)});
                    allocator.destroy(maintenance);
                };
            }
        }
    }

    while (true) {
        var client_addr: std.os.linux.sockaddr = undefined;
        var addr_len: std.os.linux.socklen_t = @sizeOf(std.os.linux.sockaddr);
        const accepted = std.os.linux.accept4(
            sockfd,
            &client_addr,
            &addr_len,
            std.os.linux.SOCK.CLOEXEC,
        );
        if (syscallErrno(accepted)) |e| {
            if (e == .INTR) continue;
            std.log.err("accept: {s}", .{@tagName(e)});
            continue;
        }
        const client_fd_i32: i32 = @intCast(accepted);
        const active_backend: runtime.Backend = if (rt_cluster) |*c| cluster_runtime.backend(c) else rt.backend();
        // The cluster pointer is stable for the process lifetime (the
        // optional lives in main's frame); take its address, never
        // copy the ClusterRuntime into the thread.
        const cluster_ptr: ?*cluster_runtime.ClusterRuntime = if (rt_cluster) |*c| c else null;
        const thread = std.Thread.spawn(.{}, handleConn, .{ allocator, &store, active_backend, cluster_ptr, &st, client_fd_i32 }) catch {
            _ = std.os.linux.close(@as(std.os.linux.fd_t, @intCast(client_fd_i32)));
            continue;
        };
        thread.detach();
    }
}

/// ignoreSigpipe installs SIG_IGN for SIGPIPE. The default disposition
/// terminates the process on the first write to a socket whose peer is
/// gone, which would kill the daemon between an in-memory mutation and
/// its persist.
fn ignoreSigpipe() void {
    var act = std.os.linux.Sigaction{
        .handler = .{ .handler = std.os.linux.SIG.IGN },
        .mask = std.os.linux.sigemptyset(),
        .flags = 0,
    };
    const rc = std.os.linux.sigaction(std.os.linux.SIG.PIPE, &act, null);
    if (syscallErrno(rc)) |e| std.log.warn("sigaction(SIGPIPE) failed: {s}", .{@tagName(e)});
}

/// The background maintenance loop's state (see the spawn site): a
/// timer that runs warm-pool reclaim + safe reconcile heals, gated by
/// the Lease election in cluster mode.
const Maintenance = struct {
    allocator: std.mem.Allocator,
    store: *state.Store,
    backend: runtime.Backend,
    interval_ns: u64,
    elector: ?leader_election.Elector,

    fn run(self: *Maintenance) void {
        // The election is ticked at its own cadence (a third of the
        // lease duration), independent of the maintenance interval: a
        // 30s maintenance interval with a 15s lease would otherwise
        // let the lease expire between two ticks and hand leadership
        // to a follower while the holder is still alive.
        var next_maintenance: i64 = 0; // first tick runs immediately
        while (true) {
            const now = nowSecs();
            var leader_now = true;
            var sleep_ns = self.interval_ns;
            if (self.elector) |*e| {
                leader_now = e.step(now, null) catch |err| blk: {
                    std.log.warn("maintenance: leader election step failed: {s}", .{@errorName(err)});
                    break :blk false;
                };
                sleep_ns = @min(sleep_ns, e.renewIntervalNs());
            }
            if (leader_now and now >= next_maintenance) {
                self.tick(now);
                next_maintenance = now + @as(i64, @intCast(self.interval_ns / std.time.ns_per_s));
            }
            sleepNs(sleep_ns);
        }
    }

    fn tick(self: *Maintenance, now_secs: i64) void {
        // Reclaim idle warm-pool Actors first (frees capacity before
        // the heal pass counts it), then the safe reconcile healings.
        const reclaimed = warm_pool.reclaim(self.allocator, self.store, self.backend, warm_pool.Config{}, now_secs) catch |err| blk: {
            std.log.warn("maintenance: warm-pool reclaim failed: {s}", .{@errorName(err)});
            break :blk 0;
        };
        if (reclaimed > 0) {
            switch (persistStore(self.allocator, self.store)) {
                .committed, .current => {},
                .failed => std.log.err("maintenance: state persist failed after reclaiming {d} warm Actor(s)", .{reclaimed}),
            }
        }
        var report = reconcile.collect(self.allocator, self.store, self.backend) catch |err| {
            std.log.warn("maintenance: reconcile collect failed: {s}", .{@errorName(err)});
            return;
        };
        defer report.deinit(self.allocator);
        if (report.items.len == 0) return;
        const healed = reconcile.heal(self.backend, self.store, report) catch |err| {
            std.log.warn("maintenance: reconcile heal failed: {s}", .{@errorName(err)});
            return;
        };
        std.log.info("maintenance: reclaimed {d} warm Actor(s); drift {d} item(s), healed {d}, unhealed {d}", .{ reclaimed, report.items.len, healed.healed, healed.unhealed });
    }
};

fn maintenanceLoop(m: *Maintenance) void {
    m.run();
}

/// libc nanosleep (compiles on both supported hosts; the Linux raw
/// syscall shape differs across Zig versions).
fn sleepNs(ns: u64) void {
    const req = std.c.timespec{
        .sec = @intCast(ns / std.time.ns_per_s),
        .nsec = @intCast(ns % std.time.ns_per_s),
    };
    _ = std.c.nanosleep(&req, null);
}

fn handleConn(allocator: std.mem.Allocator, store: *state.Store, backend: runtime.Backend, cluster: ?*cluster_runtime.ClusterRuntime, st: *images.Stager, client_fd: i32) void {
    defer _ = std.os.linux.close(@as(std.os.linux.fd_t, @intCast(client_fd)));
    handleRequest(allocator, store, backend, cluster, st, client_fd) catch |err| {
        std.log.err("request error: {s}", .{@errorName(err)});
    };
}

const persist_failed_body = "{\"error\":\"state persist failed; mutation not committed\"}";

fn handleRequest(allocator: std.mem.Allocator, store: *state.Store, backend: runtime.Backend, cluster: ?*cluster_runtime.ClusterRuntime, st: *images.Stager, client_fd: i32) !void {
    const maybe = httpio.readRequest(allocator, client_fd) catch |err| switch (err) {
        error.TooLarge => {
            try writeResponse(client_fd, "413 Payload Too Large", "application/json", "{\"error\":\"request too large\"}");
            return;
        },
        error.Malformed => {
            try writeResponse(client_fd, "400 Bad Request", "application/json", "{\"error\":\"malformed request\"}");
            return;
        },
        else => return err,
    };
    const req = maybe orelse return;
    defer allocator.free(req.alloc);

    // Cluster-mode node takeover (Cluster GA): handled here rather
    // than in api.route because it belongs to the k8s worker backend
    // (cluster is null in standalone mode) and makes no store
    // mutation — the Actor ledger keeps its running status and worker
    // id while the Pods move to Ready nodes.
    if (std.mem.eql(u8, req.path, "/v1/cluster/takeover")) {
        if (!std.mem.eql(u8, req.method, "POST")) {
            try writeResponse(client_fd, "405 Method Not Allowed", "application/json", "{\"error\":\"method not allowed\"}");
            return;
        }
        const c = cluster orelse {
            try writeResponse(client_fd, "503 Service Unavailable", "application/json", "{\"error\":\"cluster mode not configured\"}");
            return;
        };
        var active = try store.activeActorIds(allocator);
        defer {
            var it = active.keyIterator();
            while (it.next()) |k| allocator.free(k.*);
            active.deinit();
        }
        const report = c.takeOver(allocator, store, &active) catch |err| {
            var buf: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "{{\"error\":\"node takeover failed: {s}\"}}", .{@errorName(err)}) catch "{\"error\":\"node takeover failed\"}";
            try writeResponse(client_fd, "502 Bad Gateway", "application/json", msg);
            return;
        };
        defer allocator.free(report.body);
        try writeResponse(client_fd, "200 OK", "application/json", report.body);
        return;
    }

    var resp = api.routeWithPersist(allocator, store, backend, st, req.method, req.path, req.body, req.origin_present, req.query, nowSecs(), persistForRoute);
    defer {
        if (resp.owned) allocator.free(resp.body);
        if (resp.owned_status) |s| allocator.free(s);
        if (resp.owned_content_type) |c| allocator.free(c);
        if (resp.owned_location) |l| allocator.free(l);
        if (resp.delivered_task_id) |id| allocator.free(id);
    }

    if (!resp.mutated) {
        try writeResponseEx(client_fd, resp.status, resp.content_type, resp.body, resp.content_length, resp.owned_location);
        return;
    }

    // Persist BEFORE answering: a 201/200 may only acknowledge a change
    // that is already recoverable from the state file (previously the
    // response went first, so a crash between the two steps lost an
    // acknowledged mutation). On failure the in-memory mutation is rolled
    // back — memory matches the still-untouched state file — and the
    // client gets a 500 instead of a false success.
    switch (persistStore(allocator, store)) {
        .committed, .current => {
            resp.releaseRollback(allocator);
            try writeResponseEx(client_fd, resp.status, resp.content_type, resp.body, resp.content_length, resp.owned_location);
        },
        .failed => {
            if (resp.delivered_task_id) |task_id| {
                // The workbench already accepted this goal: rolling back the
                // ledger would hide it, and a generic 500 invites a retry
                // that delivers the same goal twice. Name the task and warn
                // explicitly against resubmission.
                var msg_buf: [512]u8 = undefined;
                const msg = std.fmt.bufPrint(&msg_buf, "{{\"error\":\"state persist failed after workbench accepted the goal; accepted status is not durable and the task may appear as dispatched after restart; do not resubmit\",\"taskId\":\"{s}\"}}", .{task_id}) catch "{\"error\":\"state persist failed after workbench accepted the goal; accepted status is not durable; do not resubmit\"}";
                try writeResponse(client_fd, "500 Internal Server Error", "application/json", msg);
                return;
            }
            rollbackMutation(store, &resp);
            try writeResponse(client_fd, "500 Internal Server Error", "application/json", persist_failed_body);
        },
    }
}

/// Thin adapter from main's PersistResult to api's boolean pre-delivery gate.
fn persistForRoute(allocator: std.mem.Allocator, store: *state.Store) bool {
    return persistStore(allocator, store) != .failed;
}

/// rollbackMutation undoes the in-memory mutation of a response whose
/// snapshot could not be persisted, so the store matches the state file
/// that is still on disk. Best effort: an allocation failure here is
/// logged; the next successful persist re-syncs the file either way.
fn rollbackMutation(store: *state.Store, resp: *api.Response) void {
    switch (resp.rollback) {
        .none => {},
        .created_id => |id| {
            _ = store.delete(id) catch |err| std.log.err("rollback: delete {s} failed: {s}", .{ id, @errorName(err) });
            store.allocator.free(id);
        },
        .deleted_record => |rec| {
            // restore takes ownership of the record on both paths: on
            // failure its errdefer frees the record strings, so the id
            // must be copied before the call — reading rec.id afterwards
            // would be a use-after-free.
            const id_buf = store.allocator.dupe(u8, rec.id) catch null;
            store.restore(rec) catch |err| {
                if (id_buf) |id| {
                    std.log.err("rollback: restore {s} failed: {s}", .{ id, @errorName(err) });
                    store.allocator.free(id);
                } else {
                    std.log.err("rollback: restore failed: {s}", .{@errorName(err)});
                }
            };
        },
    }
    resp.rollback = .none;
}

const PersistResult = enum {
    /// The snapshot is durable on disk.
    committed,
    /// A newer snapshot already covers this mutation; nothing to write.
    current,
    /// The snapshot could not be persisted; the mutation is NOT durable.
    failed,
};

/// persistStore publishes the current store state as an ordered commit:
/// render under the store mutex, then — under the persist lock, which
/// serializes whole snapshot publications — skip stale snapshots, write
/// tmp + fsync + rename, and only then mark the sequence durable. Rename
/// alone orders nothing: without the sequence check two handlers could
/// publish snapshots out of order (an older snapshot resurrecting a
/// record deleted after it was rendered), and without the persist lock
/// they would share one truncating tmp file.
fn persistStore(allocator: std.mem.Allocator, store: *state.Store) PersistResult {
    const snap = store.beginSnapshot(allocator) catch |err| {
        std.log.err("state serialize failed: {s}", .{@errorName(err)});
        return .failed;
    };
    defer allocator.free(snap.bytes);
    store.lockPersist();
    defer store.unlockPersist();
    if (store.staleSnapshot(snap.seq)) return .current;
    writeStateFile(config.state_dir, snap.bytes) catch |err| {
        std.log.err("state persist failed: {s}", .{@errorName(err)});
        return .failed;
    };
    store.markPersisted(snap.seq);
    return .committed;
}

/// writeAll writes the whole buffer, looping over short writes and
/// propagating errors (EPIPE once SIGPIPE is ignored, ENOSPC, ...).
fn writeAll(fd: i32, bytes: []const u8) !void {
    var off: usize = 0;
    while (off < bytes.len) {
        const n: isize = @bitCast(std.os.linux.write(fd, bytes[off..].ptr, bytes.len - off));
        if (n <= 0) return error.WriteFailed;
        off += @intCast(n);
    }
}

/// writeResponse writes a complete HTTP/1.1 response with Connection: close.
/// Kept out of httpio.zig so that module stays host-portable for tests
/// (sandboxd is linux-only and writes via raw syscalls, same as here).
fn writeResponse(client_fd: i32, status: []const u8, content_type: []const u8, body: []const u8) !void {
    return writeResponseEx(client_fd, status, content_type, body, null, null);
}

fn writeResponseEx(client_fd: i32, status: []const u8, content_type: []const u8, body: []const u8, content_length: ?u64, location: ?[]const u8) !void {
    var header_buf: [4096]u8 = undefined;
    const header = httpio.formatResponseHeader(&header_buf, status, content_type, body.len, content_length, location) catch return error.WriteFailed;
    try writeAll(client_fd, header);
    try writeAll(client_fd, body);
}

fn nowSecs() i64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(std.os.linux.CLOCK.REALTIME, &ts);
    return @intCast(ts.sec);
}

fn writeStateFile(dir: []const u8, bytes: []const u8) !void {
    try makeDirs(dir);

    var tmp_buf: [512]u8 = undefined;
    const tmp_path = try std.fmt.bufPrintSentinel(&tmp_buf, "{s}/state.json.tmp", .{dir}, 0);
    // The state snapshot now contains task goal text: keep it private to
    // the service user (0600) so other local principals cannot read goals
    // even if they can traverse the state directory.
    const fd_raw = std.os.linux.open(tmp_path, std.os.linux.O{
        .CREAT = true,
        .ACCMODE = .WRONLY,
        .TRUNC = true,
    }, 0o600);
    if (syscallErrno(fd_raw) != null) return error.OpenFailed;
    const fd: i32 = @intCast(fd_raw);
    defer _ = std.os.linux.close(fd);

    try writeAll(fd, bytes);

    // Flush the data blocks before the rename: without fsync the rename
    // can land while the content is still in the page cache, so a power
    // loss after the ack persists an empty or older file.
    if (syscallErrno(std.os.linux.fsync(fd)) != null) return error.FsyncFailed;

    var final_buf: [512]u8 = undefined;
    const final_path = try std.fmt.bufPrintSentinel(&final_buf, "{s}/state.json", .{dir}, 0);
    const rc = std.os.linux.rename(tmp_path.ptr, final_path.ptr);
    if (rc != 0) return error.RenameFailed;

    // Make the rename itself durable (best effort: a failure here only
    // means the name may revert on power loss, the content is safe).
    var dir_buf: [512]u8 = undefined;
    const dir_path = try std.fmt.bufPrintSentinel(&dir_buf, "{s}", .{dir}, 0);
    const dir_raw = std.os.linux.open(dir_path, std.os.linux.O{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0);
    if (syscallErrno(dir_raw)) |e| {
        std.log.warn("state dir open for fsync failed: {s}", .{@tagName(e)});
        return;
    }
    const dir_fd: i32 = @intCast(dir_raw);
    defer _ = std.os.linux.close(dir_fd);
    if (syscallErrno(std.os.linux.fsync(dir_fd))) |e| {
        std.log.warn("state dir fsync failed: {s}", .{@tagName(e)});
    }
}

/// loadStateFile reads the state file. Returns null only when the file
/// does not exist (first boot); every other open or read error is
/// propagated so the caller can refuse to start rather than boot an
/// empty registry over a state file it could not read.
fn loadStateFile(allocator: std.mem.Allocator, dir: []const u8) !?[]u8 {
    var path_buf: [512]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "{s}/state.json", .{dir}, 0);
    const fd_raw = std.os.linux.open(path, std.os.linux.O{ .ACCMODE = .RDONLY }, 0);
    if (syscallErrno(fd_raw)) |e| {
        if (e == .NOENT) return null;
        return error.OpenFailed;
    }
    const fd: i32 = @intCast(fd_raw);
    defer _ = std.os.linux.close(fd);

    var list = std.array_list.Managed(u8).init(allocator);
    errdefer list.deinit();
    var buf: [4096]u8 = undefined;
    while (true) {
        const n: isize = @bitCast(std.os.linux.read(fd, &buf, buf.len));
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        try list.appendSlice(buf[0..@intCast(n)]);
    }
    return try list.toOwnedSlice();
}

/// makeDirs creates `dir` and its missing parents (best-effort per level;
/// a real failure surfaces on the subsequent open).
fn makeDirs(dir: []const u8) !void {
    if (dir.len == 0 or std.mem.eql(u8, dir, "/")) return;
    var buf: [512]u8 = undefined;
    var i: usize = 1;
    while (i < dir.len) : (i += 1) {
        if (dir[i] != '/') continue;
        const prefix = try std.fmt.bufPrintSentinel(&buf, "{s}", .{dir[0..i]}, 0);
        _ = std.os.linux.mkdir(prefix, 0o700);
    }
    const full = try std.fmt.bufPrintSentinel(&buf, "{s}", .{dir}, 0);
    _ = std.os.linux.mkdir(full, 0o700);
}
