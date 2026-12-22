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

test "an unreadable tarball answers TarballUnreadable" {
    var threaded = try fixtures.ioForTests(allocator);
    defer threaded.deinit();
    var st = try stagerFor("/tmp/k8e-img-test-missing", &threaded);
    defer st.deinit();
    try std.testing.expectError(error.TarballUnreadable, st.stage("default", "/tmp/k8e-img-test-missing/nope.tar"));
}
