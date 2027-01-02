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
///   K8E_SANDBOX_KUBE_TOKEN   — bearer token (or K8E_SANDBOX_KUBE_TOKEN_FILE:
///                              a path to one — the in-cluster ServiceAccount
///                              mount, used by the cluster install manifest)
///   K8E_SANDBOX_KUBE_CA      — path to the cluster CA PEM file
///   K8E_SANDBOX_KUBE_NAMESPACE — namespace (default sandbox-matrix)
/// Returns null when K8E_SANDBOX_KUBE_API is unset (standalone mode).
pub fn configFromEnv(allocator: std.mem.Allocator) !?Config {
    const api_raw = std.c.getenv("K8E_SANDBOX_KUBE_API") orelse return null;
    const api = std.mem.sliceTo(api_raw, 0);
    if (api.len == 0) return null;
    // Stage the first two allocations before cfg exists: a struct literal
    // evaluates its fields in order, so a failed namespace dupe would
    // leak the server dupe if the errdefer came after the literal.
    var cfg: Config = .{ .server = "", .namespace = "" };
    errdefer cfg.deinit(allocator);
    cfg.server = try allocator.dupe(u8, std.mem.sliceTo(api, 0));
    cfg.namespace = try allocator.dupe(u8, "sandbox-matrix");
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
    } else if (std.c.getenv("K8E_SANDBOX_KUBE_TOKEN_FILE")) |tok_file| {
        // In-cluster ServiceAccount token: mounted as a file, not an env
        // value (the manifest sets this path).
        const tf = std.mem.sliceTo(tok_file, 0);
        if (tf.len > 0) {
            const data = readFilePath(allocator, tf) catch null;
            if (data) |d| {
                // Free the file buffer on every path — including a failed
                // token duplication — so the read itself never leaks.
                defer allocator.free(d);
                const trimmed = std.mem.trim(u8, d, " \r\n");
                if (trimmed.len > 0) {
                    cfg.token = try allocator.dupe(u8, trimmed);
                }
            }
        }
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

    // Stage the first two allocations before cfg exists (see configFromEnv):
    // a failed namespace dupe must not leak the server dupe.
    var cfg: Config = .{ .server = "", .namespace = "" };
    errdefer cfg.deinit(allocator);
    cfg.server = try allocator.dupe(u8, server);
    cfg.namespace = try allocator.dupe(u8, "sandbox-matrix");

    // The selected context may pin a namespace; the repo-wide convention
    // is only the fallback when it omits one.
    if (flat.contextNamespace(current)) |ns| {
        if (ns.len > 0) {
            const dup = try allocator.dupe(u8, ns);
            allocator.free(cfg.namespace);
            cfg.namespace = dup;
        }
    }

    // CA: embedded certificate-authority-data wins; otherwise the
    // certificate-authority file, resolved relative to the kubeconfig's
    // directory (the kubeconfig convention for relative paths), so the
    // transport receives the configured CA either way.
    if (flat.clusterCA(ctx_cluster)) |b64| {
        const decoder = std.base64.standard.Decoder;
        const max_len = decoder.calcSizeForSlice(b64) catch return error.KubeconfigBadCA;
        const out = try allocator.alloc(u8, max_len);
        decoder.decode(out, b64) catch {
            allocator.free(out);
            return error.KubeconfigBadCA;
        };
        cfg.ca_pem = out;
    } else if (flat.clusterCAFile(ctx_cluster)) |ca_path| {
        cfg.ca_pem = try readCAFile(allocator, path, ca_path);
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

// std.c does not declare ferror in 0.17; libc provides it.
extern "c" fn ferror(stream: *std.c.FILE) c_int;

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
    // Staged cleanup: a failed realloc or a failed shrink-to-size must
    // release the buffer that was allocated so far.
    errdefer allocator.free(buf);
    while (true) {
        if (size == cap) {
            cap *= 2;
            buf = try allocator.realloc(buf, cap);
        }
        const n = std.c.fread(buf.ptr + size, 1, cap - size, f);
        if (n == 0) {
            // fread answers 0 on EOF *and* on a read error; ferror
            // distinguishes them so a short read is never mistaken for
            // the end of the file.
            if (ferror(f) != 0) return error.FileReadFailed;
            break;
        }
        size += n;
    }
    return try allocator.realloc(buf, size);
}

/// Reads a kubeconfig `certificate-authority` entry: absolute paths stand;
/// relative paths resolve against the kubeconfig's directory.
fn readCAFile(allocator: std.mem.Allocator, kubeconfig_path: []const u8, ca_path: []const u8) ![]u8 {
    if (ca_path.len > 0 and ca_path[0] == '/')
        return readFilePath(allocator, ca_path);
    const dir = std.fs.path.dirname(kubeconfig_path) orelse ".";
    const full = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, ca_path });
    defer allocator.free(full);
    return readFilePath(allocator, full);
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
        var ca_file: ?[]const u8 = null;
        var token: ?[]const u8 = null;
        var ctx_cluster: ?[]const u8 = null;
        var ctx_user: ?[]const u8 = null;
        var ctx_namespace: ?[]const u8 = null;
        // Indentation is tracked RELATIVE to each list entry: kubeconfig
        // files are valid YAML at any indent width, so an absolute depth
        // (lead/2) misparses equivalently indented files (a 4-space or
        // indented-sequence file would never reach its nested maps and
        // fail with KubeconfigNoContext). item_key_indent is the column
        // of the current entry's mapping keys; a deeper line belongs to
        // the entry's nested map.
        var item_key_indent: ?usize = null;

        const F = struct {
            fn flush(
                a_: std.mem.Allocator,
                map_: *std.StringHashMap([]const u8),
                section_: Section,
                name_: ?[]const u8,
                server_: ?[]const u8,
                ca_: ?[]const u8,
                ca_file_: ?[]const u8,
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
                        if (ca_file_) |c| try map_.put(try std.fmt.allocPrint(a_, "cluster:{s}:ca-file", .{n}), try a_.dupe(u8, c));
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
                ca_file_: *?[]const u8,
                token_: *?[]const u8,
                ctx_cluster_: *?[]const u8,
                ctx_user_: *?[]const u8,
                ctx_namespace_: *?[]const u8,
            ) void {
                entry_name_.* = null;
                server_.* = null;
                ca_.* = null;
                ca_file_.* = null;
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

            var content = line;
            var is_list = false;
            var item_key_col: ?usize = null; // column of the dash entry's first key
            if (std.mem.startsWith(u8, content, "- ")) {
                is_list = true;
                content = content[2..];
                const key_lead = content.len - std.mem.trimStart(u8, content, " \t").len;
                item_key_col = lead + 2 + key_lead;
            } else if (std.mem.eql(u8, content, "-")) {
                // A bare "-" still closes the previous entry: flush
                // and reset it here, before the colon lookup below
                // would skip this line entirely and carry the previous
                // entry's fields into this one. The key column defers
                // to the first key line that follows.
                try F.flush(a, &map, section, entry_name, server, ca, ca_file, token, ctx_cluster, ctx_user, ctx_namespace);
                F.resetEntry(&entry_name, &server, &ca, &ca_file, &token, &ctx_cluster, &ctx_user, &ctx_namespace);
                sub = .none;
                item_key_indent = null;
                continue;
            }
            const colon = std.mem.indexOfScalar(u8, content, ':') orelse continue;
            const key = std.mem.trim(u8, content[0..colon], " \t");
            const value = try decodeYamlScalar(a, std.mem.trim(u8, content[colon + 1 ..], " \t"));

            if (is_list) {
                // A new entry begins: flush the previous one and drop its
                // retained values, so a populated field can never leak
                // from one entry into the next.
                try F.flush(a, &map, section, entry_name, server, ca, ca_file, token, ctx_cluster, ctx_user, ctx_namespace);
                F.resetEntry(&entry_name, &server, &ca, &ca_file, &token, &ctx_cluster, &ctx_user, &ctx_namespace);
                sub = if (std.mem.eql(u8, key, "cluster"))
                    .cluster
                else if (std.mem.eql(u8, key, "context"))
                    .context
                else if (std.mem.eql(u8, key, "user"))
                    .user
                else
                    .none;
                item_key_indent = item_key_col;
                // Any section may open with "- name: <n>" directly
                // (name-first form; the nested map follows).
                if (section != .none and std.mem.eql(u8, key, "name") and value.len > 0) {
                    entry_name = try a.dupe(u8, value);
                    sub = .none;
                }
                continue;
            }

            // Top level: section headers and root scalar keys. A root
            // mapping key always starts at column 0 in valid YAML.
            if (lead == 0) {
                if (value.len == 0) {
                    const next_section: ?Section = if (std.mem.eql(u8, key, "clusters"))
                        .clusters
                    else if (std.mem.eql(u8, key, "contexts"))
                        .contexts
                    else if (std.mem.eql(u8, key, "users"))
                        .users
                    else
                        null;
                    if (next_section) |s| {
                        try F.flush(a, &map, section, entry_name, server, ca, ca_file, token, ctx_cluster, ctx_user, ctx_namespace);
                        section = s;
                        F.resetEntry(&entry_name, &server, &ca, &ca_file, &token, &ctx_cluster, &ctx_user, &ctx_namespace);
                        sub = .none;
                        item_key_indent = null;
                    }
                    continue;
                }
                if (std.mem.eql(u8, key, "current-context")) {
                    try map.put(try a.dupe(u8, "current-context"), try a.dupe(u8, value));
                }
                continue;
            }

            // Below the top level, relative to the current entry. A line
            // deeper than the entry's key column belongs to the entry's
            // nested map (server/CA/token/…); a line at the column is an
            // entry-level key (name, or the nested map opener).
            const entry_col = item_key_indent orelse blk: {
                // A bare "-" opened the entry with no key on its line:
                // the first key line that follows sets the column.
                item_key_indent = lead;
                break :blk lead;
            };
            if (lead <= entry_col) {
                if (lead < entry_col) continue; // outside any entry
                if (std.mem.eql(u8, key, "name") and value.len > 0 and section != .none) {
                    entry_name = try a.dupe(u8, value);
                    continue;
                }
                if (value.len == 0 and section != .none) {
                    // The entry's nested map opens ("cluster:", "context:",
                    // "user:") — name-first entries reach here after
                    // "- name:".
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
                continue;
            }
            if (section == .clusters and sub == .cluster) {
                if (std.mem.eql(u8, key, "server")) server = try a.dupe(u8, value);
                if (std.mem.eql(u8, key, "certificate-authority-data")) ca = try a.dupe(u8, value);
                if (std.mem.eql(u8, key, "certificate-authority")) ca_file = try a.dupe(u8, value);
            } else if (section == .contexts and sub == .context) {
                if (std.mem.eql(u8, key, "cluster")) ctx_cluster = try a.dupe(u8, value);
                if (std.mem.eql(u8, key, "user")) ctx_user = try a.dupe(u8, value);
                if (std.mem.eql(u8, key, "namespace")) ctx_namespace = try a.dupe(u8, value);
            } else if (section == .users and sub == .user) {
                if (std.mem.eql(u8, key, "token")) token = try a.dupe(u8, value);
            }
        }
        try F.flush(a, &map, section, entry_name, server, ca, ca_file, token, ctx_cluster, ctx_user, ctx_namespace);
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

    pub fn clusterCAFile(self: *Flat, cluster_name: []const u8) ?[]const u8 {
        var buf: [256]u8 = undefined;
        const key = std.fmt.bufPrint(&buf, "cluster:{s}:ca-file", .{cluster_name}) catch return null;
        return self.map.get(key);
    }

    pub fn userToken(self: *Flat, user_name: []const u8) ?[]const u8 {
        var buf: [256]u8 = undefined;
        const key = std.fmt.bufPrint(&buf, "user:{s}:token", .{user_name}) catch return null;
        return self.map.get(key);
    }
};

// ── Transport seam ────────────────────────────────────────────────────────

/// Decodes a YAML scalar the way kubeconfig values use it: plain,
/// single-quoted, or double-quoted. The parser used to only trim quote
/// characters off the ends, so a token written as 'sec''ret' kept its
/// doubled apostrophe and the transport sent a wrong bearer token.
/// Single quotes: '' escapes a quote. Double quotes: backslash escapes
/// (\\, \", \', \n, \r, \t, \0, \uNNNN). Unquoted scalars pass through.
fn decodeYamlScalar(a: std.mem.Allocator, raw: []const u8) ![]const u8 {
    if (raw.len < 2) return raw;
    const quote = raw[0];
    if (quote != '\'' and quote != '"') return raw;
    // Find the closing quote; ignore anything after it (kubeconfig
    // scalars never carry trailing content, but stay lenient).
    var end: usize = raw.len;
    var i: usize = 1;
    while (i < raw.len) : (i += 1) {
        if (quote == '\'') {
            if (raw[i] == '\'') {
                if (i + 1 < raw.len and raw[i + 1] == '\'') {
                    i += 1;
                    continue;
                }
                end = i;
                break;
            }
        } else {
            if (raw[i] == '\\') {
                i += 1;
                continue;
            }
            if (raw[i] == '"') {
                end = i;
                break;
            }
        }
    }
    const inner = raw[1..end];
    if (quote == '\'') {
        if (std.mem.indexOfScalar(u8, inner, '\'') == null) return inner;
        var out = try std.ArrayList(u8).initCapacity(a, inner.len);
        var j: usize = 0;
        while (j < inner.len) : (j += 1) {
            if (inner[j] == '\'' and j + 1 < inner.len and inner[j + 1] == '\'') {
                try out.append(a, '\'');
                j += 1;
            } else {
                try out.append(a, inner[j]);
            }
        }
        return out.items;
    }
    if (std.mem.indexOfScalar(u8, inner, '\\') == null) return inner;
    var out = try std.ArrayList(u8).initCapacity(a, inner.len);
    var j: usize = 0;
    while (j < inner.len) : (j += 1) {
        if (inner[j] != '\\' or j + 1 >= inner.len) {
            try out.append(a, inner[j]);
            continue;
        }
        j += 1;
        switch (inner[j]) {
            'n' => try out.append(a, '\n'),
            'r' => try out.append(a, '\r'),
            't' => try out.append(a, '\t'),
            '0' => try out.append(a, 0),
            'b' => try out.append(a, 0x08),
            'f' => try out.append(a, 0x0c),
            'u' => {
                if (j + 4 < inner.len) {
                    const cp = std.fmt.parseInt(u21, inner[j + 1 .. j + 5], 16) catch {
                        try out.append(a, inner[j]);
                        continue;
                    };
                    var buf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(cp, &buf) catch {
                        try out.append(a, inner[j]);
                        continue;
                    };
                    try out.appendSlice(a, buf[0..n]);
                    j += 4;
                } else {
                    try out.append(a, inner[j]);
                }
            },
            // \\ \" \' and any unknown escape keeps the character itself.
            else => try out.append(a, inner[j]),
        }
    }
    return out.items;
}

pub const RoundtripResult = struct {
    status: u16,
    body: []u8, // owned by the transport's caller
};

/// Monotonic nanoseconds — the clock Transport deadlines are expressed
/// in. Both the cluster runtime's wait budget and HttpTransport's
/// between-phase checks read this one clock, so a deadline computed by
/// the caller means the same instant inside the transport.
pub fn monotonicNowNs() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

fn checkDeadline(deadline_ns: ?u64) !void {
    if (deadline_ns) |d| {
        if (monotonicNowNs() >= d) return error.DeadlineExceeded;
    }
}

pub const Transport = struct {
    ctx: *anyopaque,
    /// `deadline_ns` is a monotonicNowNs() deadline (or null for no
    /// deadline): the caller propagates its remaining budget here so a
    /// request started near the deadline cannot have its success
    /// accepted after the budget expired. Implementations check it
    /// between phases; std 0.17.1's http.Client has no per-call
    /// deadline for a single blocking send/receiveHead, so one phase
    /// can still overrun — but its result is then rejected with
    /// error.DeadlineExceeded instead of being consumed.
    roundtripFn: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, method: []const u8, path: []const u8, body: ?[]const u8, deadline_ns: ?u64) anyerror!RoundtripResult,

    pub fn roundtrip(self: Transport, allocator: std.mem.Allocator, method: []const u8, path: []const u8, body: ?[]const u8, deadline_ns: ?u64) anyerror!RoundtripResult {
        return self.roundtripFn(self.ctx, allocator, method, path, body, deadline_ns);
    }
};

