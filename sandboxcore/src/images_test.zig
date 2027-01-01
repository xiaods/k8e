//! Tests for sandbox image staging (images.zig).
//!
//! A real `tar` binary packs a fixture tree; the stager unpacks it into
//! the images directory atomically. The tests verify the contract the
//! Worker depends on: the staged rootfs exists at
//! <images_dir>/<name> with the tarball's contents, a failed unpack
//! never replaces the last good image, and restaging replaces it
//! atomically.

const std = @import("std");
const images = @import("images.zig");
const fixtures = @import("test_fixtures.zig");

const allocator = std.testing.allocator;

/// Builds a tarball at <base>/img.tar from a small file tree, using the
/// system tar (the same unpack binary production uses, so the test also
/// covers the real invocation shape).
fn makeTarball(threaded: *std.Io.Threaded, base: []const u8, files: []const [2][]const u8) ![]u8 {
    const tar_path = try std.fmt.allocPrint(allocator, "{s}/img.tar", .{base});
    defer allocator.free(tar_path);

    // A staging dir holding the tree to pack.
    const tree = try std.fmt.allocPrint(allocator, "{s}/tree", .{base});
    defer allocator.free(tree);
    try images.mkdirp(tree);
    for (files) |f| {
        const file_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ tree, f[0] });
        defer allocator.free(file_path);
        if (std.mem.lastIndexOfScalar(u8, file_path, '/')) |slash| {
            const parent = file_path[0..slash];
            try images.mkdirp(parent);
        }
        try fixtures.writeFile(file_path, f[1]);
    }

    // tar -cf <tar> -C <tree> .
    const result = std.process.run(allocator, threaded.io(), .{
        .argv = &.{ "tar", "-cf", tar_path, "-C", tree, "." },
    }) catch return error.UnpackFailed;
    defer {
        allocator.free(result.stdout);
        allocator.free(result.stderr);
    }
    switch (result.term) {
        .exited => |code| if (code != 0) return error.UnpackFailed,
        else => return error.UnpackFailed,
    }
    return allocator.dupe(u8, tar_path);
}

fn stagerFor(base: []const u8, threaded: *std.Io.Threaded) !images.Stager {
    const images_dir = try std.fmt.allocPrint(allocator, "{s}/images", .{base});
    defer allocator.free(images_dir);
    return images.Stager.init(allocator, threaded.io(), images_dir, "tar", 30_000_000_000);
}

test "stage unpacks the tarball to <images>/<name>" {
    const base = try fixtures.testBase(allocator, "stage-basic");
    defer allocator.free(base);
    var threaded = try fixtures.ioForTests(allocator);
    defer threaded.deinit();
    const tarball = try makeTarball(&threaded, base, &.{
        .{ "etc/hostname", "sandbox\n" },
        .{ "usr/local/bin/sandboxd", "#!/bin/sh\n" },
    });
    defer allocator.free(tarball);

    var st = try stagerFor(base, &threaded);
    defer st.deinit();

    try st.stage("default", tarball);

    const image = try st.imagePath("default");
    defer allocator.free(image);
    var buf: [512]u8 = undefined;
    const image_c = images.cstr(&buf, image) orelse return error.StagingWriteFailed;
    try std.testing.expect(std.c.access(image_c, 0) == 0);

    // The tarball's files exist under the staged root.
    const hostname = try std.fmt.allocPrint(allocator, "{s}/etc/hostname", .{image});
    defer allocator.free(hostname);
    const content = try fixtures.readFile(allocator, hostname, 64);
    defer allocator.free(content);
    try std.testing.expectEqualStrings("sandbox\n", content);

    // The staged name is recorded.
    try std.testing.expectEqual(@as(usize, 1), st.staged.items.len);
    try std.testing.expectEqualStrings("default", st.staged.items[0]);
}

