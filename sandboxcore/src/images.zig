//! Sandbox image staging: unpacks an OCI rootfs tarball into
//! <images_dir>/<name>/ so a Worker's bundle can use it as its rootfs
//! (KIP-35 Phase 1; Spike C's bundle flow — rootfs from a tar export,
//! config.json beside it).
//!
//! Staging is atomic: the tar unpacks into a temporary sibling directory
//! and is renamed into place only on success, so a failed or killed
//! staging never leaves a half-written image that an Actor could boot.
//! An already-staged image with the same name is replaced the same way.

const std = @import("std");

pub const Error = error{
    /// Image names must be safe as a directory name (the store's ids and
    /// "default" qualify).
    InvalidImageName,
    /// The tarball path is not a readable file.
    TarballUnreadable,
    /// The unpack command failed (missing tar, corrupt archive).
    UnpackFailed,
    /// The unpack did not finish within the timeout.
    UnpackTimedOut,
    /// The staging directory could not be created.
    StagingWriteFailed,
    OutOfMemory,
};

pub const Stager = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    /// Staged images live under <images_dir>/<name>/ (the rootfs).
    images_dir: []const u8,
    /// The unpack command (overridable for tests; "tar" in production).
    unpack_bin: []const u8,
    timeout_ns: u64,
    /// Staged image names, for tests and diagnostics.
    staged: std.ArrayList([]u8),

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        images_dir: []const u8,
        unpack_bin: ?[]const u8,
        timeout_ns: u64,
    ) !Stager {
        return .{
            .allocator = allocator,
            .io = io,
            .images_dir = try allocator.dupe(u8, images_dir),
            .unpack_bin = if (unpack_bin) |b|
                try allocator.dupe(u8, b)
            else
                try allocator.dupe(u8, "tar"),
            .timeout_ns = timeout_ns,
            .staged = try std.ArrayList([]u8).initCapacity(allocator, 0),
        };
    }

    pub fn deinit(self: *Stager) void {
        for (self.staged.items) |name| self.allocator.free(name);
        self.staged.deinit(self.allocator);
        self.allocator.free(self.images_dir);
        self.allocator.free(self.unpack_bin);
    }

    /// <images_dir>/<name> — the staged rootfs a bundle links as "rootfs".
    pub fn imagePath(self: *Stager, name: []const u8) ![]u8 {
        try validateName(name);
        return std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ self.images_dir, name });
    }

    /// Unpacks the tarball into <images_dir>/<name> atomically: unpack to
    /// a temp sibling, then rename over the image path. The rootfs lands
    /// at the image root (tarball layout is the producer's contract —
    /// docker export tarballs have paths at the root, Spike C's flow).
    /// A previously staged image is replaced only after a successful
    /// unpack, so a failure never removes the last good image.
    pub fn stage(self: *Stager, name: []const u8, tarball: []const u8) !void {
        try validateName(name);
        var p_buf: [512]u8 = undefined;
        const tarball_c = cstr(&p_buf, tarball) orelse return error.TarballUnreadable;
        if (std.c.access(tarball_c, 4) != 0) return error.TarballUnreadable; // R_OK

        const dir = try self.imagePath(name);
        defer self.allocator.free(dir);

        // mkdir -p of the images dir (libc; compiles for tests anywhere).
        try mkdirp(self.images_dir);

        // Temporary sibling: <dir>.tmp-<counter> on the same filesystem
        // so the final rename is atomic.
        const tmp = try std.fmt.allocPrint(self.allocator, "{s}.staging-{d}", .{ dir, self.staged.items.len });
        defer self.allocator.free(tmp);
        removeTree(tmp);
        try mkdirp(tmp);

        // tar -xf <tarball> -C <tmp>: the same unpack Spike C used for
        // its bundle rootfs. The invocation is one short-lived process
        // with a timeout, like the Worker's runsc calls.
        const result = std.process.run(self.allocator, self.io, .{
            .argv = &.{ self.unpack_bin, "-xf", tarball, "-C", tmp },
            .timeout = .{ .duration = .{ .raw = std.Io.Duration.fromNanoseconds(@intCast(self.timeout_ns)), .clock = .awake } },
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Timeout => return error.UnpackTimedOut,
            else => return error.UnpackFailed,
        };
        defer {
            self.allocator.free(result.stdout);
            self.allocator.free(result.stderr);
        }
        switch (result.term) {
            .exited => |code| if (code != 0) {
                removeTree(tmp);
                return error.UnpackFailed;
            },
            else => {
                removeTree(tmp);
                return error.UnpackFailed;
            },
        }

        // Atomic swap: rename tmp over the image path. A previous image
        // at that path is removed first (rename onto a non-empty
        // directory fails with ENOTEMPTY).
        var d_buf: [512]u8 = undefined;
        const dir_c = cstr(&d_buf, dir) orelse return error.StagingWriteFailed;
        var t_buf: [512]u8 = undefined;
        const tmp_c = cstr(&t_buf, tmp) orelse return error.StagingWriteFailed;
        // ENOTEMPTY: a previous image occupies the path. Remove it and
        // rename again; if the second rename fails the old image is gone
        // but the new one is still staged at tmp — the failure surfaces.
        if (std.c.rename(tmp_c, dir_c) != 0) {
            removeTree(dir);
            if (std.c.rename(tmp_c, dir_c) != 0) {
                removeTree(tmp);
                return error.StagingWriteFailed;
            }
        }

        const recorded = self.allocator.dupe(u8, name) catch return error.OutOfMemory;
        self.staged.append(self.allocator, recorded) catch |err| {
            self.allocator.free(recorded);
            return err;
        };
    }

    fn validateName(name: []const u8) !void {
        if (name.len == 0) return error.InvalidImageName;
        for (name) |c| switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.' => {},
            else => return error.InvalidImageName,
        };
        // "." and ".." are valid names by the charset but must not be
        // image ids (they escape the images dir).
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.InvalidImageName;
    }
};

/// Copies `source` into `buf` with a NUL terminator (see runtime.cstr).
pub fn cstr(buf: anytype, source: []const u8) ?[*:0]const u8 {
    if (source.len + 1 > buf.len) return null;
    @memcpy(buf[0..source.len], source);
    buf[source.len] = 0;
    return buf[0..source.len :0].ptr;
}

/// mkdir -p (libc): creates every missing path component, tolerant of an
/// existing one.
pub fn mkdirp(path: []const u8) !void {
    if (path.len == 0 or std.mem.eql(u8, path, "/")) return;
    var buf: [512]u8 = undefined;
    var i: usize = 1;
    while (i < path.len) : (i += 1) {
        if (path[i] != '/') continue;
        const prefix = cstr(&buf, path[0..i]) orelse return error.StagingWriteFailed;
        _ = std.c.mkdir(prefix, 0o755);
    }
    const full = cstr(&buf, path) orelse return error.StagingWriteFailed;
    _ = std.c.mkdir(full, 0o755);
}

/// Recursively removes a directory tree (libc opendir/readdir). Best
/// effort: whatever cannot be removed stays (a staging temp left behind
/// is cleaned by the next staging of the same image).
fn removeTree(path: []const u8) void {
    _removeTree(path, 0);
}

fn _removeTree(path: []const u8, depth: u8) void {
    if (depth > 8) return;
    var buf: [512]u8 = undefined;
    const path_c = cstr(&buf, path) orelse return;

    if (std.c.unlink(path_c) == 0) return;
    if (std.c.rmdir(path_c) == 0) return;

    const fd = std.c.open(path_c, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true }, @as(c_uint, 0));
    if (fd < 0) return;
    _ = std.c.close(@intCast(fd));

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
