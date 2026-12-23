//! Kubernetes API client for cluster mode (KIP-35 D4): Pod lifecycle
//! over the k8s API — the seam the standalone Worker's runsc driver
//! occupies on a single host. The core service talks to ANY conformant
//! cluster (D2 revision: no embedded control plane; the operator points
//! the service at a cluster and the controller installs onto it).
//!
//! Alpha scope:
//!   - Bearer-token auth (ServiceAccount token or a kubeconfig token).
//!     Client-certificate auth is a known limitation: std's TLS stack
//!     has no client-certificate support; use a token (RBAC-bound).
//!   - Pod CRUD over a Transport seam. The production transport is
//!     std.http.Client with a custom CA bundle; tests inject a fake
//!     that records calls and returns canned responses.
//!   - Minimal kubeconfig parsing (the subset kubeconfig uses: nested
//!     maps + lists of maps; scalars only). A full YAML parser is not
//!     needed to extract server/CA/token/current-context.

const std = @import("std");

// ── Config ────────────────────────────────────────────────────────────────

pub const Config = struct {
    /// API server base URL, e.g. "https://127.0.0.1:6443".
    server: []const u8,
    /// Namespace the sandbox controller works in (sandbox-matrix by
    /// default — the repo-wide convention).
    namespace: []const u8 = "sandbox-matrix",
    /// Bearer token (ServiceAccount or kubeconfig user token).
    token: ?[]const u8 = null,
    /// Cluster CA certificate, PEM bytes (from certificate-authority-data
    /// base64-decoded, or a file the operator points at).
    ca_pem: ?[]const u8 = null,

    pub fn deinit(self: *Config, allocator: std.mem.Allocator) void {
        allocator.free(self.server);
        allocator.free(self.namespace);
        if (self.token) |t| allocator.free(t);
        if (self.ca_pem) |c| allocator.free(c);
    }
};

/// Env-based configuration (the operator's simplest path):
///   K8E_SANDBOX_KUBE_API     — https://host:port (required)
///   K8E_SANDBOX_KUBE_TOKEN   — bearer token
///   K8E_SANDBOX_KUBE_CA      — path to the cluster CA PEM file
///   K8E_SANDBOX_KUBE_NAMESPACE — namespace (default sandbox-matrix)
/// Returns null when K8E_SANDBOX_KUBE_API is unset (standalone mode).
pub fn configFromEnv(allocator: std.mem.Allocator) !?Config {
    const api_raw = std.c.getenv("K8E_SANDBOX_KUBE_API") orelse return null;
    const api = std.mem.sliceTo(api_raw, 0);
    if (api.len == 0) return null;
    var cfg: Config = .{
        .server = try allocator.dupe(u8, std.mem.sliceTo(api, 0)),
        .namespace = try allocator.dupe(u8, "sandbox-matrix"),
    };
    errdefer cfg.deinit(allocator);
    if (std.c.getenv("K8E_SANDBOX_KUBE_NAMESPACE")) |ns_raw| {
        const ns = std.mem.sliceTo(ns_raw, 0);
        if (ns.len > 0) {
            // Duplicate first: on failure cfg.namespace must stay valid
            // for the errdefer deinit.
            const dup = try allocator.dupe(u8, ns);
            allocator.free(cfg.namespace);
            cfg.namespace = dup;
        }
    }
    if (std.c.getenv("K8E_SANDBOX_KUBE_TOKEN")) |tok| {
        const t = std.mem.sliceTo(tok, 0);
        if (t.len > 0) cfg.token = try allocator.dupe(u8, t);
    }
    if (std.c.getenv("K8E_SANDBOX_KUBE_CA")) |ca_path| {
        const cp = std.mem.sliceTo(ca_path, 0);
        if (cp.len > 0) {
            const path = cp;
            const pem = try readFilePath(allocator, path);
            cfg.ca_pem = pem;
        }
    }
    return cfg;
}

/// Minimal kubeconfig extraction: current-context → context → cluster +
/// user → server / CA / token. The parser understands only the shape
/// kubeconfig actually uses (nested maps, lists of maps, scalar values);
/// anything else is ignored rather than mis-parsed.
pub fn configFromKubeconfig(allocator: std.mem.Allocator, path: []const u8) !Config {
    const text = try readFilePath(allocator, path);
    defer allocator.free(text);

    var flat = Flat.parse(allocator, text) catch return error.KubeconfigUnreadable;
    defer flat.deinit();

    const current = flat.currentContext() orelse return error.KubeconfigNoContext;
    const ctx_cluster = flat.contextCluster(current) orelse return error.KubeconfigNoContext;
    const ctx_user = flat.contextUser(current);

    const server = flat.clusterServer(ctx_cluster) orelse return error.KubeconfigNoServer;

    var cfg: Config = .{
        .server = try allocator.dupe(u8, server),
        .namespace = try allocator.dupe(u8, "sandbox-matrix"),
    };
    errdefer cfg.deinit(allocator);

    // The selected context may pin a namespace; the repo-wide convention
    // is only the fallback when it omits one.
    if (flat.contextNamespace(current)) |ns| {
        if (ns.len > 0) {
            const dup = try allocator.dupe(u8, ns);
            allocator.free(cfg.namespace);
            cfg.namespace = dup;
        }
    }

    // CA: base64 certificate-authority-data, decoded.
    if (flat.clusterCA(ctx_cluster)) |b64| {
        const decoder = std.base64.standard.Decoder;
        const max_len = decoder.calcSizeForSlice(b64) catch return error.KubeconfigBadCA;
        const out = try allocator.alloc(u8, max_len);
        decoder.decode(out, b64) catch {
            allocator.free(out);
            return error.KubeconfigBadCA;
        };
        cfg.ca_pem = out;
    }

    if (ctx_user) |user| {
        if (flat.userToken(user)) |tok| {
            cfg.token = try allocator.dupe(u8, tok);
        }
    }
    return cfg;
}