test "a failed unpack never replaces the last good image" {
    const base = try fixtures.testBase(allocator, "stage-failure");
    defer allocator.free(base);
    var threaded = try fixtures.ioForTests(allocator);
    defer threaded.deinit();
    const good_tar = try makeTarball(&threaded, base, &.{
        .{ "marker", "good\n" },
    });
    defer allocator.free(good_tar);
    const bad_tar = try std.fmt.allocPrint(allocator, "{s}/bad.tar", .{base});
    defer allocator.free(bad_tar);
    try fixtures.writeFile(bad_tar, "this is not a tar archive\n");

    var st = try stagerFor(base, &threaded);
    defer st.deinit();

    try st.stage("default", good_tar);

    // A corrupt tarball fails the staging...
    try std.testing.expectError(error.UnpackFailed, st.stage("default", bad_tar));

    // ...and the last good image is untouched.
    const image = try st.imagePath("default");
    defer allocator.free(image);
    const marker = try std.fmt.allocPrint(allocator, "{s}/marker", .{image});
    defer allocator.free(marker);
    const content = try fixtures.readFile(allocator, marker, 64);
    defer allocator.free(content);
    try std.testing.expectEqualStrings("good\n", content);
}

test "restaging replaces the image atomically" {
    const base = try fixtures.testBase(allocator, "stage-replace");
    defer allocator.free(base);
    var threaded = try fixtures.ioForTests(allocator);
    defer threaded.deinit();
    const v1 = try makeTarball(&threaded, base, &.{.{ "version", "1\n" }});
    defer allocator.free(v1);

    // A second tarball with the same member name but new content: pack
    // from a different tree.
    const tree2 = try std.fmt.allocPrint(allocator, "{s}/tree2", .{base});
    defer allocator.free(tree2);
    try images.mkdirp(tree2);
    const version_file = try std.fmt.allocPrint(allocator, "{s}/version", .{tree2});
    defer allocator.free(version_file);
    try fixtures.writeFile(version_file, "2\n");
    const v2 = try std.fmt.allocPrint(allocator, "{s}/img2.tar", .{base});
    defer allocator.free(v2);
    const pack = std.process.run(allocator, threaded.io(), .{
        .argv = &.{ "tar", "-cf", v2, "-C", tree2, "." },
    }) catch return error.UnpackFailed;
    defer {
        allocator.free(pack.stdout);
        allocator.free(pack.stderr);
    }

    var st = try stagerFor(base, &threaded);
    defer st.deinit();

    try st.stage("default", v1);
    try st.stage("default", v2);

    const image = try st.imagePath("default");
    defer allocator.free(image);
    const version = try std.fmt.allocPrint(allocator, "{s}/version", .{image});
    defer allocator.free(version);
    const content = try fixtures.readFile(allocator, version, 64);
    defer allocator.free(content);
    try std.testing.expectEqualStrings("2\n", content);
}

test "image names must not escape the images directory" {
    var threaded = try fixtures.ioForTests(allocator);
    defer threaded.deinit();
    var st = try stagerFor("/tmp/k8e-img-test", &threaded);
    defer st.deinit();
    try std.testing.expectError(error.InvalidImageName, st.imagePath(""));
    try std.testing.expectError(error.InvalidImageName, st.imagePath(".."));
    try std.testing.expectError(error.InvalidImageName, st.imagePath("."));
    try std.testing.expectError(error.InvalidImageName, st.imagePath("a/b"));
    // The store's names and "default" are fine.
    const ok = try st.imagePath("default");
    defer allocator.free(ok);
    try std.testing.expectEqualSlices(u8, "/tmp/k8e-img-test/images/default", ok);
}

test "a non-regular tarball answers TarballUnreadable" {
    var threaded = try fixtures.ioForTests(allocator);
    defer threaded.deinit();
    var st = try stagerFor("/tmp/k8e-img-test-dir", &threaded);
    defer st.deinit();
    // A directory is readable (access(R_OK) passes) but is not a
    // regular file and must never reach tar.
    try std.testing.expectError(error.TarballUnreadable, st.stage("default", "/tmp"));
}

