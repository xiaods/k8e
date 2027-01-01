//! Tests for the OCI Distribution (Docker Registry v2) pull client
//! (registry.zig — the image streaming MVP, roadmap Phase 1).
//!
//! The Transport seam carries a canned registry (the kube.zig
//! FakeTransport pattern): reference parsing, manifest parsing, and the
//! error contract are unit-testable without a socket. The end-to-end
//! pull (real tar, real tree) is covered in images_test.zig, which
//! drives stagePull through the same seam.

const std = @import("std");
const registry = @import("registry.zig");

const allocator = std.testing.allocator;

/// A canned registry: one manifest, a queue of layer blobs, and the
/// status codes to answer each request with. Records every URL it was
/// asked for.
const Fake = struct {
    manifest_status: u16 = 200,
    manifest_body: []const u8 = "",
    layer_status: u16 = 200,
    layers: []const []const u8 = &.{},
    /// Set non-null to make every fetch fail at the transport level
    /// (connection refused, DNS, timeout): the protocol layer must
    /// surface RegistryUnreachable, never the raw std error.
    fail_all: bool = false,
    /// Serve wrong bytes for the blob so the client's digest check fires.
    corrupt_layer: bool = false,
    urls: std.ArrayList([]u8) = undefined,
    accepts: std.ArrayList([]u8) = undefined,
    fetched_layers: usize = 0,

    fn init() Fake {
        return .{
            .urls = std.ArrayList([]u8).initCapacity(allocator, 0) catch unreachable,
            .accepts = std.ArrayList([]u8).initCapacity(allocator, 0) catch unreachable,
        };
    }

    fn deinit(self: *Fake) void {
        for (self.urls.items) |u| allocator.free(u);
        self.urls.deinit(allocator);
        for (self.accepts.items) |a| allocator.free(a);
        self.accepts.deinit(allocator);
    }

    fn fetch(ctx: ?*anyopaque, alloc: std.mem.Allocator, url: []const u8, accept: []const u8, deadline_ns: ?u64) anyerror!registry.Roundtrip {
        const self: *Fake = @ptrCast(@alignCast(ctx.?));
        _ = deadline_ns;
        const duped = try alloc.dupe(u8, url);
        try self.urls.append(alloc, duped);
        const acc = try alloc.dupe(u8, accept);
        try self.accepts.append(alloc, acc);
        if (self.fail_all) {
            return error.ConnectionRefused;
        }
        if (std.mem.indexOf(u8, url, "/manifests/") != null) {
            return .{
                .status = self.manifest_status,
                .body = try alloc.dupe(u8, self.manifest_body),
            };
        }
        if (std.mem.indexOf(u8, url, "/blobs/") != null) {
            if (self.layer_status != 200) {
                return .{ .status = self.layer_status, .body = try alloc.dupe(u8, "") };
            }
            const i = self.fetched_layers;
            self.fetched_layers += 1;
            if (i >= self.layers.len) {
                // A manifest promising more layers than the fixture
                // canned: a registry-side inconsistency, answered 404.
                return .{ .status = 404, .body = try alloc.dupe(u8, "") };
            }
            // A content-addressed registry only serves a blob at its
            // real digest; a wrong digest answers 404.
            const expected_digest = registry.sha256Digest(self.layers[i]);
            if (std.mem.indexOf(u8, url, &expected_digest) == null) {
                return .{ .status = 404, .body = try alloc.dupe(u8, "") };
            }
            const body = if (self.corrupt_layer) "tampered" else self.layers[i];
            return .{ .status = 200, .body = try alloc.dupe(u8, body) };
        }
        return .{ .status = 404, .body = try alloc.dupe(u8, "") };
    }

    fn transport(self: *Fake) registry.Transport {
        return .{ .ctx = self, .fetchFn = fetch };
    }
};