/// NUL-terminates into a fixed buffer (portable across the two
/// supported Zig versions — allocator.dupeZ is 0.16-only).
fn cstr(buf: anytype, source: []const u8) ?[*:0]const u8 {
    if (source.len + 1 > buf.len) return null;
    @memcpy(buf[0..source.len], source);
    buf[source.len] = 0;
    return buf[0..source.len :0].ptr;
}

fn readFilePath(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    // std.fs surface is not stable across the two supported Zig versions;
    // use libc (the repo convention — see state.zig).
    var path_buf: [512]u8 = undefined;
    const c_path = cstr(&path_buf, path) orelse return error.NameTooLong;
    const f = std.c.fopen(c_path, "rb") orelse return error.FileNotFound;
    defer _ = std.c.fclose(f);
    var size: usize = 0;
    var cap: usize = 4096;
    var buf = try allocator.alloc(u8, cap);
    while (true) {
        if (size == cap) {
            cap *= 2;
            buf = try allocator.realloc(buf, cap);
        }
        const n = std.c.fread(buf.ptr + size, 1, cap - size, f);
        if (n == 0) break;
        size += n;
    }
    return try allocator.realloc(buf, size);
}

/// A kubeconfig reduced to what the client needs: current-context,
/// and per-section entries keyed "cluster:<name>" (server/CA),
/// "context:<name>" (cluster/user), "user:<name>" (token). The parser
/// is a state machine over the exact shape kubeconfig uses — nested
/// maps inside list entries, one level deep — not a general YAML
/// parser; anything else is ignored rather than mis-parsed.
pub const Flat = struct {
    map: std.StringHashMap([]const u8),
    arena: std.heap.ArenaAllocator,

    const Section = enum { none, clusters, contexts, users };
    const Sub = enum { none, cluster, context, user };

    pub fn parse(allocator: std.mem.Allocator, text: []const u8) !Flat {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        var map = std.StringHashMap([]const u8).init(arena.allocator());
        const a = arena.allocator();

        var section: Section = .none;
        var sub: Sub = .none;
        var entry_name: ?[]const u8 = null;
        var server: ?[]const u8 = null;
        var ca: ?[]const u8 = null;
        var token: ?[]const u8 = null;
        var ctx_cluster: ?[]const u8 = null;
        var ctx_user: ?[]const u8 = null;
        var ctx_namespace: ?[]const u8 = null;

        const F = struct {
            fn flush(
                a_: std.mem.Allocator,
                map_: *std.StringHashMap([]const u8),
                section_: Section,
                name_: ?[]const u8,
                server_: ?[]const u8,
                ca_: ?[]const u8,
                token_: ?[]const u8,
                ctx_cluster_: ?[]const u8,
                ctx_user_: ?[]const u8,
                ctx_namespace_: ?[]const u8,
            ) !void {
                const n = name_ orelse return;
                switch (section_) {
                    .none => {},
                    .clusters => {
                        if (server_) |s| try map_.put(try std.fmt.allocPrint(a_, "cluster:{s}:server", .{n}), try a_.dupe(u8, s));
                        if (ca_) |c| try map_.put(try std.fmt.allocPrint(a_, "cluster:{s}:ca", .{n}), try a_.dupe(u8, c));
                    },
                    .contexts => {
                        if (ctx_cluster_) |c| try map_.put(try std.fmt.allocPrint(a_, "context:{s}:cluster", .{n}), try a_.dupe(u8, c));
                        if (ctx_user_) |u| try map_.put(try std.fmt.allocPrint(a_, "context:{s}:user", .{n}), try a_.dupe(u8, u));
                        if (ctx_namespace_) |ns| try map_.put(try std.fmt.allocPrint(a_, "context:{s}:namespace", .{n}), try a_.dupe(u8, ns));
                    },
                    .users => {
                        if (token_) |t| try map_.put(try std.fmt.allocPrint(a_, "user:{s}:token", .{n}), try a_.dupe(u8, t));
                    },
                }
            }

            fn resetEntry(
                entry_name_: *?[]const u8,
                server_: *?[]const u8,
                ca_: *?[]const u8,
                token_: *?[]const u8,
                ctx_cluster_: *?[]const u8,
                ctx_user_: *?[]const u8,
                ctx_namespace_: *?[]const u8,
            ) void {
                entry_name_.* = null;
                server_.* = null;
                ca_.* = null;
                token_.* = null;
                ctx_cluster_.* = null;
                ctx_user_.* = null;
                ctx_namespace_.* = null;
            }
        };

        var lines_it = std.mem.splitScalar(u8, text, '\n');
        while (lines_it.next()) |raw| {
            var lead: usize = 0;
            while (lead < raw.len and (raw[lead] == ' ' or raw[lead] == '\t')) lead += 1;
            const line = std.mem.trim(u8, raw[lead..], " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            var depth = lead / 2;

            var content = line;
            var is_list = false;
            if (std.mem.startsWith(u8, content, "- ")) {
                is_list = true;
                content = content[2..];
                depth += 1;
            } else if (std.mem.eql(u8, content, "-")) {
                is_list = true;
                content = "";
                depth += 1;
            }
            const colon = std.mem.indexOfScalar(u8, content, ':') orelse continue;
            const key = std.mem.trim(u8, content[0..colon], " \t");
            const value = std.mem.trim(u8, content[colon + 1 ..], " \t\"");

            if (depth == 0 and value.len == 0) {
                if (std.mem.eql(u8, key, "clusters")) {
                    try F.flush(a, &map, section, entry_name, server, ca, token, ctx_cluster, ctx_user, ctx_namespace);
                    section = .clusters;
                    F.resetEntry(&entry_name, &server, &ca, &token, &ctx_cluster, &ctx_user, &ctx_namespace);
                    sub = .none;
                } else if (std.mem.eql(u8, key, "contexts")) {
                    try F.flush(a, &map, section, entry_name, server, ca, token, ctx_cluster, ctx_user, ctx_namespace);
                    section = .contexts;
                    F.resetEntry(&entry_name, &server, &ca, &token, &ctx_cluster, &ctx_user, &ctx_namespace);
                    sub = .none;
                } else if (std.mem.eql(u8, key, "users")) {
                    try F.flush(a, &map, section, entry_name, server, ca, token, ctx_cluster, ctx_user, ctx_namespace);
                    section = .users;
                    F.resetEntry(&entry_name, &server, &ca, &token, &ctx_cluster, &ctx_user, &ctx_namespace);
                    sub = .none;
                } else if (std.mem.eql(u8, key, "current-context")) {
                    // current-context carries its value on the same line;
                    // handled below (depth 0 with a value).
                }
                continue;
            }

            if (is_list) {
                // A new entry begins: flush the previous one and drop its
                // retained values, so a populated field can never leak
                // from one entry into the next.
                try F.flush(a, &map, section, entry_name, server, ca, token, ctx_cluster, ctx_user, ctx_namespace);
                F.resetEntry(&entry_name, &server, &ca, &token, &ctx_cluster, &ctx_user, &ctx_namespace);
                sub = if (std.mem.eql(u8, key, "cluster"))
                    .cluster
                else if (std.mem.eql(u8, key, "context"))
                    .context
                else if (std.mem.eql(u8, key, "user"))
                    .user
                else
                    .none;
                // Any section may open with "- name: <n>" directly
                // (name-first form; the nested map follows).
                if (section != .none and std.mem.eql(u8, key, "name") and value.len > 0) {
                    entry_name = try a.dupe(u8, value);
                    sub = .none;
                }
                continue;
            }

            if (depth == 1 and std.mem.eql(u8, key, "name") and value.len > 0 and section != .none) {
                entry_name = try a.dupe(u8, value);
                continue;
            }
            if (depth == 1 and value.len == 0 and section != .none) {
                // The entry's nested map opens ("cluster:", "context:",
                // "user:") — name-first entries reach here after "- name:".
                if (section == .clusters and std.mem.eql(u8, key, "cluster")) {
                    sub = .cluster;
                    continue;
                }
                if (section == .contexts and std.mem.eql(u8, key, "context")) {
                    sub = .context;
                    continue;
                }
                if (section == .users and std.mem.eql(u8, key, "user")) {
                    sub = .user;
                    continue;
                }
            }
            if (depth == 2) {
                if (section == .clusters and sub == .cluster) {
                    if (std.mem.eql(u8, key, "server")) server = try a.dupe(u8, value);
                    if (std.mem.eql(u8, key, "certificate-authority-data")) ca = try a.dupe(u8, value);
                } else if (section == .contexts and sub == .context) {
                    if (std.mem.eql(u8, key, "cluster")) ctx_cluster = try a.dupe(u8, value);
                    if (std.mem.eql(u8, key, "user")) ctx_user = try a.dupe(u8, value);
                    if (std.mem.eql(u8, key, "namespace")) ctx_namespace = try a.dupe(u8, value);
                } else if (section == .users and sub == .user) {
                    if (std.mem.eql(u8, key, "token")) token = try a.dupe(u8, value);
                }
                continue;
            }
            if (depth == 0 and value.len > 0 and std.mem.eql(u8, key, "current-context")) {
                try map.put(try a.dupe(u8, "current-context"), try a.dupe(u8, value));
                continue;
            }
        }
        try F.flush(a, &map, section, entry_name, server, ca, token, ctx_cluster, ctx_user, ctx_namespace);
        return .{ .map = map, .arena = arena };
    }

    pub fn deinit(self: *Flat) void {
        // The map's buckets were allocated from the arena: freeing them
        // individually is invalid (arena free is only valid for the last
        // allocation). The arena teardown frees everything.
        self.arena.deinit();
    }

    pub fn get(self: *Flat, path: []const u8) ?[]const u8 {
        return self.map.get(path);
    }

    /// The current context's cluster and user names.
    pub fn currentContext(self: *Flat) ?[]const u8 {
        return self.map.get("current-context");
    }

    pub fn contextCluster(self: *Flat, ctx_name: []const u8) ?[]const u8 {
        var buf: [256]u8 = undefined;
        const key = std.fmt.bufPrint(&buf, "context:{s}:cluster", .{ctx_name}) catch return null;
        return self.map.get(key);
    }

    pub fn contextUser(self: *Flat, ctx_name: []const u8) ?[]const u8 {
        var buf: [256]u8 = undefined;
        const key = std.fmt.bufPrint(&buf, "context:{s}:user", .{ctx_name}) catch return null;
        return self.map.get(key);
    }

    pub fn contextNamespace(self: *Flat, ctx_name: []const u8) ?[]const u8 {
        var buf: [256]u8 = undefined;
        const key = std.fmt.bufPrint(&buf, "context:{s}:namespace", .{ctx_name}) catch return null;
        return self.map.get(key);
    }

    pub fn clusterServer(self: *Flat, cluster_name: []const u8) ?[]const u8 {
        var buf: [256]u8 = undefined;
        const key = std.fmt.bufPrint(&buf, "cluster:{s}:server", .{cluster_name}) catch return null;
        return self.map.get(key);
    }

    pub fn clusterCA(self: *Flat, cluster_name: []const u8) ?[]const u8 {
        var buf: [256]u8 = undefined;
        const key = std.fmt.bufPrint(&buf, "cluster:{s}:ca", .{cluster_name}) catch return null;
        return self.map.get(key);
    }

    pub fn userToken(self: *Flat, user_name: []const u8) ?[]const u8 {
        var buf: [256]u8 = undefined;
        const key = std.fmt.bufPrint(&buf, "user:{s}:token", .{user_name}) catch return null;
        return self.map.get(key);
    }
};

// ── Transport seam ────────────────────────────────────────────────────────

pub const RoundtripResult = struct {
    status: u16,
    body: []u8, // owned by the transport's caller
};

pub const Transport = struct {
    ctx: *anyopaque,
    roundtripFn: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, method: []const u8, path: []const u8, body: ?[]const u8) anyerror!RoundtripResult,

    pub fn roundtrip(self: Transport, allocator: std.mem.Allocator, method: []const u8, path: []const u8, body: ?[]const u8) anyerror!RoundtripResult {
        return self.roundtripFn(self.ctx, allocator, method, path, body);
    }
};