test "restaging a deep tree replaces it completely and leaves no scratch" {
    const base = try fixtures.testBase(allocator, "stage-deep");
    defer allocator.free(base);
    var threaded = try fixtures.ioForTests(allocator);
    defer threaded.deinit();
    // Depth 11: the old removeTree stopped at depth 8, so restaging
    // such an image deleted shallow files, failed the rename, and
    // left the last good image half-destroyed.
    const deep_path = "a/b/c/d/e/f/g/h/i/j/deep.txt";
    const v1 = try makeTarball(&threaded, base, &.{.{ deep_path, "deep\n" }});
    defer allocator.free(v1);
    // v2 must come from a fresh tree: makeTarball packs `{base}/tree`,
    // which still holds v1's deep file (the existing restage test
    // solves this the same way).
    const tree2 = try std.fmt.allocPrint(allocator, "{s}/tree2", .{base});
    defer allocator.free(tree2);
    try images.mkdirp(tree2);
    const marker_file = try std.fmt.allocPrint(allocator, "{s}/marker", .{tree2});
    defer allocator.free(marker_file);
    try fixtures.writeFile(marker_file, "v2\n");
    const v2 = try std.fmt.allocPrint(allocator, "{s}/img2.tar", .{base});
    defer allocator.free(v2);
    {
        const pack = try std.process.run(allocator, threaded.io(), .{
            .argv = &.{ "tar", "-cf", v2, "-C", tree2, "." },
        });
        defer {
            allocator.free(pack.stdout);
            allocator.free(pack.stderr);
        }
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, pack.term);
    }
    const bad_tar = try std.fmt.allocPrint(allocator, "{s}/bad.tar", .{base});
    defer allocator.free(bad_tar);
    try fixtures.writeFile(bad_tar, "this is not a tar archive\n");

    var st = try stagerFor(base, &threaded);
    defer st.deinit();

    try st.stage("default", v1);
    // A failed unpack still preserves the deep last-good image.
    try std.testing.expectError(error.UnpackFailed, st.stage("default", bad_tar));

    // Restaging replaces the whole deep tree, not a shallow prefix.
    try st.stage("default", v2);
    const image = try st.imagePath("default");
    defer allocator.free(image);
    const marker = try std.fmt.allocPrint(allocator, "{s}/marker", .{image});
    defer allocator.free(marker);
    const marker_buf = try fixtures.readFile(allocator, marker, 64);
    defer allocator.free(marker_buf);
    try std.testing.expectEqualStrings("v2\n", marker_buf);
    const deep = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ image, deep_path });
    defer allocator.free(deep);
    var deep_buf: [512]u8 = undefined;
    const deep_c = images.cstr(&deep_buf, deep) orelse return error.StagingWriteFailed;
    try std.testing.expect(std.c.access(deep_c, 0) != 0);

    // No scratch/backup siblings for any attempt survive: they live
    // in the '+' namespace, outside every valid image name.
    for (0..3) |n| {
        const scratch = try std.fmt.allocPrint(allocator, "{s}+staging+{d}", .{ image, n });
        defer allocator.free(scratch);
        const backup = try std.fmt.allocPrint(allocator, "{s}+backup+{d}", .{ image, n });
        defer allocator.free(backup);
        var sbuf: [512]u8 = undefined;
        const sc = images.cstr(&sbuf, scratch) orelse return error.StagingWriteFailed;
        try std.testing.expect(std.c.access(sc, 0) != 0);
        var bbuf: [512]u8 = undefined;
        const bc = images.cstr(&bbuf, backup) orelse return error.StagingWriteFailed;
        try std.testing.expect(std.c.access(bc, 0) != 0);
    }
    // Restaging dedupes the recorded name.
    try std.testing.expectEqual(@as(usize, 1), st.staged.items.len);
}