/// Production transport: std.http.Client with a custom CA bundle and a
/// Bearer token. Client certificates are not supported by std's TLS
/// stack — alpha uses tokens (see the module comment).
///
/// Deadline handling: the caller's monotonic deadline is checked
/// before sending, after the response head arrives, and before each
/// body chunk, so an overrun phase's result is rejected rather than
/// consumed. A single blocking send/receiveHead still has no deadline
/// parameter in the pinned std (0.17.1), so one phase that never
/// completes can block past the deadline; the exec path additionally
/// bounds the work itself via the command timeout.
pub const HttpTransport = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: Config,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, cfg: Config) HttpTransport {
        return .{ .allocator = allocator, .io = io, .cfg = cfg };
    }

    fn roundtripFn(ctx: *anyopaque, allocator: std.mem.Allocator, method: []const u8, path: []const u8, body: ?[]const u8, deadline_ns: ?u64) anyerror!RoundtripResult {
        const self: *HttpTransport = @ptrCast(@alignCast(ctx));
        try checkDeadline(deadline_ns);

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
        else if (std.mem.eql(u8, method, "PUT"))
            .PUT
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

        try checkDeadline(deadline_ns);
        if (body) |b| {
            try req.sendBodyComplete(@constCast(b));
        } else {
            try req.sendBodiless();
        }

        var redirect_buf: [2048]u8 = undefined;
        var resp = try req.receiveHead(&redirect_buf);
        // A head that arrives after the caller's budget expired is not
        // a success the caller may consume.
        try checkDeadline(deadline_ns);
        var transfer_buf: [16384]u8 = undefined;
        const reader = resp.reader(&transfer_buf);
        var out = try std.ArrayList(u8).initCapacity(allocator, 256);
        errdefer out.deinit(allocator);
        var chunk: [4096]u8 = undefined;
        while (true) {
            try checkDeadline(deadline_ns);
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

// ── resource quantities (Phase 2 oversubscription) ───────────────────────

/// Parses a Kubernetes CPU quantity into millicores: "8" → 8000,
/// "500m" → 500, "1.5" → 1500, "0.5" → 500. Null on an unparseable
/// value (the caller treats a node with no parseable allocatable as
/// "capacity unknown", never as unlimited).
pub fn parseCpuMillis(s: []const u8) ?u64 {
    if (s.len == 0) return null;
    if (s[s.len - 1] == 'm') {
        const v = std.fmt.parseInt(u64, s[0 .. s.len - 1], 10) catch return null;
        return v;
    }
    // Decimal cores ("8", "1.5", "0.25"): integer part * 1000 plus the
    // fraction scaled to millicores (up to 3 fractional digits).
    var int_part: u64 = 0;
    var frac_part: u64 = 0;
    var frac_digits: usize = 0;
    var seen_dot = false;
    var seen_digit = false;
    for (s) |c| {
        if (c == '.') {
            if (seen_dot) return null;
            seen_dot = true;
            continue;
        }
        if (c < '0' or c > '9') return null;
        seen_digit = true;
        if (!seen_dot) {
            int_part = std.math.mul(u64, int_part, 10) catch return null;
            int_part = std.math.add(u64, int_part, c - '0') catch return null;
        } else {
            if (frac_digits < 3) {
                frac_part = frac_part * 10 + (c - '0');
                frac_digits += 1;
            } else if (c != '0') {
                return null; // sub-millicore precision is not representable
            }
        }
    }
    if (!seen_digit) return null;
    var frac_millis = frac_part;
    while (frac_digits < 3) : (frac_digits += 1) frac_millis *= 10;
    const whole = std.math.mul(u64, int_part, 1000) catch return null;
    return std.math.add(u64, whole, frac_millis) catch null;
}

/// Parses a Kubernetes memory quantity into bytes: "512Mi", "16Gi",
/// "1G"/"1M"/"1K" (decimal), "1000000" (plain bytes), "1e9" not
/// supported. Null on an unparseable value.
pub fn parseMemoryBytes(s: []const u8) ?u64 {
    if (s.len == 0) return null;
    const suffixes = [_]struct { suffix: []const u8, mult: u64 }{
        .{ .suffix = "Ki", .mult = 1024 },
        .{ .suffix = "Mi", .mult = 1024 * 1024 },
        .{ .suffix = "Gi", .mult = 1024 * 1024 * 1024 },
        .{ .suffix = "Ti", .mult = 1024 * 1024 * 1024 * 1024 },
        .{ .suffix = "K", .mult = 1000 },
        .{ .suffix = "M", .mult = 1000 * 1000 },
        .{ .suffix = "G", .mult = 1000 * 1000 * 1000 },
        .{ .suffix = "T", .mult = 1000 * 1000 * 1000 * 1000 },
    };
    for (suffixes) |sfx| {
        if (std.mem.endsWith(u8, s, sfx.suffix)) {
            const num = s[0 .. s.len - sfx.suffix.len];
            if (num.len == 0) return null;
            const v = std.fmt.parseInt(u64, num, 10) catch return null;
            return std.math.mul(u64, v, sfx.mult) catch null;
        }
    }
    return std.fmt.parseInt(u64, s, 10) catch null;
}

/// One node's declared allocatable capacity from `/api/v1/nodes`.
/// Zero means "not declared / unparseable" — callers treat that as
/// unknown capacity, never as unlimited.
pub const NodeAllocatable = struct {
    name: []u8,
    cpu_millis: u64,
    memory_bytes: u64,
};

/// Parses every node's `status.allocatable.{cpu,memory}` (input order).
/// A malformed document is NodeListFailed at the caller; a node whose
/// allocatable is missing simply has zeroes.
pub fn parseNodeAllocatable(allocator: std.mem.Allocator, body: []const u8) ![]NodeAllocatable {
    const Doc = struct {
        items: ?[]const struct {
            metadata: ?struct { name: ?[]const u8 = null } = null,
            status: ?struct {
                allocatable: ?struct {
                    cpu: ?[]const u8 = null,
                    memory: ?[]const u8 = null,
                } = null,
            } = null,
        } = null,
    };
    var parsed = std.json.parseFromSlice(Doc, allocator, body, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NodeListFailed,
    };
    defer parsed.deinit();
    const items = parsed.value.items orelse return error.NodeListFailed;
    var out = std.ArrayList(NodeAllocatable).initCapacity(allocator, 0) catch return error.OutOfMemory;
    errdefer {
        for (out.items) |n| allocator.free(n.name);
        out.deinit(allocator);
    }
    for (items) |item| {
        const name: []const u8 = if (item.metadata) |m| (m.name orelse "") else "";
        if (name.len == 0) continue;
        const alloc = if (item.status) |st| (st.allocatable orelse null) else null;
        const cpu_millis: u64 = if (alloc) |a| (if (a.cpu) |c| parseCpuMillis(c) orelse 0 else 0) else 0;
        const memory_bytes: u64 = if (alloc) |a| (if (a.memory) |m| parseMemoryBytes(m) orelse 0 else 0) else 0;
        const duped = allocator.dupe(u8, name) catch |err| {
            return err;
        };
        out.append(allocator, .{ .name = duped, .cpu_millis = cpu_millis, .memory_bytes = memory_bytes }) catch |err| {
            allocator.free(duped);
            return err;
        };
    }
    const slice = out.toOwnedSlice(allocator) catch |err| return err;
    out.deinit(allocator);
    return slice;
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
    /// Workbench bearer token injected as the container's
    /// LOOPX_WORKBENCH_TOKEN env (the k8e-sandbox-workbench Secret's
    /// value): sandboxd reads its own environ and forwards it to the
    /// supervised workbench, so the /w/{id}/ proxy and the receiver
    /// share the credential. Empty (default) injects nothing — the
    /// pre-token Pod contract.
    workbench_token: []const u8 = "",
    /// The node the Pod is pinned to (spec.nodeName). Empty (default)
    /// lets the scheduler place it; the cluster Worker pins per its
    /// per-node capacity decision (pillar 2's density target: fill
    /// nodes to their Actor budget before spilling to the next).
    node_name: []const u8 = "",
    /// Container resource requests (Kubernetes quantity strings, e.g.
    /// "500m" / "512Mi"). Empty (default) omits the resources block —
    /// the pre-oversubscription Pod shape. Set by the cluster Worker
    /// when K8E_SANDBOX_CPU_REQUEST / K8E_SANDBOX_MEMORY_REQUEST are
    /// configured, so the node-level oversubscription scheduler can
    /// account for this Pod's share (roadmap Phase 2: high-density
    /// scheduling and resource oversubscription control).
    cpu_request: []const u8 = "",
    memory_request: []const u8 = "",
};

pub const PodStatus = struct {
    phase: []const u8,
    pod_ip: []const u8,
    /// RFC 3339 deletionTimestamp; empty while the Pod is live. A set
    /// value means the Pod has started terminating: its name and IP are
    /// about to be recycled and must not be adopted as a live sandbox.
    deletion_timestamp: []const u8 = "",
};

/// Builds the create-Pod request body. Hand-rolled JSON (the repo's
/// convention: no codegen, no version-sensitive std.json.stringify).
///
/// automountServiceAccountToken is explicitly false: the sandbox Pod
/// must not receive the namespace default ServiceAccount credential —
/// the same no-mount control the sandboxmatrix spec enforces. Without
/// it, a Pod where effective admission leaves automount enabled could
/// read that token from inside the sandbox.
pub fn podCreateJSON(allocator: std.mem.Allocator, spec: PodSpec) ![]u8 {
    var out = try std.ArrayList(u8).initCapacity(allocator, 512);
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, "{\"apiVersion\":\"v1\",\"kind\":\"Pod\",\"metadata\":{\"name\":\"");
    try appendEscaped(&out, allocator, spec.name);
    try out.appendSlice(allocator, "\",\"labels\":{\"app\":\"k8e-sandbox\",\"k8e-sandbox/managed\":\"true\"}},");
    try out.appendSlice(allocator, "\"spec\":{\"runtimeClassName\":\"");
    try appendEscaped(&out, allocator, spec.runtime_class);
    // The per-node placement decision (pillar 2's density target):
    // pin the Pod to the node the Worker picked. A Pod-level field —
    // it must land in the spec, not the container object.
    if (spec.node_name.len > 0) {
        try out.appendSlice(allocator, ",\"nodeName\":\"");
        try appendEscaped(&out, allocator, spec.node_name);
        try out.appendSlice(allocator, "\"");
    }
    try out.appendSlice(allocator, "\",\"restartPolicy\":\"Never\",\"automountServiceAccountToken\":false,\"containers\":[{\"name\":\"sandbox\",\"image\":\"");
    try appendEscaped(&out, allocator, spec.image);
    try out.appendSlice(allocator, "\",\"command\":[\"");
    try appendEscaped(&out, allocator, spec.command);
    try out.appendSlice(allocator, "\"],\"ports\":[{\"name\":\"sandboxd\",\"containerPort\":2024}]");
    if (spec.workbench_token.len > 0) {
        // The Workbench bearer token rides the container env: sandboxd
        // reads its own environ and forwards it to the supervised
        // workbench, matching the sender/receiver credential the
        // cluster install guide promises.
        try out.appendSlice(allocator, ",\"env\":[{\"name\":\"LOOPX_WORKBENCH_TOKEN\",\"value\":\"");
        try appendEscaped(&out, allocator, spec.workbench_token);
        try out.appendSlice(allocator, "\"}]");
    }
    if (spec.cpu_request.len > 0 or spec.memory_request.len > 0) {
        // Resource requests: the oversubscription scheduler accounts
        // each Pod's share against the node's allocatable * ratio, and
        // the kubelet/scheduler need the same numbers to place it.
        try out.appendSlice(allocator, ",\"resources\":{\"requests\":{");
        var wrote = false;
        if (spec.cpu_request.len > 0) {
            try out.appendSlice(allocator, "\"cpu\":\"");
            try appendEscaped(&out, allocator, spec.cpu_request);
            try out.appendSlice(allocator, "\"");
            wrote = true;
        }
        if (spec.memory_request.len > 0) {
            if (wrote) try out.append(allocator, ',');
            try out.appendSlice(allocator, "\"memory\":\"");
            try appendEscaped(&out, allocator, spec.memory_request);
            try out.appendSlice(allocator, "\"");
        }
        try out.appendSlice(allocator, "}}");
    }
    try out.appendSlice(allocator, "}]}");
    try out.appendSlice(allocator, "}");
    return out.toOwnedSlice(allocator);
}

/// Builds the Lease JSON body for create/update. Hand-rolled (the repo
/// convention): metadata.resourceVersion is included only when the
/// update carries the version from the GET (optimistic concurrency —
/// the API server answers 409 when another replica updated the lease).
pub fn leaseBody(
    allocator: std.mem.Allocator,
    name: []const u8,
    holder: []const u8,
    duration_secs: u32,
    now_unix: i64,
    resource_version: []const u8,
) ![]u8 {
    var out = try std.ArrayList(u8).initCapacity(allocator, 256);
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"apiVersion\":\"coordination.k8s.io/v1\",\"kind\":\"Lease\",\"metadata\":{\"name\":\"");
    try appendEscaped(&out, allocator, name);
    try out.appendSlice(allocator, "\"");
    if (resource_version.len > 0) {
        try out.appendSlice(allocator, ",\"resourceVersion\":\"");
        try appendEscaped(&out, allocator, resource_version);
        try out.appendSlice(allocator, "\"");
    }
    try out.appendSlice(allocator, "},\"spec\":{\"holderIdentity\":\"");
    try appendEscaped(&out, allocator, holder);
    try out.appendSlice(allocator, "\",\"leaseDurationSeconds\":");
    var num_buf: [16]u8 = undefined;
    // A u32 always fits in 16 bytes: the bufPrint failure is
    // impossible, not an allocation failure.
    try out.appendSlice(allocator, std.fmt.bufPrint(&num_buf, "{d}", .{duration_secs}) catch unreachable);
    try out.appendSlice(allocator, ",\"renewTime\":\"");
    var ts_buf: [20]u8 = undefined;
    const leader = @import("leader.zig");
    try out.appendSlice(allocator, leader.formatRfc3339(&ts_buf, now_unix));
    try out.appendSlice(allocator, "\"}}");
    return out.toOwnedSlice(allocator);
}