/// Production transport: std.http.Client with a custom CA bundle and a
/// Bearer token. Client certificates are not supported by std's TLS
/// stack — alpha uses tokens (see the module comment).
pub const HttpTransport = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: Config,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, cfg: Config) HttpTransport {
        return .{ .allocator = allocator, .io = io, .cfg = cfg };
    }

    fn roundtripFn(ctx: *anyopaque, allocator: std.mem.Allocator, method: []const u8, path: []const u8, body: ?[]const u8) anyerror!RoundtripResult {
        const self: *HttpTransport = @ptrCast(@alignCast(ctx));

        const url = try std.fmt.allocPrint(allocator, "{s}{s}", .{ self.cfg.server, path });
        defer allocator.free(url);
        const uri = try std.Uri.parse(url);
        // A bearer token must never ride a plaintext connection: the
        // operator's API server is HTTPS (see Config.server).
        if (self.cfg.token != null and !std.ascii.eqlIgnoreCase(uri.scheme, "https"))
            return error.TokenRequiresHttps;

        var threaded = std.Io.Threaded.init(allocator, .{});
        defer threaded.deinit();
        var client = std.http.Client{ .allocator = allocator, .io = threaded.io() };
        defer client.deinit();

        // Custom CA: load the operator's cluster CA so self-signed API
        // servers verify. The bundle is owned by the client from the
        // assignment on (client.deinit frees it exactly once); `now`
        // pins the verification time so the first request cannot swap
        // the configured bundle for the system roots.
        if (self.cfg.ca_pem) |pem| {
            const now = std.Io.Clock.real.now(client.io);
            try bundleAddCertsFromPem(&client.ca_bundle, allocator, now.toSeconds(), pem);
            client.now = now;
        }

        const m: std.http.Method = if (std.mem.eql(u8, method, "GET"))
            .GET
        else if (std.mem.eql(u8, method, "POST"))
            .POST
        else if (std.mem.eql(u8, method, "DELETE"))
            .DELETE
        else if (std.mem.eql(u8, method, "PATCH"))
            .PATCH
        else
            return error.UnsupportedMethod;

        // The bearer token rides privileged_headers: std strips those
        // when a redirect crosses domains (extra_headers would carry it
        // to any redirect target).
        var privileged: [1]std.http.Header = undefined;
        var privileged_len: usize = 0;
        if (self.cfg.token) |tok| {
            privileged[0] = .{ .name = "authorization", .value = try std.fmt.allocPrint(allocator, "Bearer {s}", .{tok}) };
            privileged_len = 1;
        }
        defer if (privileged_len == 1) allocator.free(@constCast(privileged[0].value));

        var req = try client.request(m, uri, .{
            .privileged_headers = privileged[0..privileged_len],
            .headers = .{ .content_type = .{ .override = "application/json" } },
        });
        defer req.deinit();

        if (body) |b| {
            try req.sendBodyComplete(@constCast(b));
        } else {
            try req.sendBodiless();
        }

        var redirect_buf: [2048]u8 = undefined;
        var resp = try req.receiveHead(&redirect_buf);
        var transfer_buf: [16384]u8 = undefined;
        const reader = resp.reader(&transfer_buf);
        var out = try std.ArrayList(u8).initCapacity(allocator, 256);
        errdefer out.deinit(allocator);
        var chunk: [4096]u8 = undefined;
        while (true) {
            // Read errors propagate: a short read is not the end of the
            // body; 0 bytes is the normal EOF path.
            const n = try reader.readSliceShort(&chunk);
            if (n == 0) break;
            try out.appendSlice(allocator, chunk[0..n]);
        }
        return .{ .status = @intFromEnum(resp.head.status), .body = try out.toOwnedSlice(allocator) };
    }

    pub fn transport(self: *HttpTransport) Transport {
        return .{ .ctx = self, .roundtripFn = roundtripFn };
    }
};