/// A schema-2 manifest document for the given layer digests.
fn manifestJson(digests: []const []const u8) ![]u8 {
    var out = try std.ArrayList(u8).initCapacity(allocator, 256);
    defer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"schemaVersion\":2,\"config\":{\"mediaType\":\"application/vnd.docker.container.image.v1+json\",\"digest\":\"sha256:config\",\"size\":8},\"layers\":[");
    for (digests, 0..) |digest, i| {
        if (i > 0) try out.append(allocator, ',');
        try out.appendSlice(allocator, "{\"mediaType\":\"application/vnd.docker.image.rootfs.diff.tar.gzip\",\"digest\":\"");
        try out.appendSlice(allocator, digest);
        try out.appendSlice(allocator, "\",\"size\":1024}");
    }
    try out.appendSlice(allocator, "]}");
    return out.toOwnedSlice(allocator);
}

test "parseReference: scheme defaults, tag default, digest pin" {
    const r1 = try registry.parseReference("localhost:5000/sandbox/base:latest");
    try std.testing.expectEqualStrings("http", r1.scheme);
    try std.testing.expectEqualStrings("localhost:5000", r1.host);
    try std.testing.expectEqualStrings("sandbox/base", r1.repository);
    try std.testing.expectEqualStrings("latest", r1.tag_or_digest);

    // No port, no scheme, non-loopback host -> https.
    const r2 = try registry.parseReference("registry.example.com/proj/img");
    try std.testing.expectEqualStrings("https", r2.scheme);
    try std.testing.expectEqualStrings("proj/img", r2.repository);
    // No tag -> "latest" (the registry default).
    try std.testing.expectEqualStrings("latest", r2.tag_or_digest);

    // An explicit scheme wins over the loopback default.
    const r3 = try registry.parseReference("https://127.0.0.1:5000/a/b:c");
    try std.testing.expectEqualStrings("https", r3.scheme);

    // A digest pins the manifest by content.
    const r4 = try registry.parseReference("localhost:5000/a/b@sha256:abcdef");
    try std.testing.expectEqualStrings("sha256:abcdef", r4.tag_or_digest);
}

test "parseReference rejects unparseable references" {
    for ([_][]const u8{
        "", // empty
        "localhost", // no repository
        "localhost/", // empty repository
        "localhost:5000", // no repository
        "localhost:5000/repo:", // empty tag
        "localhost:5000/repo@notasha", // not a sha digest
        "ftp://localhost:5000/repo:tag", // unsupported scheme
    }) |bad| {
        try std.testing.expectError(error.InvalidReference, registry.parseReference(bad));
    }
}

test "urls: manifest and blob paths" {
    const r = try registry.parseReference("localhost:5000/sandbox/base:1.0");
    const m = try registry.manifestUrl(allocator, r);
    defer allocator.free(m);
    try std.testing.expectEqualStrings("http://localhost:5000/v2/sandbox/base/manifests/1.0", m);
    const b = try registry.blobUrl(allocator, r, "sha256:abc");
    defer allocator.free(b);
    try std.testing.expectEqualStrings("http://localhost:5000/v2/sandbox/base/blobs/sha256:abc", b);
}

test "fetchManifest parses a schema-2 manifest in stack order" {
    var fake = Fake.init();
    defer fake.deinit();
    const d1 = registry.sha256Digest("blob-one");
    const d2 = registry.sha256Digest("blob-two");
    const body = try manifestJson(&.{ &d1, &d2 });
    defer allocator.free(body);
    fake.manifest_body = body;

    const r = try registry.parseReference("localhost:5000/a/b:1");
    var m = try registry.fetchManifest(allocator, fake.transport(), r, null);
    defer m.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), m.layers.len);
    try std.testing.expectEqualStrings(&d1, m.layers[0].digest);
    try std.testing.expectEqualStrings(&d2, m.layers[1].digest);

    // The manifest request carries the schema-2 Accept.
    try std.testing.expectEqual(@as(usize, 1), fake.urls.items.len);
    try std.testing.expect(std.mem.indexOf(u8, fake.urls.items[0], "/manifests/1") != null);
    try std.testing.expectEqualStrings(registry.manifest_media_v2, fake.accepts.items[0]);
}

