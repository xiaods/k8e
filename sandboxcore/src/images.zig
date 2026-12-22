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
const builtin = @import("builtin");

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

/// Blocking lock over std.atomic.Mutex, spin + yield (the shape
/// runtime.zig's Lock uses): held for a whole stage() call so one
/// Stager shared across connection threads owns its scratch tree and
/// `staged` list exclusively. Staging is a rare operator action, so
/// serializing unpacks is acceptable.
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
    /// Serializes stage() calls (shared across handler threads).
    stage_lock: Lock = .{},
    /// Monotonic scratch counter: every stage attempt gets a fresh
    /// scratch/backup suffix, never one derived from `staged.len`
    /// (which only grows on success and could collide).
    next_scratch: u64 = 0,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        images_dir: []const u8,
        unpack_bin: ?[]const u8,
        timeout_ns: u64,
    ) !Stager {
        var stager: Stager = .{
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
        // Recover a previous image left in the backup namespace by an
        // interrupted fallback publish (see restoreBackups).
        stager.restoreBackups();
        return stager;
    }

    /// Best-effort startup recovery for interrupted publishes: a
    /// `<name>+backup+N` tree whose published path is missing is an
    /// image that was renamed aside but never replaced — put it back.
    /// One whose published path exists is stale (the publish landed,
    /// crash came before backup cleanup) — delete it. Anything else
    /// is left alone. Runs once from init, before serving.
    fn restoreBackups(self: *Stager) void {
        const dir_c = dupeZ(self.allocator, self.images_dir) catch return;
        defer self.allocator.free(dir_c);
        const dir = std.c.opendir(dir_c) orelse return;
        var names = std.ArrayList([]u8).initCapacity(self.allocator, 0) catch {
            _ = std.c.closedir(dir);
            return;
        };
        defer {
            for (names.items) |n| self.allocator.free(n);
            names.deinit(self.allocator);
        }
        while (std.c.readdir(dir)) |entry| {
            const entry_name: [*:0]const u8 = @ptrCast(&entry.name);
            const entry_slice = std.mem.span(entry_name);
            const duped = self.allocator.dupe(u8, entry_slice) catch continue;
            names.append(self.allocator, duped) catch {
                self.allocator.free(duped);
                continue;
            };
        }
        _ = std.c.closedir(dir);

        for (names.items) |name| {
            const plus = std.mem.indexOfScalar(u8, name, '+') orelse continue;
            if (!std.mem.startsWith(u8, name[plus + 1 ..], "backup+")) continue;
            const base = name[0..plus];
            validateName(base) catch continue;
            const backup_path = std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ self.images_dir, name }) catch continue;
            defer self.allocator.free(backup_path);
            const published = self.imagePath(base) catch continue;
            defer self.allocator.free(published);
            const exists = pathExists(self.allocator, published) catch false;
            if (!exists) {
                if (!renamePath(self.allocator, backup_path, published)) {
                    std.log.warn("could not restore backup image {s} to {s}", .{ backup_path, published });
                }
            } else {
                removeTree(self.allocator, backup_path) catch {
                    std.log.warn("stale backup image left at {s}; remove manually", .{backup_path});
                };
            }
        }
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
    /// a temp sibling, then publish by renaming the previous image aside,
    /// renaming the temp tree into place, and only then deleting the old
    /// tree (restoring it if the publish rename fails). The rootfs lands
    /// at the image root (tarball layout is the producer's contract —
    /// docker export tarballs have paths at the root, Spike C's flow).
    /// A previously staged image is therefore preserved through every
    /// failure in the publish step, not just unpack failures.
    ///
    /// Scratch/backup siblings use '+' — a character validateName
    /// rejects — so they can never collide with a valid image name.
    pub fn stage(self: *Stager, name: []const u8, tarball: []const u8) !void {
        // Exclusive ownership for the whole operation: the Stager is
        // shared across handler threads, and scratch paths, the counter
        // and `staged` are all mutated here.
        self.stage_lock.lock();
        defer self.stage_lock.unlock();

        try validateName(name);
        var p_buf: [512]u8 = undefined;
        const tarball_c = cstr(&p_buf, tarball) orelse return error.TarballUnreadable;
        if (std.c.access(tarball_c, 4) != 0) return error.TarballUnreadable; // R_OK
        // Readable is not enough: a directory (or FIFO/device) must not
        // reach tar, where it would fail obscurely — or block on open.
        if (!isRegularFile(tarball_c)) return error.TarballUnreadable;

        const dir = try self.imagePath(name);
        defer self.allocator.free(dir);

        // mkdir -p of the images dir (libc; compiles for tests anywhere).
        try mkdirp(self.images_dir);

        const scratch_n = self.next_scratch;
        self.next_scratch += 1;
        const tmp = try std.fmt.allocPrint(self.allocator, "{s}+staging+{d}", .{ dir, scratch_n });
        defer self.allocator.free(tmp);
        const backup = try std.fmt.allocPrint(self.allocator, "{s}+backup+{d}", .{ dir, scratch_n });
        defer self.allocator.free(backup);
        // Clear any scratch left by a killed earlier process that reused
        // this counter after a restart; failure here aborts before the
        // live image is touched.
        removeTree(self.allocator, tmp) catch return error.StagingWriteFailed;

        // Everything fallible that does not clean up tmp itself happens
        // BEFORE the scratch tree is created: whether a previous image
        // exists (the publish step needs it) and the diagnostic-name
        // bookkeeping are both prepared here, so neither an existence
        // check nor a post-publish allocation can strand tmp or report
        // failure after the new image is already live.
        const have_old = try pathExists(self.allocator, dir);
        var pending_name: ?[]u8 = null;
        errdefer if (pending_name) |rec| self.allocator.free(rec);
        var already_staged = false;
        for (self.staged.items) |existing| {
            if (std.mem.eql(u8, existing, name)) {
                already_staged = true;
                break;
            }
        }
        if (!already_staged) {
            pending_name = try self.allocator.dupe(u8, name);
            try self.staged.ensureTotalCapacity(self.allocator, self.staged.items.len + 1);
        }
        try mkdirp(tmp);

        // tar -xf <tarball> -C <tmp>: the same unpack Spike C used for
        // its bundle rootfs. The invocation is one short-lived process
        // with a timeout, like the Worker's runsc calls.
        const result = std.process.run(self.allocator, self.io, .{
            .argv = &.{ self.unpack_bin, "-xf", tarball, "-C", tmp },
            .timeout = .{ .duration = .{ .raw = std.Io.Duration.fromNanoseconds(@intCast(self.timeout_ns)), .clock = .awake } },
        }) catch |err| {
            removeTree(self.allocator, tmp) catch {};
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.Timeout => error.UnpackTimedOut,
                else => error.UnpackFailed,
            };
        };
        defer {
            self.allocator.free(result.stdout);
            self.allocator.free(result.stderr);
        }
        switch (result.term) {
            .exited => |code| if (code != 0) {
                removeTree(self.allocator, tmp) catch {};
                return error.UnpackFailed;
            },
            else => {
                removeTree(self.allocator, tmp) catch {};
                return error.UnpackFailed;
            },
        }

        // Publish, preserving the previous image until the new tree is
        // in place. Preferred path (Linux): renameat2(RENAME_EXCHANGE)
        // swaps tmp and dir atomically — the published path never goes
        // missing, and an interruption lands on either the complete old
        // or the complete new tree. The swap puts the old tree at tmp,
        // which is then deleted. Fallback (exchange unsupported):
        // rename(tmp -> dir) onto a non-empty directory fails, so the
        // old tree is first renamed aside to `backup` (same filesystem,
        // atomic), tmp renamed into the path, and only then the backup
        // deleted; a failed publish rename rolls the backup back (left
        // in place for restoreBackups/operator recovery if rollback
        // also fails — `+backup` is not a bootable name).
        if (have_old and tryExchange(self.allocator, tmp, dir)) {
            removeTree(self.allocator, tmp) catch {
                std.log.warn("stale previous image left at {s}; remove manually", .{tmp});
            };
        } else {
            if (have_old) {
                removeTree(self.allocator, backup) catch {
                    removeTree(self.allocator, tmp) catch {};
                    return error.StagingWriteFailed;
                };
                if (!renamePath(self.allocator, dir, backup)) {
                    removeTree(self.allocator, tmp) catch {};
                    return error.StagingWriteFailed;
                }
            }
            if (!renamePath(self.allocator, tmp, dir)) {
                if (have_old) _ = renamePath(self.allocator, backup, dir);
                removeTree(self.allocator, tmp) catch {};
                return error.StagingWriteFailed;
            }
            if (have_old) {
                // The new image is already live; a failed backup cleanup
                // only wastes disk in the scratch namespace, so warn
                // rather than fail an accomplished publish.
                removeTree(self.allocator, backup) catch {
                    std.log.warn("stale backup image left at {s}; remove manually", .{backup});
                };
            }
        }

        // Record the name (prepared before unpacking, capacity
        // reserved): publishing already succeeded, so an append
        // failure here must not turn the stage into a reported error.
        if (pending_name) |rec| {
            pending_name = null;
            self.staged.append(self.allocator, rec) catch {
                self.allocator.free(rec);
                std.log.warn("could not record staged image name {s}", .{name});
            };
        }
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