/// PEM bytes → CA bundle. std 0.17 dropped addCertsFromMemory; this
/// mirrors Bundle.addCertsFromFile's PEM scan for in-memory bytes:
/// each CERTIFICATE block is base64-decoded into the bundle and parsed.
fn bundleAddCertsFromPem(bundle: *std.crypto.Certificate.Bundle, gpa: std.mem.Allocator, now_sec: i64, pem: []const u8) !void {
    const begin_marker = "-----BEGIN CERTIFICATE-----";
    const end_marker = "-----END CERTIFICATE-----";
    const base64 = std.base64.standard.decoderWithIgnore(" \t\r\n");
    var start_index: usize = 0;
    while (std.mem.findPos(u8, pem, start_index, begin_marker)) |begin_marker_start| {
        const cert_start = begin_marker_start + begin_marker.len;
        const cert_end = std.mem.findPos(u8, pem, cert_start, end_marker) orelse
            return error.MissingEndCertificateMarker;
        start_index = cert_end + end_marker.len;
        const encoded_cert = std.mem.trim(u8, pem[cert_start..cert_end], " \t\r\n");
        const decoded_start: u32 = @intCast(bundle.bytes.items.len);
        try bundle.bytes.ensureUnusedCapacity(gpa, encoded_cert.len);
        const dest_buf = bundle.bytes.allocatedSlice()[decoded_start..];
        bundle.bytes.items.len += try base64.decode(dest_buf, encoded_cert);
        try bundle.parseCert(gpa, decoded_start, now_sec);
    }
}