/// Parses the phase, pod IP and deletionTimestamp from a Pod JSON body.
/// Missing fields are empty strings (a Pending Pod has no IP yet).
pub fn parsePodStatus(allocator: std.mem.Allocator, body: []const u8) !PodStatus {
    const Parsed = struct {
        metadata: ?struct {
            deletionTimestamp: ?[]const u8 = null,
        } = null,
        status: ?struct {
            phase: ?[]const u8 = null,
            podIP: ?[]const u8 = null,
        } = null,
    };
    const parsed = std.json.parseFromSlice(Parsed, allocator, body, .{ .ignore_unknown_fields = true }) catch
        return error.PodStatusUnparseable;
    defer parsed.deinit();
    const s = parsed.value.status;
    const deleting: []const u8 = if (parsed.value.metadata) |m| (m.deletionTimestamp orelse "") else "";
    // Staged dupes: a failed later allocation must release the earlier
    // ones instead of leaking them.
    const phase = try allocator.dupe(u8, if (s) |st| (st.phase orelse "") else "");
    errdefer allocator.free(phase);
    const pod_ip = try allocator.dupe(u8, if (s) |st| (st.podIP orelse "") else "");
    errdefer allocator.free(pod_ip);
    const deletion_timestamp = try allocator.dupe(u8, deleting);
    errdefer allocator.free(deletion_timestamp);
    return .{
        .phase = phase,
        .pod_ip = pod_ip,
        .deletion_timestamp = deletion_timestamp,
    };
}