/// Heap copy of `s` with a NUL terminator (Allocator.dupeZ is gone in
/// Zig 0.17; this is the same one-liner both supported versions take).
fn dupeZ(allocator: std.mem.Allocator, s: []const u8) ![:0]u8 {
    const buf = try allocator.alloc(u8, s.len + 1);
    @memcpy(buf[0..s.len], s);
    buf[s.len] = 0;
    return buf[0..s.len :0];
}

/// Whether `path_c` names a regular file. std.c.Stat/fstat are void
/// on Linux in both supported Zig versions, so Linux goes through the
/// statx syscall (std.os.linux.Statx) and other targets through libc
/// fstat on a NONBLOCK fd (a FIFO must not block the handler thread).
fn isRegularFile(path_c: [*:0]const u8) bool {
    if (builtin.os.tag == .linux) {
        var stx: std.os.linux.Statx = undefined;
        const rc = std.os.linux.statx(std.c.AT.FDCWD, path_c, 0, .{ .MODE = true }, &stx);
        return rc == 0 and std.c.S.ISREG(stx.mode);
    }
    var st: std.c.Stat = undefined;
    const fd = std.c.open(path_c, .{ .ACCMODE = .RDONLY, .NONBLOCK = true }, @as(c_uint, 0));
    if (fd < 0) return false;
    defer _ = std.c.close(fd);
    return std.c.fstat(fd, &st) == 0 and std.c.S.ISREG(@intCast(st.mode));
}