// ── Pod lifecycle ─────────────────────────────────────────────────────────

pub const PodSpec = struct {
    name: []const u8,
    image: []const u8,
    /// RuntimeClass name (gvisor by default — the repo's isolation
    /// default; kata/firecracker are the alternates).
    runtime_class: []const u8 = "gvisor",
    /// Container command (sandboxd as PID 1 in the shipped image).
    command: []const u8 = "/usr/local/bin/sandboxd",
};

pub const PodStatus = struct {
    phase: []const u8,
    pod_ip: []const u8,
};

/// Builds the create-Pod request body. Hand-rolled JSON (the repo's
/// convention: no codegen, no version-sensitive std.json.stringify).
pub fn podCreateJSON(allocator: std.mem.Allocator, spec: PodSpec) ![]u8 {
    var out = try std.ArrayList(u8).initCapacity(allocator, 512);
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, "{\"apiVersion\":\"v1\",\"kind\":\"Pod\",\"metadata\":{\"name\":\"");
    try appendEscaped(&out, allocator, spec.name);
    try out.appendSlice(allocator, "\",\"labels\":{\"app\":\"k8e-sandbox\",\"k8e-sandbox/managed\":\"true\"}},");
    try out.appendSlice(allocator, "\"spec\":{\"runtimeClassName\":\"");
    try appendEscaped(&out, allocator, spec.runtime_class);
    try out.appendSlice(allocator, "\",\"restartPolicy\":\"Never\",\"containers\":[{\"name\":\"sandbox\",\"image\":\"");
    try appendEscaped(&out, allocator, spec.image);
    try out.appendSlice(allocator, "\",\"command\":[\"");
    try appendEscaped(&out, allocator, spec.command);
    try out.appendSlice(allocator, "\"],\"ports\":[{\"name\":\"sandboxd\",\"containerPort\":2024}]}]}");
    try out.appendSlice(allocator, "}");
    return out.toOwnedSlice(allocator);
}

/// Parses the phase + pod IP from a Pod JSON body. Missing fields are
/// empty strings (a Pending Pod has no IP yet).
pub fn parsePodStatus(allocator: std.mem.Allocator, body: []const u8) !PodStatus {
    const Parsed = struct {
        status: ?struct {
            phase: ?[]const u8 = null,
            podIP: ?[]const u8 = null,
        } = null,
    };
    const parsed = std.json.parseFromSlice(Parsed, allocator, body, .{ .ignore_unknown_fields = true }) catch
        return error.PodStatusUnparseable;
    defer parsed.deinit();
    const s = parsed.value.status orelse return .{ .phase = "", .pod_ip = "" };
    return .{
        .phase = if (s.phase) |p| try allocator.dupe(u8, p) else try allocator.dupe(u8, ""),
        .pod_ip = if (s.podIP) |ip| try allocator.dupe(u8, ip) else try allocator.dupe(u8, ""),
    };
}