test "fetchManifest: non-200 is ManifestFailed, transport error is RegistryUnreachable" {
    const r = try registry.parseReference("localhost:5000/a/b:1");

    var fake_404 = Fake.init();
    defer fake_404.deinit();
    fake_404.manifest_status = 404;
    fake_404.manifest_body = "{}";
    try std.testing.expectError(error.ManifestFailed, registry.fetchManifest(allocator, fake_404.transport(), r, null));

    var fake_down = Fake.init();
    defer fake_down.deinit();
    fake_down.fail_all = true;
    try std.testing.expectError(error.RegistryUnreachable, registry.fetchManifest(allocator, fake_down.transport(), r, null));
}

test "fetchManifest: malformed, v1, empty, and wrong-media manifests are hard failures" {
    const r = try registry.parseReference("localhost:5000/a/b:1");

    // Garbage.
    var fake_bad = Fake.init();
    defer fake_bad.deinit();
    fake_bad.manifest_body = "not json";
    try std.testing.expectError(error.ManifestMalformed, registry.fetchManifest(allocator, fake_bad.transport(), r, null));

    // A v1 manifest (fsLayers, no schema-2 layers).
    var fake_v1 = Fake.init();
    defer fake_v1.deinit();
    fake_v1.manifest_body = "{\"schemaVersion\":1,\"fsLayers\":[]}";
    try std.testing.expectError(error.ManifestMalformed, registry.fetchManifest(allocator, fake_v1.transport(), r, null));

    // An OCI image index: layers absent.
    var fake_idx = Fake.init();
    defer fake_idx.deinit();
    fake_idx.manifest_body = "{\"schemaVersion\":2,\"manifests\":[{\"digest\":\"sha256:x\"}]}";
    try std.testing.expectError(error.ManifestMalformed, registry.fetchManifest(allocator, fake_idx.transport(), r, null));

    // A schema-2 manifest whose layer is not a gzip diff (a foreign
    // URL layer, for instance) must fail, not be skipped: the
    // reconstructed rootfs would silently miss it.
    var fake_foreign = Fake.init();
    defer fake_foreign.deinit();
    fake_foreign.manifest_body = "{\"schemaVersion\":2,\"layers\":[{\"mediaType\":\"application/vnd.docker.image.rootfs.foreign.diff.tar.gzip\",\"digest\":\"sha256:x\",\"size\":1}]}";
    try std.testing.expectError(error.LayerMediaType, registry.fetchManifest(allocator, fake_foreign.transport(), r, null));

    // An OCI image-layer media type IS accepted (same payload).
    var fake_oci = Fake.init();
    defer fake_oci.deinit();
    fake_oci.manifest_body = "{\"schemaVersion\":2,\"layers\":[{\"mediaType\":\"application/vnd.oci.image.layer.v1.tar+gzip\",\"digest\":\"sha256:x\",\"size\":1}]}";
    var m_oci = try registry.fetchManifest(allocator, fake_oci.transport(), r, null);
    defer m_oci.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), m_oci.layers.len);

    // A layer whose declared size exceeds the in-memory cap.
    var fake_huge = Fake.init();
    defer fake_huge.deinit();
    fake_huge.manifest_body = "{\"schemaVersion\":2,\"layers\":[{\"mediaType\":\"application/vnd.docker.image.rootfs.diff.tar.gzip\",\"digest\":\"sha256:x\",\"size\":99999999999}]}";
    try std.testing.expectError(error.LayerTooBig, registry.fetchManifest(allocator, fake_huge.transport(), r, null));
}