/// Whether `path` exists (any type; atomically-renamed paths only).
fn pathExists(allocator: std.mem.Allocator, path: []const u8) !bool {
    const path_c = try dupeZ(allocator, path);
    defer allocator.free(path_c);
    return std.c.access(path_c, 0) == 0;
}

/// rename(2) with heap-copied NUL-terminated operands (no fixed-size
/// path buffer). False on any failure; callers restore/clean up.
fn renamePath(allocator: std.mem.Allocator, from: []const u8, to: []const u8) bool {
    const from_c = dupeZ(allocator, from) catch return false;
    defer allocator.free(from_c);
    const to_c = dupeZ(allocator, to) catch return false;
    defer allocator.free(to_c);
    return std.c.rename(from_c, to_c) == 0;
}

/// Atomically exchanges two existing paths (renameat2 RENAME_EXCHANGE,
/// Linux only — the production target). False everywhere else and on
/// any filesystem that rejects the exchange, so callers fall back to
/// the backup-swap sequence; a failed exchange changes nothing.
fn tryExchange(allocator: std.mem.Allocator, a: []const u8, b: []const u8) bool {
    if (builtin.os.tag != .linux) return false;
    const a_c = dupeZ(allocator, a) catch return false;
    defer allocator.free(a_c);
    const b_c = dupeZ(allocator, b) catch return false;
    defer allocator.free(b_c);
    const rc = std.os.linux.renameat2(std.c.AT.FDCWD, a_c, std.c.AT.FDCWD, b_c, .{ .EXCHANGE = true });
    return @as(isize, @bitCast(rc)) >= 0;
}