/// A Kubernetes Pod name is a DNS-1123 subdomain: lowercase
/// alphanumerics, '-' and '.', 1-253 bytes, starting and ending with an
/// alphanumeric. get/delete build request paths by interpolating the
/// caller's name, so an id containing '/', '?', '#' or '..' would
/// retarget the request at a different resource; validate before the
/// path is built (and re-check any externally sourced id).
pub fn validPodName(name: []const u8) bool {
    if (name.len == 0 or name.len > 253) return false;
    for (name, 0..) |c, i| {
        switch (c) {
            'a'...'z', '0'...'9' => {},
            // A label must not start or end with '-': a hyphen next to
            // a dot (or the name boundary) puts one at a label edge.
            '-' => if (i == 0 or i == name.len - 1 or name[i - 1] == '.' or name[i + 1] == '.') return false,
            '.' => {
                if (i == 0 or i == name.len - 1) return false;
                if (name[i + 1] == '.') return false;
            },
            else => return false,
        }
    }
    return true;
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
        if (!validPodName(name)) return error.InvalidPodName;
        return std.fmt.allocPrint(self.allocator, "/api/v1/namespaces/{s}/pods/{s}", .{ self.namespace, name });
    }

    /// Creates the sandbox Pod. 201 → created; 409 → already exists
    /// (the caller decides whether that is an error or a reclaim).
    /// One Client is bound to one namespace: create, get, list and
    /// delete all address the same one, so a Pod this client created
    /// is always findable and cleanable by it.
    pub fn createPod(self: *Client, spec: PodSpec, deadline_ns: ?u64) !RoundtripResult {
        if (!validPodName(spec.name)) return error.InvalidPodName;
        const body = try podCreateJSON(self.allocator, spec);
        defer self.allocator.free(body);
        const path = try std.fmt.allocPrint(self.allocator, "/api/v1/namespaces/{s}/pods", .{self.namespace});
        defer self.allocator.free(path);
        return self.transport.roundtrip(self.allocator, "POST", path, body, deadline_ns);
    }

    pub fn getPod(self: *Client, name: []const u8, deadline_ns: ?u64) !RoundtripResult {
        const path = try self.podPath(name);
        defer self.allocator.free(path);
        return self.transport.roundtrip(self.allocator, "GET", path, null, deadline_ns);
    }

    pub fn deletePod(self: *Client, name: []const u8, deadline_ns: ?u64) !RoundtripResult {
        const path = try self.podPath(name);
        defer self.allocator.free(path);
        return self.transport.roundtrip(self.allocator, "DELETE", path, null, deadline_ns);
    }

    /// Lists the controller's Pods (the reconciliation inventory).
    /// Both labels podCreateJSON writes are required: app alone would
    /// also match foreign Pods carrying the app label.
    /// Lists the cluster's nodes (name + allocatable pods capacity) —
    /// the per-node scheduling inventory. Caller frees.
    pub fn listNodes(self: *Client, deadline_ns: ?u64) !RoundtripResult {
        return self.transport.roundtrip(self.allocator, "GET", "/api/v1/nodes", null, deadline_ns);
    }

    // ── Lease API (coordination.k8s.io/v1) — leader election ──────────

    fn leasePath(self: *Client, name: []const u8) ![]u8 {
        if (!validPodName(name)) return error.InvalidPodName;
        return std.fmt.allocPrint(self.allocator, "/apis/coordination.k8s.io/v1/namespaces/{s}/leases/{s}", .{ self.namespace, name });
    }

    fn leasesPath(self: *Client) ![]u8 {
        return std.fmt.allocPrint(self.allocator, "/apis/coordination.k8s.io/v1/namespaces/{s}/leases", .{self.namespace});
    }

    /// GETs a Lease by name (404 when it does not exist yet).
    pub fn getLease(self: *Client, name: []const u8, deadline_ns: ?u64) !RoundtripResult {
        const path = try self.leasePath(name);
        defer self.allocator.free(path);
        return self.transport.roundtrip(self.allocator, "GET", path, null, deadline_ns);
    }

    /// Creates a Lease (POST collection; 201 created, 409 exists).
    pub fn createLease(self: *Client, body: []const u8, deadline_ns: ?u64) !RoundtripResult {
        const path = try self.leasesPath();
        defer self.allocator.free(path);
        return self.transport.roundtrip(self.allocator, "POST", path, body, deadline_ns);
    }

    /// Replaces a Lease (PUT by name; 200 ok, 409 conflict when the
    /// resourceVersion moved — the election lost the race).
    pub fn updateLease(self: *Client, name: []const u8, body: []const u8, deadline_ns: ?u64) !RoundtripResult {
        const path = try self.leasePath(name);
        defer self.allocator.free(path);
        return self.transport.roundtrip(self.allocator, "PUT", path, body, deadline_ns);
    }

    pub fn listPods(self: *Client, deadline_ns: ?u64) !RoundtripResult {
        const path = try std.fmt.allocPrint(self.allocator, "/api/v1/namespaces/{s}/pods?labelSelector=app%3Dk8e-sandbox,k8e-sandbox%2Fmanaged%3Dtrue", .{self.namespace});
        defer self.allocator.free(path);
        return self.transport.roundtrip(self.allocator, "GET", path, null, deadline_ns);
    }
};