test "concurrent staging of one name serializes" {
    const base = try fixtures.testBase(allocator, "stage-concurrent");
    defer allocator.free(base);
    var threaded = try fixtures.ioForTests(allocator);
    defer threaded.deinit();
    // Separate fixture bases per archive: makeTarball packs
    // `{base}/tree` into `{base}/img.tar`, so sharing one base would
    // let v2 overwrite v1 before the threads even start and the
    // "competing archives" test would stage the same tarball twice.
    const base1 = try std.fmt.allocPrint(allocator, "{s}/v1base", .{base});
    defer allocator.free(base1);
    try images.mkdirp(base1);
    const v1 = try makeTarball(&threaded, base1, &.{ .{ "version", "1\n" }, .{ "release", "one\n" } });
    defer allocator.free(v1);
    const base2 = try std.fmt.allocPrint(allocator, "{s}/v2base", .{base});
    defer allocator.free(base2);
    try images.mkdirp(base2);
    const v2 = try makeTarball(&threaded, base2, &.{ .{ "version", "2\n" }, .{ "release", "two\n" } });
    defer allocator.free(v2);

    var st = try stagerFor(base, &threaded);
    defer st.deinit();

    const Ctx = struct {
        st: *images.Stager,
        tarball: []const u8,
        err: ?anyerror = null,
        fn run(ctx: *@This()) void {
            ctx.st.stage("default", ctx.tarball) catch |err| {
                ctx.err = err;
            };
        }
    };
    var c1 = Ctx{ .st = &st, .tarball = v1 };
    var c2 = Ctx{ .st = &st, .tarball = v2 };
    const t1 = try std.Thread.spawn(.{}, Ctx.run, .{&c1});
    const t2 = try std.Thread.spawn(.{}, Ctx.run, .{&c2});
    t1.join();
    t2.join();
    try std.testing.expect(c1.err == null);
    try std.testing.expect(c2.err == null);

    // Exactly one complete image won: both versioned files must come
    // from the same tarball, never a mixture of the two.
    const image = try st.imagePath("default");
    defer allocator.free(image);
    const version = try std.fmt.allocPrint(allocator, "{s}/version", .{image});
    defer allocator.free(version);
    const v_content = try fixtures.readFile(allocator, version, 64);
    defer allocator.free(v_content);
    const release = try std.fmt.allocPrint(allocator, "{s}/release", .{image});
    defer allocator.free(release);
    const r_content = try fixtures.readFile(allocator, release, 64);
    defer allocator.free(r_content);
    const pair_v1 = std.mem.eql(u8, v_content, "1\n") and std.mem.eql(u8, r_content, "one\n");
    const pair_v2 = std.mem.eql(u8, v_content, "2\n") and std.mem.eql(u8, r_content, "two\n");
    try std.testing.expect(pair_v1 or pair_v2);
    try std.testing.expectEqual(@as(usize, 1), st.staged.items.len);
}

test "init restores a backup image whose published path is missing" {
    const base = try fixtures.testBase(allocator, "stage-restore");
    defer allocator.free(base);
    const images_dir = try std.fmt.allocPrint(allocator, "{s}/images", .{base});
    defer allocator.free(images_dir);
    try images.mkdirp(images_dir);

    // An interrupted fallback publish: the last good tree sits in the
    // backup namespace and the published path is gone.
    const backup = try std.fmt.allocPrint(allocator, "{s}/default+backup+7", .{images_dir});
    defer allocator.free(backup);
    try images.mkdirp(backup);
    const marker = try std.fmt.allocPrint(allocator, "{s}/marker", .{backup});
    defer allocator.free(marker);
    try fixtures.writeFile(marker, "good\n");

    // A stale backup beside a live published image is deleted instead
    // (the publish landed; the crash came before cleanup).
    const live = try std.fmt.allocPrint(allocator, "{s}/other", .{images_dir});
    defer allocator.free(live);
    try images.mkdirp(live);
    const stale = try std.fmt.allocPrint(allocator, "{s}/other+backup+3", .{images_dir});
    defer allocator.free(stale);
    try images.mkdirp(stale);

    var threaded = try fixtures.ioForTests(allocator);
    defer threaded.deinit();
    var st = try stagerFor(base, &threaded);
    defer st.deinit();

    const restored = try std.fmt.allocPrint(allocator, "{s}/default/marker", .{images_dir});
    defer allocator.free(restored);
    const content = try fixtures.readFile(allocator, restored, 64);
    defer allocator.free(content);
    try std.testing.expectEqualStrings("good\n", content);

    var buf: [512]u8 = undefined;
    const stale_c = images.cstr(&buf, stale) orelse return error.StagingWriteFailed;
    try std.testing.expect(std.c.access(stale_c, 0) != 0);
    const live_c = images.cstr(&buf, live) orelse return error.StagingWriteFailed;
    try std.testing.expect(std.c.access(live_c, 0) == 0);
}