/// Recursively removes the tree at `path` (file, symlink, or directory)
/// without following symlinks, at any depth and any path length:
/// traversal is directory-fd based (openat/unlinkat on bare entry
/// names), so no constructed child path ever needs a length-capped
/// buffer. Returns error.StagingWriteFailed when anything remains —
/// callers must not mistake a partial delete for a clean one. A path
/// that does not exist is already removed and succeeds.
fn removeTree(allocator: std.mem.Allocator, path: []const u8) !void {
    // A non-directory top (including a dangling symlink, which access()
    // would miss) goes away in one unlink; directories fall through to
    // the fd walk below.
    const top_c = try dupeZ(allocator, path);
    defer allocator.free(top_c);
    if (std.c.unlink(top_c) == 0) return;
    if (!try pathExists(allocator, path)) return;
    const slash = std.mem.lastIndexOfScalar(u8, path, '/');
    const parent: []const u8 = if (slash) |i| (if (i == 0) "/" else path[0..i]) else ".";
    const name: []const u8 = if (slash) |i| path[i + 1 ..] else path;
    if (name.len == 0) return error.StagingWriteFailed;

    const parent_c = try dupeZ(allocator, parent);
    defer allocator.free(parent_c);
    const name_c = try dupeZ(allocator, name);
    defer allocator.free(name_c);

    const fd = std.c.open(parent_c, .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, @as(c_uint, 0));
    if (fd < 0) return error.StagingWriteFailed;
    defer _ = std.c.close(fd);

    try removeTreeEntry(allocator, fd, name_c);
}

/// Removes one entry named `name` inside `dir_fd`. A real directory is
/// recognized by openat(O_DIRECTORY|O_NOFOLLOW) succeeding — no stat
/// needed (std.c.Stat is void on Linux): files, symlinks (to anything),
/// FIFOs and sockets all fail that open and are unlinked as links/
/// entries, never followed. An inaccessible directory also fails the
/// open, but then unlinkat fails too (EISDIR/EPERM), surfacing as an
/// incomplete-delete error rather than a silent skip. Directories are
/// emptied via their own fd, then removed with unlinkat(AT_REMOVEDIR).
fn removeTreeEntry(allocator: std.mem.Allocator, dir_fd: i32, name: [*:0]const u8) !void {
    const child_fd = std.c.openat(dir_fd, name, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .NONBLOCK = true }, @as(c_uint, 0));
    if (child_fd < 0) {
        if (std.c.unlinkat(dir_fd, name, 0) != 0) return error.StagingWriteFailed;
        return;
    }
    const dir = std.c.fdopendir(child_fd) orelse {
        _ = std.c.close(child_fd);
        return error.StagingWriteFailed;
    };
    // Collect entry names before deleting anything: unlinking while
    // readdir iterates can skip entries. fdopendir owns child_fd now.
    var names = try std.ArrayList([:0]u8).initCapacity(allocator, 0);
    defer {
        for (names.items) |n| allocator.free(n);
        names.deinit(allocator);
    }
    while (std.c.readdir(dir)) |entry| {
        const entry_name: [*:0]const u8 = @ptrCast(&entry.name);
        const entry_slice = std.mem.span(entry_name);
        if (std.mem.eql(u8, entry_slice, ".") or std.mem.eql(u8, entry_slice, "..")) continue;
        const duped = dupeZ(allocator, entry_slice) catch {
            _ = std.c.closedir(dir);
            return error.OutOfMemory;
        };
        names.append(allocator, duped) catch {
            allocator.free(duped);
            _ = std.c.closedir(dir);
            return error.OutOfMemory;
        };
    }
    for (names.items) |n| {
        removeTreeEntry(allocator, child_fd, n.ptr) catch |err| {
            _ = std.c.closedir(dir);
            return err;
        };
    }
    _ = std.c.closedir(dir);
    if (std.c.unlinkat(dir_fd, name, std.c.AT.REMOVEDIR) != 0) return error.StagingWriteFailed;
}