test "fetchBlob serves layers in manifest order" {
    var fake = Fake.init();
    defer fake.deinit();
    fake.layers = &.{ "blob-one", "blob-two" };
    const r = try registry.parseReference("localhost:5000/a/b:1");
    const d1 = registry.sha256Digest("blob-one");
    const d2 = registry.sha256Digest("blob-two");
    const first = try registry.fetchBlob(allocator, fake.transport(), r, &d1, null);
    defer allocator.free(first);
    try std.testing.expectEqualStrings("blob-one", first);
    const second = try registry.fetchBlob(allocator, fake.transport(), r, &d2, null);
    defer allocator.free(second);
    try std.testing.expectEqualStrings("blob-two", second);
    try std.testing.expect(std.mem.indexOf(u8, fake.urls.items[0], &d1) != null);

    // A non-200 is LayerFailed.
    fake.layer_status = 500;
    try std.testing.expectError(error.LayerFailed, registry.fetchBlob(allocator, fake.transport(), r, &d1, null));

    // A transport-level failure is RegistryUnreachable.
    fake.fail_all = true;
    try std.testing.expectError(error.RegistryUnreachable, registry.fetchBlob(allocator, fake.transport(), r, &d1, null));
}

test "loopback scheme inference accepts real loopbacks, rejects lookalikes" {
    const http1 = try registry.parseReference("127.0.0.1:5000/a/b:1");
    try std.testing.expectEqualStrings("http", http1.scheme);
    const http2 = try registry.parseReference("[::1]:5000/a/b:1");
    try std.testing.expectEqualStrings("http", http2.scheme);
    const http3 = try registry.parseReference("127.255.0.1:5000/a/b:1");
    try std.testing.expectEqualStrings("http", http3.scheme);
    // A DNS name beginning with "127." is NOT loopback — no plaintext
    // http with a name an attacker can control.
    const https_evil = try registry.parseReference("127.evil.com:5000/a/b:1");
    try std.testing.expectEqualStrings("https", https_evil.scheme);
    const https_lan = try registry.parseReference("192.168.1.10:5000/a/b:1");
    try std.testing.expectEqualStrings("https", https_lan.scheme);
}

test "digest pin and layer blobs are verified against sha256" {
    const r = try registry.parseReference("localhost:5000/a/b:1");

    // A manifest pinned by digest must match the bytes returned.
    var fake_pin = Fake.init();
    defer fake_pin.deinit();
    const d_good = registry.sha256Digest("{\"schemaVersion\":2,\"layers\":[{\"mediaType\":\"application/vnd.docker.image.rootfs.diff.tar.gzip\",\"digest\":\"sha256:abc\",\"size\":1}]}");
    fake_pin.manifest_body = "{\"schemaVersion\":2,\"layers\":[{\"mediaType\":\"application/vnd.docker.image.rootfs.diff.tar.gzip\",\"digest\":\"sha256:abc\",\"size\":1}]}";
    const pinned = try std.fmt.allocPrint(allocator, "localhost:5000/a/b@{s}", .{d_good});
    defer allocator.free(pinned);
    const rr = try registry.parseReference(pinned);
    var m = try registry.fetchManifest(allocator, fake_pin.transport(), rr, null);
    defer m.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), m.layers.len);

    const wrong_pin = "localhost:5000/a/b@sha256:0000000000000000000000000000000000000000000000000000000000000000";
    const rr_bad = try registry.parseReference(wrong_pin);
    try std.testing.expectError(error.DigestMismatch, registry.fetchManifest(allocator, fake_pin.transport(), rr_bad, null));

    // A tampered layer blob fails verification.
    var fake_corrupt = Fake.init();
    defer fake_corrupt.deinit();
    fake_corrupt.layers = &.{"blob-one"};
    fake_corrupt.corrupt_layer = true;
    const d1 = registry.sha256Digest("blob-one");
    try std.testing.expectError(error.DigestMismatch, registry.fetchBlob(allocator, fake_corrupt.transport(), r, &d1, null));
}