pub const Client = struct {
    allocator: std.mem.Allocator,
    transport: Transport,
    namespace: []const u8,
    image: []const u8,

    pub fn init(allocator: std.mem.Allocator, transport: Transport, cfg: Config, image: []const u8) Client {
        return .{
            .allocator = allocator,
            .transport = transport,
            .namespace = cfg.namespace,
            .image = image,
        };
    }

    fn podPath(self: *Client, name: []const u8) ![]u8 {
        return std.fmt.allocPrint(self.allocator, "/api/v1/namespaces/{s}/pods/{s}", .{ self.namespace, name });
    }

    /// Creates the sandbox Pod. 201 → created; 409 → already exists
    /// (the caller decides whether that is an error or a reclaim).
    /// One Client is bound to one namespace: create, get, list and
    /// delete all address the same one, so a Pod this client created
    /// is always findable and cleanable by it.
    pub fn createPod(self: *Client, spec: PodSpec) !RoundtripResult {
        const body = try podCreateJSON(self.allocator, spec);
        defer self.allocator.free(body);
        const path = try std.fmt.allocPrint(self.allocator, "/api/v1/namespaces/{s}/pods", .{self.namespace});
        defer self.allocator.free(path);
        return self.transport.roundtrip(self.allocator, "POST", path, body);
    }

    pub fn getPod(self: *Client, name: []const u8) !RoundtripResult {
        const path = try self.podPath(name);
        defer self.allocator.free(path);
        return self.transport.roundtrip(self.allocator, "GET", path, null);
    }

    pub fn deletePod(self: *Client, name: []const u8) !RoundtripResult {
        const path = try self.podPath(name);
        defer self.allocator.free(path);
        return self.transport.roundtrip(self.allocator, "DELETE", path, null);
    }

    /// Lists the controller's Pods (the reconciliation inventory).
    /// Both labels podCreateJSON writes are required: app alone would
    /// also match foreign Pods carrying the app label.
    pub fn listPods(self: *Client) !RoundtripResult {
        const path = try std.fmt.allocPrint(self.allocator, "/api/v1/namespaces/{s}/pods?labelSelector=app%3Dk8e-sandbox,k8e-sandbox%2Fmanaged%3Dtrue", .{self.namespace});
        defer self.allocator.free(path);
        return self.transport.roundtrip(self.allocator, "GET", path, null);
    }
};

fn appendEscaped(out: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            else => {
                if (c < 0x20) {
                    var buf: [8]u8 = undefined;
                    const t = try std.fmt.bufPrint(&buf, "\\u{x:0>4}", .{c});
                    try out.appendSlice(allocator, t);
                } else {
                    try out.append(allocator, c);
                }
            },
        }
    }
}

// ── tests ─────────────────────────────────────────────────────────────────

const testing = std.testing;

const SAMPLE_KUBECONFIG =
    \\apiVersion: v1
    \\kind: Config
    \\clusters:
    \\- cluster:
    \\    certificate-authority-data: aGVsbG8tY2E=
    \\    server: https://127.0.0.1:6443
    \\  name: gate
    \\contexts:
    \\- context:
    \\    cluster: gate
    \\    user: gate-admin
    \\  name: gate-ctx
    \\current-context: gate-ctx
    \\users:
    \\- name: gate-admin
    \\  user:
    \\    token: sekrit-token
;

test "kubeconfig extraction: server, CA, token from the current context" {
    var flat = Flat.parse(testing.allocator, SAMPLE_KUBECONFIG) catch return error.TestUnexpectedResult;
    defer flat.deinit();
    try testing.expectEqualStrings("gate-ctx", flat.currentContext().?);
    try testing.expectEqualStrings("gate", flat.contextCluster("gate-ctx").?);
    try testing.expectEqualStrings("gate-admin", flat.contextUser("gate-ctx").?);
    try testing.expectEqualStrings("https://127.0.0.1:6443", flat.clusterServer("gate").?);
    try testing.expectEqualStrings("sekrit-token", flat.userToken("gate-admin").?);
}

test "configFromKubeconfig decodes the CA and wires the bearer token" {
    // Write the sample to a temp file (libc path — the repo convention).
    const path = "/tmp/k8e-kube-test.yaml";
    const f = std.c.fopen(path.ptr, "w") orelse return error.FileNotFound;
    _ = std.c.fwrite(SAMPLE_KUBECONFIG.ptr, 1, SAMPLE_KUBECONFIG.len, f);
    _ = std.c.fclose(f);

    var cfg = try configFromKubeconfig(testing.allocator, path);
    defer cfg.deinit(testing.allocator);
    try testing.expectEqualStrings("https://127.0.0.1:6443", cfg.server);
    try testing.expectEqualStrings("sandbox-matrix", cfg.namespace);
    try testing.expectEqualStrings("sekrit-token", cfg.token.?);
    try testing.expectEqualStrings("hello-ca", cfg.ca_pem.?);
}

test "configFromEnv returns null without K8E_SANDBOX_KUBE_API" {
    // The test process does not set the env var (and a previous test's
    // unset persists); configFromEnv answers null → standalone mode.
    const cfg = try configFromEnv(testing.allocator);
    try testing.expect(cfg == null);
}