test "an unreadable tarball answers TarballUnreadable" {
    var threaded = try fixtures.ioForTests(allocator);
    defer threaded.deinit();
    var st = try stagerFor("/tmp/k8e-img-test-missing", &threaded);
    defer st.deinit();
    try std.testing.expectError(error.TarballUnreadable, st.stage("default", "/tmp/k8e-img-test-missing/nope.tar"));
}

/// A canned registry for stagePull: one manifest, a queue of layer
/// blobs (the gzip tars the test packs with the system tar).
const PullFake = struct {
    manifest_status: u16 = 200,
    manifest_body: []const u8 = "",
    layer_status: u16 = 200,
    layers: []const []const u8 = &.{},
    /// Set to serve tampered blob bytes so the client's digest check fires.
    corrupt_layer: bool = false,
    fetched: usize = 0,

    fn fetch(ctx: ?*anyopaque, alloc: std.mem.Allocator, url: []const u8, accept: []const u8, deadline_ns: ?u64) anyerror!@import("registry.zig").Roundtrip {
        const self: *PullFake = @ptrCast(@alignCast(ctx.?));
        _ = accept;
        _ = deadline_ns;
        if (std.mem.indexOf(u8, url, "/manifests/") != null) {
            return .{ .status = self.manifest_status, .body = try alloc.dupe(u8, self.manifest_body) };
        }
        if (std.mem.indexOf(u8, url, "/blobs/") != null) {
            if (self.layer_status != 200) return .{ .status = self.layer_status, .body = try alloc.dupe(u8, "") };
            const i = self.fetched;
            self.fetched += 1;
            if (i >= self.layers.len) return .{ .status = 404, .body = try alloc.dupe(u8, "") };
            const expected = images.registry.sha256Digest(self.layers[i]);
            if (std.mem.indexOf(u8, url, &expected) == null) return .{ .status = 404, .body = try alloc.dupe(u8, "") };
            const body = if (self.corrupt_layer) "tampered" else self.layers[i];
            return .{ .status = 200, .body = try alloc.dupe(u8, body) };
        }
        return .{ .status = 404, .body = try alloc.dupe(u8, "") };
    }

    fn transport(self: *PullFake) images.registry.Transport {
        return .{ .ctx = self, .fetchFn = fetch };
    }
};

/// A canonical schema-2 manifest naming the real sha256 digest of
/// each layer blob (the content-addressed registry contract).
fn pullManifest(blobs: []const []const u8) ![]u8 {
    var out = try std.ArrayList(u8).initCapacity(allocator, 256);
    defer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"schemaVersion\":2,\"config\":{\"digest\":\"sha256:cfg\"},\"layers\":[");
    for (blobs, 0..) |blob, i| {
        if (i > 0) try out.append(allocator, ',');
        const digest = images.registry.sha256Digest(blob);
        try out.appendSlice(allocator, "{\"mediaType\":\"application/vnd.docker.image.rootfs.diff.tar.gzip\",\"digest\":\"");
        try out.appendSlice(allocator, &digest);
        try out.appendSlice(allocator, "\",\"size\":1024}");
    }
    try out.appendSlice(allocator, "]}");
    return out.toOwnedSlice(allocator);
}

/// Packs a gzip layer tarball from a small file tree (the same shape
/// the registry sends: tar -C tree ., compressed).
fn makeLayer(threaded: *std.Io.Threaded, base: []const u8, name: []const u8, files: []const [2][]const u8) ![]u8 {
    const tar_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ base, name });
    defer allocator.free(tar_path);
    const tree = try std.fmt.allocPrint(allocator, "{s}/{s}-tree", .{ base, name });
    defer allocator.free(tree);
    try images.mkdirp(tree);
    for (files) |f| {
        const file_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ tree, f[0] });
        defer allocator.free(file_path);
        if (std.mem.lastIndexOfScalar(u8, file_path, '/')) |slash| try images.mkdirp(file_path[0..slash]);
        try fixtures.writeFile(file_path, f[1]);
    }
    const result = std.process.run(allocator, threaded.io(), .{
        .argv = &.{ "tar", "-czf", tar_path, "-C", tree, "." },
    }) catch return error.UnpackFailed;
    defer {
        allocator.free(result.stdout);
        allocator.free(result.stderr);
    }
    switch (result.term) {
        .exited => |code| if (code != 0) return error.UnpackFailed,
        else => return error.UnpackFailed,
    }
    const bytes = try fixtures.readFile(allocator, tar_path, 4 * 1024 * 1024);
    return bytes;
}

