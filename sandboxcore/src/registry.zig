//! Minimal OCI Distribution (Docker Registry HTTP API v2) pull client
//! — the image streaming MVP (roadmap Phase 1: "Image streaming MVP
//! (local registry support)", pillar 4).
//!
//! The MVP speaks the registry protocol, not the wire: a pull fetches
//! the schema-2 manifest, then each layer blob whole, and the Stager
//! unpacks it into the staged rootfs (`tar` reads gzip natively).
//! Layers are held in memory under a size cap — an operator-initiated
//! pull is rare (the warm pool reuses one staged rootfs), and
//! block-level streaming (Nydus/DFS, chunked fetch) is the pillar's
//! Phase 2 shape. Likewise only single-arch schema-2 manifests are
//! supported: an OCI image index (or a v1 manifest) fails
//! ManifestMalformed, and the operator pins the arch by choosing the
//! reference. HTTPS uses std's client with the system CA bundle; the
//! loopback default is plaintext http, matching how a local registry is
//! normally run (kube.zig's client-cert limitation does not apply: the
//! pull path needs no client identity, and a bearer token can be added
//! on the Transport when a registry requires one).
//!
//! Transport seam (the kube.zig pattern): one function pointer, one
//! canned response in tests — no socket is opened by the unit suite.

const std = @import("std");

pub const Error = error{
    /// The reference is not a parseable host[:port]/repo[:tag|@digest].
    InvalidReference,
    /// The registry could not be reached at all (connection refused,
    /// DNS, TLS, timeout).
    RegistryUnreachable,
    /// The manifest request answered a non-200 (404 = unknown
    /// repository or tag).
    ManifestFailed,
    /// The manifest is not a parseable schema-2 document (v1 JSON, an
    /// OCI index, a layer list with no layers).
    ManifestMalformed,
    /// A layer blob's media type is not a tar+gzip diff the Stager can
    /// unpack.
    LayerMediaType,
    /// A layer blob request answered a non-200.
    LayerFailed,
    /// A layer's declared size exceeds the MVP's in-memory cap.
    LayerTooBig,
    /// A manifest or layer blob did not match its sha256: digest
    /// (corrupt or tampered registry content).
    DigestMismatch,
    OutOfMemory,
};

/// The manifest media types the pull requests and the Stager unpacks:
/// the Docker schema-2 manifest and the gzip diff layer media types
/// (the OCI layer twin carries the same payload under a different
/// name).
pub const manifest_media_v2 = "application/vnd.docker.distribution.manifest.v2+json";
pub const diff_media_docker = "application/vnd.docker.image.rootfs.diff.tar.gzip";
pub const diff_media_oci = "application/vnd.oci.image.layer.v1.tar+gzip";

/// A layer blob is held in memory for the unpack; the cap is the MVP's
/// documented ceiling (2 GiB covers the ~1.4 GB sandbox image with
/// headroom). Streaming is Phase 2.
pub const max_blob_bytes: u64 = 2 * 1024 * 1024 * 1024;

/// One registry roundtrip: the status line and the whole body. `body`
/// is owned by the caller (freed with the request allocator).
pub const Roundtrip = struct {
    status: u16,
    body: []u8,
};

/// The fetch seam: `url` is absolute (scheme included), `accept` the
/// Accept header value. `deadline_ns` is a monotonic deadline or null;
/// implementations should reject a result that arrives past it rather
/// than consume it (the kube.zig convention).
pub const Transport = struct {
    ctx: ?*anyopaque,
    fetchFn: *const fn (ctx: ?*anyopaque, allocator: std.mem.Allocator, url: []const u8, accept: []const u8, deadline_ns: ?u64) anyerror!Roundtrip,

    pub fn fetch(self: Transport, allocator: std.mem.Allocator, url: []const u8, accept: []const u8, deadline_ns: ?u64) anyerror!Roundtrip {
        return self.fetchFn(self.ctx, allocator, url, accept, deadline_ns);
    }
};

/// A registry reference: scheme + host[:port], repository, and the
/// tag-or-digest the manifest URL carries (`digest` is a digest string
/// like "sha256:..." — the URL form is the same as a tag's). Every
/// field borrows the input string: free the input, lose the reference.
pub const Reference = struct {
    scheme: []const u8,
    host: []const u8,
    repository: []const u8,
    tag_or_digest: []const u8,
};