/// Length of the valid UTF-8 sequence starting at s[i] (i at a
/// multi-byte lead), or null when the bytes there are not valid
/// UTF-8: truncated, overlong, surrogate, or past U+10FFFF. JSON
/// parsers (std.json included) reject invalid bytes inside strings,
/// so producers must not copy them through raw.
pub fn utf8SeqLen(s: []const u8, i: usize) ?usize {
    const b0 = s[i];
    var len: usize = undefined;
    var cp: u32 = undefined;
    var min: u32 = undefined;
    if (b0 >= 0xC2 and b0 <= 0xDF) {
        len = 2;
        cp = b0 & 0x1F;
        min = 0x80;
    } else if (b0 >= 0xE0 and b0 <= 0xEF) {
        len = 3;
        cp = b0 & 0x0F;
        min = 0x800;
    } else if (b0 >= 0xF0 and b0 <= 0xF4) {
        len = 4;
        cp = b0 & 0x07;
        min = 0x10000;
    } else return null;
    if (i + len > s.len) return null;
    for (s[i + 1 .. i + len]) |b| {
        if (b < 0x80 or b > 0xBF) return null;
        cp = (cp << 6) | (b & 0x3F);
    }
    if (cp < min or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF)) return null;
    return len;
}

fn appendEscaped(out: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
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
                    i += 1;
                    continue;
                }
                if (c < 0x80) {
                    try out.append(allocator, c);
                    i += 1;
                    continue;
                }
                // Multi-byte: copy valid UTF-8 through; replace each
                // invalid byte with U+FFFD so the output stays valid
                // JSON for strict parsers.
                if (utf8SeqLen(s, i)) |len| {
                    try out.appendSlice(allocator, s[i .. i + len]);
                    i += len;
                } else {
                    try out.appendSlice(allocator, "\\ufffd");
                    i += 1;
                }
                continue;
            },
        }
        i += 1;
    }
}

/// JSON-escapes s into an owned string without the surrounding quotes:
/// the exec request body interpolates a caller's command, which may
/// carry quotes, backslashes or control characters that would otherwise
/// break the body (or inject extra JSON fields).
pub fn jsonEscape(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = try std.ArrayList(u8).initCapacity(allocator, s.len);
    errdefer out.deinit(allocator);
    try appendEscaped(&out, allocator, s);
    return out.toOwnedSlice(allocator);
}

// ── tests ─────────────────────────────────────────────────────────────────

const testing = std.testing;

// libc env control: the configFromEnv tests must not depend on the
// developer's shell environment.
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;
extern "c" fn unlink(path: [*:0]const u8) c_int;

/// Saves, unsets and restores one environment variable around a test.
const EnvVar = struct {
    name: [*:0]const u8,
    saved: [4096]u8 = undefined,
    saved_len: ?usize = null,

    fn save(self: *EnvVar) void {
        if (std.c.getenv(self.name)) |v| {
            const s = std.mem.sliceTo(v, 0);
            const n = @min(s.len, self.saved.len - 1);
            @memcpy(self.saved[0..n], s[0..n]);
            self.saved[n] = 0;
            self.saved_len = n;
        }
        _ = unsetenv(self.name);
    }

    fn restore(self: *EnvVar) void {
        if (self.saved_len) |n| {
            _ = setenv(self.name, self.saved[0..n :0].ptr, 1);
        } else {
            _ = unsetenv(self.name);
        }
    }
};