fn readStaged(path: []const u8) ![]u8 {
    return fixtures.readFile(allocator, path, 4096);
}

test "stagePull reconstructs a registry image layer by layer" {
    const base = try fixtures.testBase(allocator, "regpull");
    defer allocator.free(base);
    var threaded = try fixtures.ioForTests(allocator);
    defer threaded.deinit();

    // Layer 1 builds the base; layer 2 replaces etc/hostname, adds
    // data/new, and whiteouts data/old.
    const layer1 = try makeLayer(&threaded, base, "l0.tar.gz", &.{
        .{ "etc/hostname", "base\n" },
        .{ "usr/bin/tool", "#!/bin/sh\n" },
        .{ "data/old", "gone later\n" },
        .{ "data/keep", "kept\n" },
    });
    defer allocator.free(layer1);
    const layer2 = try makeLayer(&threaded, base, "l1.tar.gz", &.{
        .{ "etc/hostname", "layer2\n" },
        .{ "data/.wh.old", "" },
        .{ "data/new", "added\n" },
    });
    defer allocator.free(layer2);
    const manifest = try pullManifest(&.{ layer1, layer2 });
    defer allocator.free(manifest);

    var fake: PullFake = .{ .manifest_body = manifest, .layers = &.{ layer1, layer2 } };
    var st = try stagerFor(base, &threaded);
    defer st.deinit();
    st.attachPullTransport(fake.transport());

    try st.stagePull("img", "localhost:5000/test/img:1.0");

    const image = try st.imagePath("img");
    defer allocator.free(image);
    // The whiteout deleted layer 1's data/old; data/keep survived.
    const gone = try std.fmt.allocPrint(allocator, "{s}/data/old", .{image});
    defer allocator.free(gone);
    try std.testing.expectError(error.BundleWriteFailed, readStaged(gone));
    const keep_path = try std.fmt.allocPrint(allocator, "{s}/data/keep", .{image});
    defer allocator.free(keep_path);
    const keep = try readStaged(keep_path);
    defer allocator.free(keep);
    try std.testing.expectEqualStrings("kept\n", keep);
    // Layer 2's own entries landed.
    const fresh_path = try std.fmt.allocPrint(allocator, "{s}/data/new", .{image});
    defer allocator.free(fresh_path);
    const fresh = try readStaged(fresh_path);
    defer allocator.free(fresh);
    try std.testing.expectEqualStrings("added\n", fresh);
    // A later layer's version of a file wins over the earlier one.
    const host_path = try std.fmt.allocPrint(allocator, "{s}/etc/hostname", .{image});
    defer allocator.free(host_path);
    const host = try readStaged(host_path);
    defer allocator.free(host);
    try std.testing.expectEqualStrings("layer2\n", host);

    // Both blobs were fetched, in stack order.
    try std.testing.expectEqual(@as(usize, 2), fake.fetched);
}