/// Parses "[http://|https://]host[:port]/repository[:tag|@digest]".
/// Without a scheme the default is plaintext http for loopback hosts
/// (localhost, 127.0.0.1, [::1] — how a local registry is normally
/// run) and https for everything else. A repository without a tag
/// defaults to "latest" (the registry default); a digest reference is
/// "@sha256:<hex>" and pins the manifest by content.
pub fn parseReference(s: []const u8) Error!Reference {
    if (s.len == 0) return error.InvalidReference;

    var rest: []const u8 = s;
    var scheme: []const u8 = undefined;
    if (std.mem.indexOf(u8, s, "://")) |proto_end| {
        // An explicit scheme must be one the pull speaks — anything
        // else is a bad reference, not a host named "ftp:".
        const proto = s[0..proto_end];
        if (std.mem.eql(u8, proto, "https")) {
            scheme = "https";
        } else if (std.mem.eql(u8, proto, "http")) {
            scheme = "http";
        } else {
            return error.InvalidReference;
        }
        rest = s[proto_end + 3 ..];
    } else {
        // No scheme: the loopback default is plaintext http (a local
        // registry is the MVP's target), anything else https.
        const host_end = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
        const host = rest[0..host_end];
        scheme = if (isLoopbackHost(host)) "http" else "https";
    }

    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return error.InvalidReference;
    const host = rest[0..slash];
    var tail = rest[slash + 1 ..];
    if (host.len == 0 or tail.len == 0) return error.InvalidReference;

    // A digest pin splits at '@' (the repository cannot contain '@').
    var repo: []const u8 = undefined;
    var tag: []const u8 = undefined;
    if (std.mem.lastIndexOfScalar(u8, tail, '@')) |at| {
        repo = tail[0..at];
        tag = tail[at + 1 ..];
        if (!std.mem.startsWith(u8, tag, "sha256:")) return error.InvalidReference;
    } else if (std.mem.lastIndexOfScalar(u8, tail, ':')) |colon| {
        // Only the last path component may carry a tag (repositories
        // themselves contain no ':').
        const last_slash = std.mem.lastIndexOfScalar(u8, tail, '/');
        if (last_slash != null and colon < last_slash.?) return error.InvalidReference;
        repo = tail[0..colon];
        tag = tail[colon + 1 ..];
    } else {
        repo = tail;
        tag = "latest";
    }
    if (repo.len == 0 or tag.len == 0) return error.InvalidReference;
    return .{ .scheme = scheme, .host = host, .repository = repo, .tag_or_digest = tag };
}

fn isLoopbackHost(host: []const u8) bool {
    // Strip an optional port (IPv6 bracketed hosts keep theirs).
    const bare = if (std.mem.startsWith(u8, host, "[")) blk: {
        const close = std.mem.indexOfScalar(u8, host, ']') orelse return false;
        break :blk host[0 .. close + 1];
    } else if (std.mem.lastIndexOfScalar(u8, host, ':')) |colon| host[0..colon] else host;
    if (std.mem.eql(u8, bare, "localhost") or std.mem.eql(u8, bare, "[::1]")) return true;
    // Only a numeric dotted quad in 127.0.0.0/8 — never "127.evil.com",
    // which would otherwise be spoken to in plaintext http.
    if (!std.mem.startsWith(u8, bare, "127.")) return false;
    var parts: usize = 1;
    var rest = bare["127.".len..];
    for (0..3) |_| {
        const dot = std.mem.indexOfScalar(u8, rest, '.');
        const s = if (dot) |d| rest[0..d] else rest;
        if (s.len == 0 or s.len > 3) return false;
        var val: u16 = 0;
        for (s) |c| {
            if (c < '0' or c > '9') return false;
            val = val * 10 + (c - '0');
        }
        if (val > 255) return false;
        parts += 1;
        rest = if (dot) |d| rest[d + 1 ..] else "";
    }
    return parts == 4 and rest.len == 0;
}

/// Absolute manifest URL: /v2/<repository>/manifests/<tag-or-digest>.
pub fn manifestUrl(allocator: std.mem.Allocator, r: Reference) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}://{s}/v2/{s}/manifests/{s}", .{ r.scheme, r.host, r.repository, r.tag_or_digest });
}