/// Per-process fixture path: two test processes sharing /tmp would
/// otherwise race on the same file name.
fn fixturePath(buffer: []u8, name: []const u8) ![:0]const u8 {
    return std.fmt.bufPrintSentinel(buffer, "/tmp/k8e-kube-test-{d}-{s}", .{ std.c.getpid(), name }, 0);
}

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
    // Write the sample to a per-process temp file (libc path — the repo
    // convention) and remove it again.
    var path_buf: [128]u8 = undefined;
    const path = try fixturePath(&path_buf, "kube.yaml");
    const f = std.c.fopen(path.ptr, "w") orelse return error.FileNotFound;
    _ = std.c.fwrite(SAMPLE_KUBECONFIG.ptr, 1, SAMPLE_KUBECONFIG.len, f);
    _ = std.c.fclose(f);
    defer _ = std.c.unlink(path.ptr);

    var cfg = try configFromKubeconfig(testing.allocator, path);
    defer cfg.deinit(testing.allocator);
    try testing.expectEqualStrings("https://127.0.0.1:6443", cfg.server);
    try testing.expectEqualStrings("sandbox-matrix", cfg.namespace);
    try testing.expectEqualStrings("sekrit-token", cfg.token.?);
    try testing.expectEqualStrings("hello-ca", cfg.ca_pem.?);
}

test "configFromEnv returns null without K8E_SANDBOX_KUBE_API" {
    // The developer's environment must not decide this test's outcome:
    // save, unset and restore the variable around the check.
    var api = EnvVar{ .name = "K8E_SANDBOX_KUBE_API" };
    var ca = EnvVar{ .name = "K8E_SANDBOX_KUBE_CA" };
    api.save();
    ca.save();
    defer api.restore();
    defer ca.restore();
    const cfg = try configFromEnv(testing.allocator);
    try testing.expect(cfg == null);
}

test "configFromEnv reads the operator's environment and frees the config" {
    var api = EnvVar{ .name = "K8E_SANDBOX_KUBE_API" };
    var ns = EnvVar{ .name = "K8E_SANDBOX_KUBE_NAMESPACE" };
    var tok = EnvVar{ .name = "K8E_SANDBOX_KUBE_TOKEN" };
    var ca = EnvVar{ .name = "K8E_SANDBOX_KUBE_CA" };
    api.save();
    ns.save();
    tok.save();
    ca.save();
    defer api.restore();
    defer ns.restore();
    defer tok.restore();
    defer ca.restore();
    _ = setenv("K8E_SANDBOX_KUBE_API", "https://127.0.0.1:6443", 1);
    _ = setenv("K8E_SANDBOX_KUBE_NAMESPACE", "env-ns", 1);
    _ = setenv("K8E_SANDBOX_KUBE_TOKEN", "env-token", 1);

    var cfg = (try configFromEnv(testing.allocator)).?;
    defer cfg.deinit(testing.allocator);
    try testing.expectEqualStrings("https://127.0.0.1:6443", cfg.server);
    try testing.expectEqualStrings("env-ns", cfg.namespace);
    try testing.expectEqualStrings("env-token", cfg.token.?);
}

test "configFromEnv reads a token file (the in-cluster SA mount)" {
    var api = EnvVar{ .name = "K8E_SANDBOX_KUBE_API" };
    var tok = EnvVar{ .name = "K8E_SANDBOX_KUBE_TOKEN" };
    var tokf = EnvVar{ .name = "K8E_SANDBOX_KUBE_TOKEN_FILE" };
    var ca = EnvVar{ .name = "K8E_SANDBOX_KUBE_CA" };
    api.save();
    tok.save();
    tokf.save();
    ca.save();
    defer api.restore();
    defer tok.restore();
    defer tokf.restore();
    defer ca.restore();
    _ = setenv("K8E_SANDBOX_KUBE_API", "https://kubernetes.default.svc", 1);
    _ = unsetenv("K8E_SANDBOX_KUBE_TOKEN");
    _ = unsetenv("K8E_SANDBOX_KUBE_CA");
    // A mounted token file: trailing newline like the real SA mount. The
    // fixture path is process-specific (fixturePath) and unlinked on exit,
    // so concurrent test processes cannot race on the same file.
    var path_buf: [64]u8 = undefined;
    const path = try fixturePath(&path_buf, "sa-token");
    const f = std.c.fopen(path.ptr, "w") orelse return error.FileNotFound;
    _ = std.c.fwrite("sa-token-value\n", 1, 15, f);
    _ = std.c.fclose(f);
    defer _ = unlink(path.ptr);
    _ = setenv("K8E_SANDBOX_KUBE_TOKEN_FILE", path, 1);

    var cfg = (try configFromEnv(testing.allocator)).?;
    defer cfg.deinit(testing.allocator);
    try testing.expectEqualStrings("sa-token-value", cfg.token.?);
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

    fn roundtripFn(ctx: *anyopaque, allocator: std.mem.Allocator, method: []const u8, path: []const u8, body: ?[]const u8, deadline_ns: ?u64) anyerror!RoundtripResult {
        _ = deadline_ns; // the fake answers instantly; deadline behaviour is HttpTransport's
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

test "parseCpuMillis parses Kubernetes CPU quantities" {
    try std.testing.expectEqual(@as(?u64, 8000), parseCpuMillis("8"));
    try std.testing.expectEqual(@as(?u64, 500), parseCpuMillis("500m"));
    try std.testing.expectEqual(@as(?u64, 1500), parseCpuMillis("1.5"));
    try std.testing.expectEqual(@as(?u64, 250), parseCpuMillis("0.25"));
    try std.testing.expectEqual(@as(?u64, 100), parseCpuMillis("100m"));
    try std.testing.expectEqual(@as(?u64, null), parseCpuMillis(""));
    try std.testing.expectEqual(@as(?u64, null), parseCpuMillis("abc"));
    try std.testing.expectEqual(@as(?u64, null), parseCpuMillis("1.2.3"));
    try std.testing.expectEqual(@as(?u64, null), parseCpuMillis("1m5"));
    // Sub-millicore precision is rejected rather than rounded.
    try std.testing.expectEqual(@as(?u64, null), parseCpuMillis("0.0005"));
}

test "parseMemoryBytes parses Kubernetes memory quantities" {
    try std.testing.expectEqual(@as(?u64, 512 * 1024 * 1024), parseMemoryBytes("512Mi"));
    try std.testing.expectEqual(@as(?u64, 16 * 1024 * 1024 * 1024), parseMemoryBytes("16Gi"));
    try std.testing.expectEqual(@as(?u64, 1024), parseMemoryBytes("1Ki"));
    try std.testing.expectEqual(@as(?u64, 1_000_000_000), parseMemoryBytes("1G"));
    try std.testing.expectEqual(@as(?u64, 1000000), parseMemoryBytes("1000000"));
    try std.testing.expectEqual(@as(?u64, null), parseMemoryBytes(""));
    try std.testing.expectEqual(@as(?u64, null), parseMemoryBytes("12Xi"));
    try std.testing.expectEqual(@as(?u64, null), parseMemoryBytes("Mi"));
}

test "parseNodeAllocatable parses per-node cpu and memory" {
    const body =
        \\{"items":[
        \\  {"metadata":{"name":"node-a"},"status":{"allocatable":{"cpu":"8","memory":"16Gi"}}},
        \\  {"metadata":{"name":"node-b"},"status":{"allocatable":{"cpu":"4","memory":"8Gi"}}},
        \\  {"metadata":{"name":"node-c"},"status":{}},
        \\  {"metadata":{"name":"node-d"},"status":{"allocatable":{"cpu":"bogus","memory":"4Gi"}}}
        \\]}
    ;
    const allocs = try parseNodeAllocatable(testing.allocator, body);
    defer {
        for (allocs) |a| testing.allocator.free(a.name);
        testing.allocator.free(allocs);
    }
    try std.testing.expectEqual(@as(usize, 4), allocs.len);
    try std.testing.expectEqualStrings("node-a", allocs[0].name);
    try std.testing.expectEqual(@as(u64, 8000), allocs[0].cpu_millis);
    try std.testing.expectEqual(@as(u64, 16 * 1024 * 1024 * 1024), allocs[0].memory_bytes);
    try std.testing.expectEqual(@as(u64, 4000), allocs[1].cpu_millis);
    // A node with no allocatable reports zeroes (callers treat zero as
    // unknown capacity, never unlimited).
    try std.testing.expectEqual(@as(u64, 0), allocs[2].cpu_millis);
    try std.testing.expectEqual(@as(u64, 0), allocs[2].memory_bytes);
    // An unparseable quantity is zero, not a crash.
    try std.testing.expectEqual(@as(u64, 0), allocs[3].cpu_millis);
    try std.testing.expectEqual(@as(u64, 4 * 1024 * 1024 * 1024), allocs[3].memory_bytes);

    try std.testing.expectError(error.NodeListFailed, parseNodeAllocatable(testing.allocator, "not json"));
}

test "podCreateJSON emits resource requests when configured" {
    const body = try podCreateJSON(testing.allocator, .{
        .name = "sb-000001",
        .image = "ghcr.io/xiaods/k8e-sandbox:latest",
        .cpu_request = "500m",
        .memory_request = "512Mi",
    });
    defer testing.allocator.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"resources\":{\"requests\":{\"cpu\":\"500m\",\"memory\":\"512Mi\"}}") != null);

    // Only CPU configured: memory omitted.
    const cpu_only = try podCreateJSON(testing.allocator, .{
        .name = "sb-000002",
        .image = "img",
        .cpu_request = "2",
    });
    defer testing.allocator.free(cpu_only);
    try std.testing.expect(std.mem.indexOf(u8, cpu_only, "\"resources\":{\"requests\":{\"cpu\":\"2\"}}") != null);

    // No requests: no resources block (the pre-oversubscription shape).
    const bare = try podCreateJSON(testing.allocator, .{ .name = "sb-000003", .image = "img" });
    defer testing.allocator.free(bare);
    try std.testing.expect(std.mem.indexOf(u8, bare, "\"resources\"") == null);
}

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
    // The sandbox never receives the namespace default ServiceAccount
    // credential (the sandboxmatrix no-mount control).
    try testing.expect(std.mem.indexOf(u8, body, "\"automountServiceAccountToken\":false") != null);
}