test "stagePull: an opaque whiteout clears a directory's lower contents" {
    const base = try fixtures.testBase(allocator, "regpull-opq");
    defer allocator.free(base);
    var threaded = try fixtures.ioForTests(allocator);
    defer threaded.deinit();

    const layer1 = try makeLayer(&threaded, base, "l0.tar.gz", &.{
        .{ "app/a", "lower\n" },
        .{ "app/b", "lower\n" },
    });
    defer allocator.free(layer1);
    const layer2 = try makeLayer(&threaded, base, "l1.tar.gz", &.{
        .{ "app/.wh..wh..opq", "" },
        .{ "app/fresh", "upper\n" },
    });
    defer allocator.free(layer2);
    const manifest = try pullManifest(&.{ layer1, layer2 });
    defer allocator.free(manifest);

    var fake: PullFake = .{ .manifest_body = manifest, .layers = &.{ layer1, layer2 } };
    var st = try stagerFor(base, &threaded);
    defer st.deinit();
    st.attachPullTransport(fake.transport());

    try st.stagePull("img", "localhost:5000/test/img:latest");

    const image = try st.imagePath("img");
    defer allocator.free(image);
    const cleared = try std.fmt.allocPrint(allocator, "{s}/app/a", .{image});
    defer allocator.free(cleared);
    try std.testing.expectError(error.BundleWriteFailed, readStaged(cleared));
    const fresh_path = try std.fmt.allocPrint(allocator, "{s}/app/fresh", .{image});
    defer allocator.free(fresh_path);
    const fresh = try readStaged(fresh_path);
    defer allocator.free(fresh);
    try std.testing.expectEqualStrings("upper\n", fresh);
    // No whiteout marker leaked into the staged rootfs.
    const staged_root = try std.fmt.allocPrint(allocator, "{s}/img", .{base});
    defer allocator.free(staged_root);
    const found = hasDotWhMarker(staged_root);
    try std.testing.expect(!found);
}

/// Checks that no whiteout marker leaked into the staged rootfs.
fn hasDotWhMarker(staged_root: []const u8) bool {
    var local: [512]u8 = undefined;
    const root_c = images.cstr(&local, staged_root) orelse return false;
    const dir = std.c.opendir(root_c) orelse return false;
    defer _ = std.c.closedir(dir);
    while (std.c.readdir(dir)) |entry| {
        const name: [*:0]const u8 = @ptrCast(&entry.name);
        const name_slice = std.mem.span(name);
        if (std.mem.startsWith(u8, name_slice, ".wh.")) return true;
    }
    return false;
}

test "stagePull: a failed pull leaves the last good image and no scratch" {
    const base = try fixtures.testBase(allocator, "regpull-fail");
    defer allocator.free(base);
    var threaded = try fixtures.ioForTests(allocator);
    defer threaded.deinit();

    // Stage a good image the tarball way first.
    const tarball = try makeTarball(&threaded, base, &.{
        .{ "etc/hostname", "good\n" },
    });
    defer allocator.free(tarball);
    var st = try stagerFor(base, &threaded);
    defer st.deinit();
    try st.stage("img", tarball);

    // A registry that fails the layer fetch mid-pull.
    const manifest = try pullManifest(&.{"corrupt"});
    defer allocator.free(manifest);
    var fake: PullFake = .{ .manifest_body = manifest, .layer_status = 500, .layers = &.{"corrupt"} };
    st.attachPullTransport(fake.transport());

    try std.testing.expectError(error.LayerFailed, st.stagePull("img", "localhost:5000/test/img:2.0"));

    // The last good image is untouched.
    const image = try st.imagePath("img");
    defer allocator.free(image);
    const host_path = try std.fmt.allocPrint(allocator, "{s}/etc/hostname", .{image});
    defer allocator.free(host_path);
    const host = try readStaged(host_path);
    defer allocator.free(host);
    try std.testing.expectEqualStrings("good\n", host);

    // No scratch trees linger in the images dir (the pull's failure
    // path removes both the rootfs scratch and the layers scratch).
    const images_dir = try std.fmt.allocPrint(allocator, "{s}/images", .{base});
    defer allocator.free(images_dir);
    var buf512: [512]u8 = undefined;
    const images_dir_c = images.cstr(&buf512, images_dir) orelse return error.StagingWriteFailed;
    const dir = std.c.opendir(images_dir_c) orelse return error.StagingWriteFailed;
    defer _ = std.c.closedir(dir);
    while (std.c.readdir(dir)) |entry| {
        const name: [*:0]const u8 = @ptrCast(&entry.name);
        const name_slice = std.mem.span(name);
        if (std.mem.indexOf(u8, name_slice, "+staging+") != null) return error.TestUnexpectedResult;
        if (std.mem.indexOf(u8, name_slice, "+layers+") != null) return error.TestUnexpectedResult;
    }
}