/// Absolute blob URL: /v2/<repository>/blobs/<digest>.
pub fn blobUrl(allocator: std.mem.Allocator, r: Reference, digest: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}://{s}/v2/{s}/blobs/{s}", .{ r.scheme, r.host, r.repository, digest });
}

pub const Layer = struct {
    mediaType: []const u8 = "",
    digest: []const u8 = "",
    size: u64 = 0,
};

/// The manifest the pull uses: its layers, in stack order — the order
/// the Stager must apply them (a whiteout in layer N deletes whatever
/// layers < N built). Everything is allocator-owned: std.json points
/// parsed strings into the transport buffer, so fetchManifest copies
/// before that buffer is freed.
pub const Manifest = struct {
    layers: []Layer,

    pub fn deinit(self: Manifest, allocator: std.mem.Allocator) void {
        for (self.layers) |l| {
            allocator.free(l.mediaType);
            allocator.free(l.digest);
        }
        allocator.free(self.layers);
    }
};

/// GETs the manifest with the schema-2 Accept and parses it. Non-200
/// is ManifestFailed; a document that is not schema-2, or carries a
/// layer the Stager cannot unpack, is a hard failure rather than a
/// best-effort pull — staging a half-reconstructed rootfs must never
/// succeed silently.
pub fn fetchManifest(allocator: std.mem.Allocator, t: Transport, r: Reference, deadline_ns: ?u64) Error!Manifest {
    const url = try manifestUrl(allocator, r);
    defer allocator.free(url);

    const rt = t.fetch(allocator, url, manifest_media_v2, deadline_ns) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.RegistryUnreachable,
    };
    if (rt.status != 200) {
        allocator.free(rt.body);
        return error.ManifestFailed;
    }
    // The parsed document's strings point into the transport buffer,
    // so the copy happens before the buffer is freed (the Layer list
    // above is the owned form). The free is in this outer scope so it
    // outlives the digest check below (a defer inside that if-block
    // would release the body before parsing).
    defer allocator.free(rt.body);
    // A digest-pinned reference must actually match the bytes the
    // registry returned; otherwise "@sha256:..." would not pin anything.
    if (std.mem.startsWith(u8, r.tag_or_digest, "sha256:")) {
        if (!verifySha256Hex(rt.body, r.tag_or_digest)) return error.DigestMismatch;
    }

    const Doc = struct {
        schemaVersion: u16 = 0,
        layers: []const Layer = &.{},
    };
    var parsed = std.json.parseFromSlice(Doc, allocator, rt.body, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ManifestMalformed,
    };
    errdefer parsed.deinit();
    if (parsed.value.schemaVersion != 2) return error.ManifestMalformed;
    if (parsed.value.layers.len == 0) return error.ManifestMalformed;
    for (parsed.value.layers) |layer| {
        if (layer.digest.len == 0) return error.ManifestMalformed;
        // Only sha256 layer digests are verifiable in this MVP; an
        // OCI index or a sha512-only manifest is rejected rather than
        // staged unverified.
        if (!std.mem.startsWith(u8, layer.digest, "sha256:")) return error.ManifestMalformed;
        if (layer.size > max_blob_bytes) return error.LayerTooBig;
        if (!std.mem.eql(u8, layer.mediaType, diff_media_docker) and
            !std.mem.eql(u8, layer.mediaType, diff_media_oci))
        {
            return error.LayerMediaType;
        }
    }

    // Owned copy: the slice and each layer's strings.
    const layers = try allocator.alloc(Layer, parsed.value.layers.len);
    errdefer allocator.free(layers);
    var filled: usize = 0;
    errdefer {
        for (layers[0..filled]) |l| {
            allocator.free(l.mediaType);
            allocator.free(l.digest);
        }
    }
    for (parsed.value.layers) |src| {
        layers[filled] = .{
            .mediaType = try allocator.dupe(u8, src.mediaType),
            .digest = try allocator.dupe(u8, src.digest),
            .size = src.size,
        };
        filled += 1;
    }
    parsed.deinit();
    return .{ .layers = layers };
}