test "podCreateJSON injects the workbench token as the container env" {
    const body = try podCreateJSON(testing.allocator, .{
        .name = "sb-000001",
        .image = "ghcr.io/xiaods/k8e-sandbox:latest",
        .workbench_token = "{{SECRET_p0vteyjn}}",
    });
    defer testing.allocator.free(body);
    // The token rides the container env so sandboxd's /proc scan finds it
    // and forwards it to the supervised workbench (the cluster leg of the
    // runtime-injection path).
    try testing.expect(std.mem.indexOf(u8, body, "\"env\":[{\"name\":\"LOOPX_WORKBENCH_TOKEN\",\"value\":\"{{SECRET_p0vteyjn}}\"}]") != null);
    // Without a token no env is emitted — the pre-token Pod contract.
    const bare = try podCreateJSON(testing.allocator, .{
        .name = "sb-000001",
        .image = "ghcr.io/xiaods/k8e-sandbox:latest",
    });
    defer testing.allocator.free(bare);
    try testing.expect(std.mem.indexOf(u8, bare, "\"env\"") == null);
}

test "Client.createPod posts to the namespace path with the JSON body" {
    var fake = FakeTransport.init(testing.allocator);
    defer fake.deinit();
    try fake.canned("POST", "/api/v1/namespaces/sandbox-matrix/pods", 201, "{\"kind\":\"Pod\"}");

    const cfg: Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    var client = Client.init(testing.allocator, fake.transport(), cfg, "img");
    const res = try client.createPod(.{ .name = "sb-1", .image = "img" }, null);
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
    const res = try client.getPod("sb-1", null);
    defer testing.allocator.free(res.body);
    try testing.expectEqual(@as(u16, 200), res.status);
    const st = try parsePodStatus(testing.allocator, res.body);
    defer {
        testing.allocator.free(st.phase);
        testing.allocator.free(st.pod_ip);
        testing.allocator.free(st.deletion_timestamp);
    }
    try testing.expectEqualStrings("Running", st.phase);
    try testing.expectEqualStrings("10.42.0.5", st.pod_ip);

    const del = try client.deletePod("sb-1", null);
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
        testing.allocator.free(st.deletion_timestamp);
    }
    try testing.expectEqualStrings("Pending", st.phase);
    try testing.expectEqualStrings("", st.pod_ip);
}

test "parsePodStatus exposes the deletionTimestamp of a terminating Pod" {
    const st = try parsePodStatus(testing.allocator,
        \\{"metadata":{"deletionTimestamp":"2026-12-23T05:46:00Z"},"status":{"phase":"Running","podIP":"10.42.0.9"}}
    );
    defer {
        testing.allocator.free(st.phase);
        testing.allocator.free(st.pod_ip);
        testing.allocator.free(st.deletion_timestamp);
    }
    try testing.expectEqualStrings("Running", st.phase);
    try testing.expectEqualStrings("2026-12-23T05:46:00Z", st.deletion_timestamp);
}

test "validPodName accepts DNS-1123 subdomains and rejects path metacharacters" {
    try testing.expect(validPodName("sb-000001"));
    try testing.expect(validPodName("sb.actor-1.example"));
    try testing.expect(!validPodName(""));
    try testing.expect(!validPodName("SB-1")); // uppercase
    try testing.expect(!validPodName("-sb")); // leading '-'
    try testing.expect(!validPodName("sb-")); // trailing '-'
    try testing.expect(!validPodName(".sb")); // leading '.'
    try testing.expect(!validPodName("sb.")); // trailing '.'
    try testing.expect(!validPodName("sb..1")); // empty label
    try testing.expect(!validPodName("a.-b")); // label starts with '-'
    try testing.expect(!validPodName("a-.b")); // label ends with '-'
    try testing.expect(!validPodName("sb/1")); // path separator
    try testing.expect(!validPodName("sb?x")); // query
    try testing.expect(!validPodName("sb#x")); // fragment
    try testing.expect(!validPodName("..")); // traversal
}

test "Client rejects a Pod name that is not a DNS-1123 subdomain" {
    var fake = FakeTransport.init(testing.allocator);
    defer fake.deinit();
    const cfg: Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    var client = Client.init(testing.allocator, fake.transport(), cfg, "img");
    try testing.expectError(error.InvalidPodName, client.getPod("../secrets", null));
    try testing.expectError(error.InvalidPodName, client.deletePod("sb?x", null));
    try testing.expectError(error.InvalidPodName, client.createPod(.{ .name = "sb/1", .image = "img" }, null));
    // No request may reach the transport with an unvalidated name.
    try testing.expectEqual(@as(usize, 0), fake.calls.items.len);
}

test "listPods uses the managed label selector" {
    var fake = FakeTransport.init(testing.allocator);
    defer fake.deinit();
    try fake.canned("GET", "/api/v1/namespaces/sandbox-matrix/pods?labelSelector=app%3Dk8e-sandbox,k8e-sandbox%2Fmanaged%3Dtrue", 200, "{\"items\":[]}");

    const cfg: Config = .{ .server = "https://x", .namespace = "sandbox-matrix" };
    var client = Client.init(testing.allocator, fake.transport(), cfg, "img");
    const res = try client.listPods(null);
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
    var path_buf: [128]u8 = undefined;
    const path = try fixturePath(&path_buf, "ns.yaml");
    const f = std.c.fopen(path.ptr, "w") orelse return error.FileNotFound;
    _ = std.c.fwrite(ns_kubeconfig.ptr, 1, ns_kubeconfig.len, f);
    _ = std.c.fclose(f);
    defer _ = std.c.unlink(path.ptr);

    var cfg = try configFromKubeconfig(testing.allocator, path);
    defer cfg.deinit(testing.allocator);
    try testing.expectEqualStrings("gate-ns", cfg.namespace);
}