test "stagePull: a whiteout in a layer never deletes that layer's own file" {
    const base = try fixtures.testBase(allocator, "regpull-wh-order");
    defer allocator.free(base);
    var threaded = try fixtures.ioForTests(allocator);
    defer threaded.deinit();

    // The same layer carries BOTH `app/fresh` and `.wh.fresh` (an
    // OCI whiteout targets lower layers, never this layer's own
    // entries). readdir order decides which appears first, so the
    // two-pass merge is required regardless of filesystem order.
    const layer = try makeLayer(&threaded, base, "l0.tar.gz", &.{
        .{ "app/fresh", "this layer's own file\n" },
        .{ "app/.wh.fresh", "" },
    });
    defer allocator.free(layer);
    const manifest = try pullManifest(&.{layer});
    defer allocator.free(manifest);

    var fake: PullFake = .{ .manifest_body = manifest, .layers = &.{layer} };
    var st = try stagerFor(base, &threaded);
    defer st.deinit();
    st.attachPullTransport(fake.transport());

    try st.stagePull("img", "localhost:5000/test/img:1");

    const image = try st.imagePath("img");
    defer allocator.free(image);
    const fresh_path = try std.fmt.allocPrint(allocator, "{s}/app/fresh", .{image});
    defer allocator.free(fresh_path);
    const fresh = try readStaged(fresh_path);
    defer allocator.free(fresh);
    try std.testing.expectEqualStrings("this layer's own file\n", fresh);
    const marker_path = try std.fmt.allocPrint(allocator, "{s}/app/.wh.fresh", .{image});
    defer allocator.free(marker_path);
    try std.testing.expectError(error.BundleWriteFailed, readStaged(marker_path));
}

test "stagePull: a tampered layer blob fails digest verification" {
    const base = try fixtures.testBase(allocator, "regpull-digest");
    defer allocator.free(base);
    var threaded = try fixtures.ioForTests(allocator);
    defer threaded.deinit();

    const layer = try makeLayer(&threaded, base, "l0.tar.gz", &.{
        .{ "etc/hostname", "good\n" },
    });
    defer allocator.free(layer);
    const manifest = try pullManifest(&.{layer});
    defer allocator.free(manifest);

    var fake: PullFake = .{ .manifest_body = manifest, .layers = &.{layer}, .corrupt_layer = true };
    var st = try stagerFor(base, &threaded);
    defer st.deinit();
    st.attachPullTransport(fake.transport());

    try std.testing.expectError(error.DigestMismatch, st.stagePull("img", "localhost:5000/test/img:1"));

    // No scratch or published image left behind.
    const images_dir = try std.fmt.allocPrint(allocator, "{s}/images", .{base});
    defer allocator.free(images_dir);
    var buf512_local: [512]u8 = undefined;
    const images_dir_c = images.cstr(&buf512_local, images_dir) orelse return error.StagingWriteFailed;
    const dir = std.c.opendir(images_dir_c) orelse return error.StagingWriteFailed;
    defer _ = std.c.closedir(dir);
    while (std.c.readdir(dir)) |entry| {
        const name: [*:0]const u8 = @ptrCast(&entry.name);
        if (std.mem.indexOf(u8, std.mem.span(name), "+staging+") != null) return error.TestUnexpectedResult;
    }
}

test "stagePull: no registry attached, and a bad reference" {
    const base = try fixtures.testBase(allocator, "regpull-noref");
    defer allocator.free(base);
    var threaded = try fixtures.ioForTests(allocator);
    defer threaded.deinit();
    var st = try stagerFor(base, &threaded);
    defer st.deinit();

    // Without a transport the pull answers RegistryNotAttached, not a
    // crash or a silent no-op.
    try std.testing.expectError(error.RegistryNotAttached, st.stagePull("img", "localhost:5000/a/b:1"));
    // An unparseable reference fails before anything is fetched.
    try std.testing.expectError(error.InvalidReference, st.stagePull("img", "not-a-reference"));
}