/// GETs one layer blob (the digest comes from the manifest). The
/// buffer is owned by the caller; the manifest's declared size is the
/// pre-fetch cap (the actual body is whatever the registry sends).
pub fn fetchBlob(allocator: std.mem.Allocator, t: Transport, r: Reference, digest: []const u8, deadline_ns: ?u64) Error![]u8 {
    const url = try blobUrl(allocator, r, digest);
    defer allocator.free(url);

    const rt = t.fetch(allocator, url, "application/octet-stream", deadline_ns) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.RegistryUnreachable,
    };
    errdefer allocator.free(rt.body);
    if (rt.status != 200) return error.LayerFailed;
    if (rt.body.len > max_blob_bytes) return error.LayerTooBig;
    if (!verifySha256Hex(rt.body, digest)) return error.DigestMismatch;
    return rt.body;
}

/// "sha256:<64 lowercase hex>" of `data` (the OCI digest form).
/// Exposed for tests that build canonical manifest fixtures.
pub fn sha256Digest(data: []const u8) [71]u8 {
    var raw: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &raw, .{});
    var out: [71]u8 = undefined;
    @memcpy(out[0..7], "sha256:");
    @memset(out[7..], '0');
    const hex_chars = "0123456789abcdef";
    for (raw, 0..) |b, i| {
        out[7 + 2 * i] = hex_chars[b >> 4];
        out[7 + 2 * i + 1] = hex_chars[b & 0x0f];
    }
    return out;
}

/// Constant-shape sha256 check of `data` against "sha256:<64 hex>".
/// The hex is case-insensitive (registries emit lowercase).
fn verifySha256Hex(data: []const u8, digest: []const u8) bool {
    if (!std.mem.startsWith(u8, digest, "sha256:")) return false;
    const hex = digest["sha256:".len..];
    if (hex.len != 64) return false;
    var actual: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &actual, .{});
    var expected: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    for (0..expected.len) |i| {
        const hi = hexValue(hex[2 * i]) orelse return false;
        const lo = hexValue(hex[2 * i + 1]) orelse return false;
        expected[i] = (hi << 4) | lo;
    }
    return std.mem.eql(u8, &actual, &expected);
}

fn hexValue(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

/// Production transport: std.http.Client GET with an Accept header.
/// Mirrors kube.zig's HttpTransport (same pinned-std shapes, threaded
/// IO, chunked body read); no bearer token and no custom CA — the
/// MVP's local registry is plain http or a CA-signed https host.
pub const HttpTransport = struct {
    /// The service's threaded IO — borrowed, not owned (no fresh
    /// Threaded per request).
    io: std.Io,

    pub fn init(io: std.Io) HttpTransport {
        return .{ .io = io };
    }

    fn fetchFn(ctx: ?*anyopaque, allocator: std.mem.Allocator, url: []const u8, accept: []const u8, deadline_ns: ?u64) anyerror!Roundtrip {
        const self: *HttpTransport = @ptrCast(@alignCast(ctx.?));
        try checkDeadline(deadline_ns);
        const uri = try std.Uri.parse(url);

        var client = std.http.Client{ .allocator = allocator, .io = self.io };
        defer client.deinit();

        var headers: [1]std.http.Header = .{.{ .name = "accept", .value = accept }};
        var req = try client.request(.GET, uri, .{
            .extra_headers = headers[0..],
        });
        defer req.deinit();

        try checkDeadline(deadline_ns);
        try req.sendBodiless();

        var redirect_buf: [2048]u8 = undefined;
        var resp = try req.receiveHead(&redirect_buf);
        try checkDeadline(deadline_ns);
        var transfer_buf: [16384]u8 = undefined;
        const reader = resp.reader(&transfer_buf);
        var out = try std.ArrayList(u8).initCapacity(allocator, 4096);
        errdefer out.deinit(allocator);
        var chunk: [16384]u8 = undefined;
        while (true) {
            try checkDeadline(deadline_ns);
            const n = try reader.readSliceShort(&chunk);
            if (n == 0) break;
            try out.appendSlice(allocator, chunk[0..n]);
        }
        return .{ .status = @intFromEnum(resp.head.status), .body = try out.toOwnedSlice(allocator) };
    }

    pub fn transport(self: *HttpTransport) Transport {
        return .{ .ctx = self, .fetchFn = fetchFn };
    }
};

fn checkDeadline(deadline_ns: ?u64) !void {
    if (deadline_ns) |dl| {
        if (monotonicNowNs() > dl) return error.DeadlineExceeded;
    }
}

pub fn monotonicNowNs() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}