const FakeTransport = struct {
    allocator: std.mem.Allocator,
    calls: std.ArrayList([]const u8),
    // canned responses keyed by "METHOD path"
    responses: std.StringHashMap(RoundtripResult),

    fn init(allocator: std.mem.Allocator) FakeTransport {
        return .{
            .allocator = allocator,
            .calls = std.ArrayList([]const u8).initCapacity(allocator, 0) catch unreachable,
            .responses = std.StringHashMap(RoundtripResult).init(allocator),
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
        try self.responses.put(key, .{
            .status = status,
            .body = try self.allocator.dupe(u8, body),
        });
    }

    fn roundtripFn(ctx: *anyopaque, allocator: std.mem.Allocator, method: []const u8, path: []const u8, body: ?[]const u8) anyerror!RoundtripResult {
        const self: *FakeTransport = @ptrCast(@alignCast(ctx));
        const call = if (body) |b|
            try std.fmt.allocPrint(allocator, "{s} {s} {s}", .{ method, path, b })
        else
            try std.fmt.allocPrint(allocator, "{s} {s}", .{ method, path });
        try self.calls.append(allocator, call);
        var key_buf: [512]u8 = undefined;
        const key = try std.fmt.bufPrint(&key_buf, "{s} {s}", .{ method, path });
        if (self.responses.get(key)) |r| {
            return .{ .status = r.status, .body = try allocator.dupe(u8, r.body) };
        }
        return .{ .status = 404, .body = try allocator.dupe(u8, "{}") };
    }

    fn transport(self: *FakeTransport) Transport {
        return .{ .ctx = self, .roundtripFn = roundtripFn };
    }
};

test "podCreateJSON shapes the create body with runtimeClass and sandboxd port" {
    const body = try podCreateJSON(testing.allocator, .{
        .name = "sb-000001",
        .image = "ghcr.io/xiaods/k8e-sandbox:latest",
    });
    defer testing.allocator.free(body);
    try testing.expect(std.mem.indexOf(u8, body, "\"kind\":\"Pod\"") != null);
    try testing.expect(std.mem.indexOf(u8, body, "\"name\":\"sb-000001\"") != null);
    try testing.expect(std.mem.indexOf(u8, body, "\"runtimeClassName\":\"gvisor\"") != null);
    try testing.expect(std.mem.indexOf(u8, body, "\"containerPort\":2024") != null);
    try testing.expect(std.mem.indexOf(u8, body, "\"restartPolicy\":\"Never\"") != null);
}

test "Client.createPod posts to the namespace path with the JSON body" {
    var fake = FakeTransport.init(testing.allocator);
    defer fake.deinit();
    try fake.canned("POST", "/api/v1/namespaces/sandbox-matrix/pods", 201, "{\"kind\":\"Pod\"}");

    const cfg: Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    var client = Client.init(testing.allocator, fake.transport(), cfg, "img");
    const res = try client.createPod(.{ .name = "sb-1", .image = "img" });
    defer testing.allocator.free(res.body);
    try testing.expectEqual(@as(u16, 201), res.status);
    // The recorded call carries the create body.
    try testing.expect(std.mem.indexOf(u8, fake.calls.items[0], "\"name\":\"sb-1\"") != null);
    try testing.expect(std.mem.indexOf(u8, fake.calls.items[0], "\"runtimeClassName\":\"gvisor\"") != null);
}

test "Client.getPod parses phase and podIP; delete uses the pod path" {
    var fake = FakeTransport.init(testing.allocator);
    defer fake.deinit();
    try fake.canned("GET", "/api/v1/namespaces/sandbox-matrix/pods/sb-1", 200,
        \\{"kind":"Pod","status":{"phase":"Running","podIP":"10.42.0.5"}}
    );
    try fake.canned("DELETE", "/api/v1/namespaces/sandbox-matrix/pods/sb-1", 200, "{}");

    const cfg: Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    var client = Client.init(testing.allocator, fake.transport(), cfg, "img");
    const res = try client.getPod("sb-1");
    defer testing.allocator.free(res.body);
    try testing.expectEqual(@as(u16, 200), res.status);
    const st = try parsePodStatus(testing.allocator, res.body);
    defer {
        testing.allocator.free(st.phase);
        testing.allocator.free(st.pod_ip);
    }
    try testing.expectEqualStrings("Running", st.phase);
    try testing.expectEqualStrings("10.42.0.5", st.pod_ip);

    const del = try client.deletePod("sb-1");
    defer testing.allocator.free(del.body);
    try testing.expectEqual(@as(u16, 200), del.status);
    try testing.expect(std.mem.indexOf(u8, fake.calls.items[1], "DELETE /api/v1/namespaces/sandbox-matrix/pods/sb-1") != null);
}

test "parsePodStatus handles a Pending Pod with no IP" {
    const st = try parsePodStatus(testing.allocator,
        \\{"status":{"phase":"Pending"}}
    );
    defer {
        testing.allocator.free(st.phase);
        testing.allocator.free(st.pod_ip);
    }
    try testing.expectEqualStrings("Pending", st.phase);
    try testing.expectEqualStrings("", st.pod_ip);
}

test "listPods uses the managed label selector" {
    var fake = FakeTransport.init(testing.allocator);
    defer fake.deinit();
    try fake.canned("GET", "/api/v1/namespaces/sandbox-matrix/pods?labelSelector=app%3Dk8e-sandbox,k8e-sandbox%2Fmanaged%3Dtrue", 200, "{\"items\":[]}");

    const cfg: Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    var client = Client.init(testing.allocator, fake.transport(), cfg, "img");
    const res = try client.listPods();
    defer testing.allocator.free(res.body);
    try testing.expectEqual(@as(u16, 200), res.status);
    const call = fake.calls.items[0];
    try testing.expect(std.mem.indexOf(u8, call, "labelSelector=app%3Dk8e-sandbox") != null);
    // The managed marker podCreateJSON writes is part of the selector.
    try testing.expect(std.mem.indexOf(u8, call, "k8e-sandbox%2Fmanaged%3Dtrue") != null);
}

test "kubeconfig parser: name-first entries, per-entry isolation, context namespace" {
    const name_first =
        \\apiVersion: v1
        \\kind: Config
        \\clusters:
        \\- name: gate
        \\  cluster:
        \\    certificate-authority-data: aGVsbG8tY2E=
        \\    server: https://127.0.0.1:6443
        \\- name: gate2
        \\  cluster:
        \\    server: https://127.0.0.2:6443
        \\contexts:
        \\- name: gate-ctx
        \\  context:
        \\    cluster: gate
        \\    user: gate-admin
        \\    namespace: gate-ns
        \\current-context: gate-ctx
        \\users:
        \\- name: gate-admin
        \\  user:
        \\    token: sekrit-token
    ;
    var flat = Flat.parse(testing.allocator, name_first) catch return error.TestUnexpectedResult;
    defer flat.deinit();
    // Name-first cluster/context entries reach the nested maps.
    try testing.expectEqualStrings("https://127.0.0.1:6443", flat.clusterServer("gate").?);
    // Flat stores the raw (still base64) CA data.
    try testing.expectEqualStrings("aGVsbG8tY2E=", flat.clusterCA("gate").?);
    // A field of one entry never leaks into the next: gate2 has no CA.
    try testing.expectEqualStrings("https://127.0.0.2:6443", flat.clusterServer("gate2").?);
    try testing.expect(flat.clusterCA("gate2") == null);
    try testing.expectEqualStrings("gate", flat.contextCluster("gate-ctx").?);
    try testing.expectEqualStrings("gate-admin", flat.contextUser("gate-ctx").?);
    try testing.expectEqualStrings("gate-ns", flat.contextNamespace("gate-ctx").?);
    try testing.expectEqualStrings("sekrit-token", flat.userToken("gate-admin").?);
}

test "configFromKubeconfig uses the context namespace when present" {
    const ns_kubeconfig =
        \\apiVersion: v1
        \\kind: Config
        \\clusters:
        \\- cluster:
        \\    server: https://127.0.0.1:6443
        \\  name: gate
        \\contexts:
        \\- context:
        \\    cluster: gate
        \\    namespace: gate-ns
        \\  name: gate-ctx
        \\current-context: gate-ctx
    ;
    const path = "/tmp/k8e-kube-ns-test.yaml";
    const f = std.c.fopen(path.ptr, "w") orelse return error.FileNotFound;
    _ = std.c.fwrite(ns_kubeconfig.ptr, 1, ns_kubeconfig.len, f);
    _ = std.c.fclose(f);

    var cfg = try configFromKubeconfig(testing.allocator, path);
    defer cfg.deinit(testing.allocator);
    try testing.expectEqualStrings("gate-ns", cfg.namespace);
}

test "HttpTransport refuses to carry a bearer token over plaintext" {
    var t = HttpTransport.init(testing.allocator, undefined, .{
        .server = "http://127.0.0.1:6443",
        .namespace = "sandbox-matrix",
        .token = "sekrit",
    });
    const res = t.transport().roundtrip(testing.allocator, "GET", "/api/v1/namespaces/sandbox-matrix/pods", null);
    try testing.expectError(error.TokenRequiresHttps, res);
}

test "HttpTransport builds a CA bundle from PEM memory" {
    const test_ca_pem =
        \\-----BEGIN CERTIFICATE-----
        \\MIICqjCCAZICCQC+l4fg4d6efjANBgkqhkiG9w0BAQsFADAWMRQwEgYDVQQDDAtr
        \\OGUtdGVzdC1jYTAgFw0yNjEyMjMwMjU3NDBaGA8yMTI2MTEyOTAyNTc0MFowFjEU
        \\MBIGA1UEAwwLazhlLXRlc3QtY2EwggEiMA0GCSqGSIb3DQEBAQUAA4IBDwAwggEK
        \\AoIBAQDiGkulh+QMhOEMNveG2hlBO+h6pbG2g/aMJZHA9MA+N7ZxFvep4ktras/p
        \\9p34B40S8CknW6QTWm+VRLhK6GUJ2HZtvKEJY56kMvj4/aK9VAH6rUKtyObWFVCV
        \\b7FlABW6NhxvdJkfDQeK5zuY9CyDpzKV8qtCSnGRkMp3EITMmlclsRGxU77lsOEy
        \\B3Ii6DcY52llD+5DuL/1ZdONucWJfuHgdGr1Qa81ItYwiuw/hX+dKZ6ofapH5rmu
        \\HlmQvMPTtTPBsYNYXq/ltO/LAjQKaWuQxbv9sRYpqWOTZ8PCOvFeqlSYWPHtuvF0
        \\vLt5frjNGwopQu9e97jFUXoy3OqLAgMBAAEwDQYJKoZIhvcNAQELBQADggEBAFuD
        \\Pu533/YvWT0m3FN+QD0KFuYps4c0Ok94MbN7DlSp4WPA+EHPYgrb9GSGBpYgSdlJ
        \\WkvyY2Gapa4Cde6VIv9Rqqr42twSRuXs00xnqREG7hOao3Oy6YSegFrstyGCRTom
        \\njpVA1u6cCvgIKVhjtW1Qvh3BuR7tKIjWV9mnSgPwqxJvipUBh96lI3i1/lR8ff8
        \\Bd5fhwON+Tgedd/KccuQOlc3rp+XTdh7yn3XP3hpQ9o99WuYzX7xAWpNNb8tXFBj
        \\C0PAg6fRGNbgjz48xyG7QQfvcpWjzPx2pe2uWnoQmi29vsbu4nFCrdG8OVO89nkp
        \\KTf7v1J2v5lfbK65cEY=
        \\-----END CERTIFICATE-----
    ;
    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(testing.allocator);
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    const now = std.Io.Clock.real.now(threaded.io());
    try bundleAddCertsFromPem(&bundle, testing.allocator, now.toSeconds(), test_ca_pem);
    // The subject name is indexed: exactly one CA was parsed and kept.
    try testing.expectEqual(@as(usize, 1), bundle.map.count());
}