test "kubeconfig parser accepts equivalently indented (4-space) files" {
    // Same shape as SAMPLE_KUBECONFIG, but the sequence items are
    // indented and the nested maps use 4-space steps: relative-indent
    // tracking must reach the same fields.
    const indented =
        \\apiVersion: v1
        \\kind: Config
        \\clusters:
        \\  - cluster:
        \\      certificate-authority-data: aGVsbG8tY2E=
        \\      server: https://127.0.0.3:6443
        \\    name: gate3
        \\contexts:
        \\  - context:
        \\      cluster: gate3
        \\      user: gate3-admin
        \\    name: gate3-ctx
        \\current-context: gate3-ctx
        \\users:
        \\  - name: gate3-admin
        \\    user:
        \\      token: sekrit-token
    ;
    var flat = Flat.parse(testing.allocator, indented) catch return error.TestUnexpectedResult;
    defer flat.deinit();
    try testing.expectEqualStrings("gate3-ctx", flat.currentContext().?);
    try testing.expectEqualStrings("https://127.0.0.3:6443", flat.clusterServer("gate3").?);
    try testing.expectEqualStrings("aGVsbG8tY2E=", flat.clusterCA("gate3").?);
    try testing.expectEqualStrings("gate3", flat.contextCluster("gate3-ctx").?);
    try testing.expectEqualStrings("gate3-admin", flat.contextUser("gate3-ctx").?);
    try testing.expectEqualStrings("sekrit-token", flat.userToken("gate3-admin").?);
}

test "kubeconfig parser decodes quoted scalars" {
    const quoted =
        \\apiVersion: v1
        \\kind: Config
        \\clusters:
        \\- cluster:
        \\    server: https://127.0.0.1:6443
        \\  name: gate
        \\contexts:
        \\- context:
        \\    cluster: gate
        \\    user: gate-admin
        \\  name: gate-ctx
        \\current-context: "gate-ctx"
        \\users:
        \\- name: gate-admin
        \\  user:
        \\    token: 'sec''ret'
    ;
    var flat = Flat.parse(testing.allocator, quoted) catch return error.TestUnexpectedResult;
    defer flat.deinit();
    // Double quotes stripped; the doubled apostrophe decoded to one.
    try testing.expectEqualStrings("gate-ctx", flat.currentContext().?);
    try testing.expectEqualStrings("sec'ret", flat.userToken("gate-admin").?);
}

test "kubeconfig parser handles a bare-dash sequence entry" {
    // A "-" alone on its line (no key): the first key line that follows
    // sets the entry's column.
    const bare_dash =
        \\apiVersion: v1
        \\kind: Config
        \\clusters:
        \\-
        \\  cluster:
        \\    server: https://127.0.0.4:6443
        \\  name: gate4
        \\contexts:
        \\- context:
        \\    cluster: gate4
        \\  name: gate4-ctx
        \\current-context: gate4-ctx
    ;
    var flat = Flat.parse(testing.allocator, bare_dash) catch return error.TestUnexpectedResult;
    defer flat.deinit();
    try testing.expectEqualStrings("https://127.0.0.4:6443", flat.clusterServer("gate4").?);
    try testing.expectEqualStrings("gate4", flat.contextCluster("gate4-ctx").?);
}

test "kubeconfig parser: a bare dash closes the previous entry" {
    // Regression: the bare "-" line has no colon, and the parser used
    // to skip it before flushing — user a's token carried into user b.
    const two_users =
        \\users:
        \\-
        \\  name: a
        \\  user:
        \\    token: t-a
        \\-
        \\  name: b
        \\  user:
        \\    token: t-b
        \\-
        \\  name: c
        \\  user: {}
    ;
    var flat = Flat.parse(testing.allocator, two_users) catch return error.TestUnexpectedResult;
    defer flat.deinit();
    try testing.expectEqualStrings("t-a", flat.userToken("a").?);
    try testing.expectEqualStrings("t-b", flat.userToken("b").?);
    // c has no token field: nothing may leak in from b.
    try testing.expect(flat.userToken("c") == null);
}

test "jsonEscape replaces invalid UTF-8 bytes with U+FFFD" {
    const out = try jsonEscape(testing.allocator, "a\xffb");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("a\\ufffdb", out);
    // Valid multi-byte UTF-8 passes through unchanged.
    const ok = try jsonEscape(testing.allocator, "héllo");
    defer testing.allocator.free(ok);
    try testing.expectEqualStrings("héllo", ok);
}

test "configFromKubeconfig loads the certificate-authority file, data wins" {
    // A CA written next to the kubeconfig, referenced by a relative
    // certificate-authority entry.
    var kubeconfig_buf: [160]u8 = undefined;
    var ca_buf: [160]u8 = undefined;
    const kubeconfig_path = try fixturePath(&kubeconfig_buf, "cafile.yaml");
    const ca_path = try fixturePath(&ca_buf, "rel-ca.pem");

    const body = try std.fmt.allocPrint(testing.allocator,
        \\apiVersion: v1
        \\kind: Config
        \\clusters:
        \\- cluster:
        \\    certificate-authority: {s}
        \\    server: https://127.0.0.1:6443
        \\  name: gate
        \\contexts:
        \\- context:
        \\    cluster: gate
        \\  name: gate-ctx
        \\current-context: gate-ctx
    , .{std.mem.sliceTo(ca_path.ptr, 0)});
    defer testing.allocator.free(body);

    const f = std.c.fopen(kubeconfig_path.ptr, "w") orelse return error.FileNotFound;
    _ = std.c.fwrite(body.ptr, 1, body.len, f);
    _ = std.c.fclose(f);
    const cf = std.c.fopen(ca_path.ptr, "w") orelse return error.FileNotFound;
    _ = std.c.fwrite("hello-ca-file", 1, 13, cf);
    _ = std.c.fclose(cf);
    defer {
        _ = std.c.unlink(kubeconfig_path.ptr);
        _ = std.c.unlink(ca_path.ptr);
    }

    var cfg = try configFromKubeconfig(testing.allocator, kubeconfig_path);
    defer cfg.deinit(testing.allocator);
    // The relative CA path resolved against the kubeconfig's directory.
    try testing.expectEqualStrings("hello-ca-file", cfg.ca_pem.?);
}

test "configFromKubeconfig prefers certificate-authority-data over the file" {
    var kubeconfig_buf: [192]u8 = undefined;
    var ca_buf: [160]u8 = undefined;
    const kubeconfig_path = try fixturePath(&kubeconfig_buf, "cadata.yaml");
    const ca_path = try fixturePath(&ca_buf, "other-ca.pem");

    const body = try std.fmt.allocPrint(testing.allocator,
        \\clusters:
        \\- cluster:
        \\    certificate-authority-data: aGVsbG8tY2E=
        \\    certificate-authority: {s}
        \\    server: https://127.0.0.1:6443
        \\  name: gate
        \\contexts:
        \\- context:
        \\    cluster: gate
        \\  name: gate-ctx
        \\current-context: gate-ctx
    , .{std.mem.sliceTo(ca_path.ptr, 0)});
    defer testing.allocator.free(body);

    const f = std.c.fopen(kubeconfig_path.ptr, "w") orelse return error.FileNotFound;
    _ = std.c.fwrite(body.ptr, 1, body.len, f);
    _ = std.c.fclose(f);
    defer _ = std.c.unlink(kubeconfig_path.ptr);
    // The file also exists: embedded data must still win.
    const cf = std.c.fopen(ca_path.ptr, "w") orelse return error.FileNotFound;
    _ = std.c.fwrite("file-ca", 1, 7, cf);
    _ = std.c.fclose(cf);
    defer _ = std.c.unlink(ca_path.ptr);

    var cfg = try configFromKubeconfig(testing.allocator, kubeconfig_path);
    defer cfg.deinit(testing.allocator);
    try testing.expectEqualStrings("hello-ca", cfg.ca_pem.?);
}

test "HttpTransport refuses to carry a bearer token over plaintext" {
    var t = HttpTransport.init(testing.allocator, undefined, .{
        .server = "http://127.0.0.1:6443",
        .namespace = "sandbox-matrix",
        .token = "sekrit",
    });
    const res = t.transport().roundtrip(testing.allocator, "GET", "/api/v1/namespaces/sandbox-matrix/pods", null, null);
    try testing.expectError(error.TokenRequiresHttps, res);
}

test "HttpTransport rejects a request whose deadline already passed" {
    var t = HttpTransport.init(testing.allocator, undefined, .{
        .server = "https://127.0.0.1:6443",
        .namespace = "sandbox-matrix",
    });
    // A deadline of 0 is always in the past for a monotonic clock:
    // the propagated budget must stop the roundtrip before it starts.
    const res = t.transport().roundtrip(testing.allocator, "GET", "/api/v1/namespaces/sandbox-matrix/pods", null, 0);
    try testing.expectError(error.DeadlineExceeded, res);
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
