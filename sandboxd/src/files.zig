const std = @import("std");
const main = @import("main.zig");
const exec = @import("exec.zig");
const path_util = @import("path.zig");
const syscall = @import("syscall.zig");

const WriteRequest = struct {
    path: []const u8 = "",
    content: []const u8 = "",
    mode: []const u8 = "w",
    offset: i64 = 0,
    encoding: []const u8 = "",
};

pub fn handleWrite(allocator: std.mem.Allocator, client_fd: i32, body: []const u8) !void {
    const parsed = std.json.parseFromSlice(WriteRequest, allocator, body, .{ .ignore_unknown_fields = true }) catch {
        try main.writeResponse(client_fd, "400 Bad Request", "application/json", "{\"error\":\"invalid json\"}");
        return;
    };
    defer parsed.deinit();

    if (parsed.value.path.len == 0) {
        try main.writeResponse(client_fd, "400 Bad Request", "application/json", "{\"error\":\"path required\"}");
        return;
    }

    // Decode binary-safe payloads before writing. Base64 chunks come from the
    // CLI push command; legacy callers send raw text (encoding = "").
    var owned: ?[]u8 = null;
    defer if (owned) |o| allocator.free(o);
    var content = parsed.value.content;
    if (std.mem.eql(u8, parsed.value.encoding, "base64")) {
        const dec = std.base64.standard.Decoder;
        const n = dec.calcSizeForSlice(content) catch {
            try main.writeResponse(client_fd, "400 Bad Request", "application/json", "{\"error\":\"invalid base64\"}");
            return;
        };
        const decoded = try allocator.alloc(u8, n);
        dec.decode(decoded, content) catch {
            allocator.free(decoded);
            try main.writeResponse(client_fd, "400 Bad Request", "application/json", "{\"error\":\"invalid base64\"}");
            return;
        };
        owned = decoded;
        content = decoded;
    }

    writeChunk(parsed.value.path, content, parsed.value.mode, parsed.value.offset) catch |err| {
        const msg = try std.fmt.allocPrint(allocator, "{{\"error\":\"{s}\"}}", .{@errorName(err)});
        defer allocator.free(msg);
        try main.writeResponse(client_fd, "500 Internal Server Error", "application/json", msg);
        return;
    };
    try main.writeResponse(client_fd, "200 OK", "application/json", "{\"ok\":true}");
}

/// writeChunk writes content to <workspace>/<path> honoring chunked-transfer
/// semantics (KIP-24 push):
///   - offset > 0: positional write at that byte offset, no truncate — the
///     file must already exist (created by the first w-mode chunk); extends
///     the file when writing past its current end.
///   - mode "a": append (legacy).
///   - otherwise (mode "w", offset 0): create/truncate then write (legacy).
pub fn writeChunk(path: []const u8, content: []const u8, mode: []const u8, offset: i64) !void {
    if (path.len == 0) return error.PathRequired;

    const allocator = std.heap.page_allocator;
    const full_path = try path_util.resolveWorkspacePath(allocator, path);
    defer allocator.free(full_path);

    const append_mode = offset <= 0 and std.mem.eql(u8, mode, "a");
    const open_flags: std.os.linux.O = if (append_mode)
        .{ .CREAT = true, .ACCMODE = .WRONLY, .APPEND = true }
    else if (offset > 0)
        .{ .CREAT = true, .ACCMODE = .WRONLY } // positional write; never truncates
    else
        .{ .CREAT = true, .ACCMODE = .WRONLY, .TRUNC = true };
    const open_mode: u32 = 0o644;

    // open returns an errno-encoded usize; bitcast to isize so fd < 0 is a
    // real check. Casting the raw usize (huge on error) directly to i32 would
    // panic ("integer does not fit").
    var fd_raw = std.os.linux.open(full_path.ptr, open_flags, open_mode);
    var fd: isize = @bitCast(fd_raw);
    if (fd < 0) {
        // ENOENT: the parent directory does not exist yet — mkdir it once and
        // retry, instead of issuing mkdir-per-path-component on EVERY write
        // (the old unconditional mkdirRecursive burned ~3 syscalls + EEXIST
        // errors per WriteFile call even when the directory existed).
        const dir = std.fs.path.dirname(full_path);
        if (dir == null or dir.?.len == 0) return error.OpenFailed;
        mkdirRecursive(dir.?) catch return error.OpenFailed;
        fd_raw = std.os.linux.open(full_path.ptr, open_flags, open_mode);
        fd = @bitCast(fd_raw);
        if (fd < 0) return error.OpenFailed;
    }
    defer _ = std.os.linux.close(@intCast(fd));

    const fd_i32: i32 = @intCast(fd);
    const write_rc = if (offset > 0)
        std.os.linux.pwrite(fd_i32, content.ptr, content.len, offset)
    else
        std.os.linux.write(fd_i32, content.ptr, content.len);
    if (write_rc < 0) return error.WriteFailed;
}

fn mkdirRecursive(dir: []const u8) !void {
    // Use raw mkdir syscall on each path component. Guard the fixed stack
    // buffer: a path longer than 4095 bytes (reachable via a large WriteFile
    // request body) used to overflow the stack via an unbounded memcpy.
    if (dir.len >= mkdir_path_buf_len) return error.PathTooLong;
    var path_buf: [mkdir_path_buf_len]u8 = undefined;
    @memcpy(path_buf[0..dir.len], dir);
    path_buf[dir.len] = 0;

    var i: usize = 0;
    while (i < dir.len) : (i += 1) {
        if (dir[i] == '/' and i > 0) {
            path_buf[i] = 0;
            _ = std.os.linux.mkdir(@ptrCast(&path_buf), 0o755);
            path_buf[i] = '/';
        }
    }
    _ = std.os.linux.mkdir(@ptrCast(&path_buf), 0o755);
}

pub fn handleRead(allocator: std.mem.Allocator, client_fd: i32, query: []const u8) !void {
    const path = extractQueryParam(query, "path") orelse {
        try main.writeResponse(client_fd, "400 Bad Request", "application/json", "{\"error\":\"path required\"}");
        return;
    };

    // Chunked-transfer window (KIP-24 pull): offset/length select a byte
    // range; enc=base64 returns a binary-safe payload. Defaults preserve the
    // legacy whole-file escaped-text behavior.
    var offset: i64 = 0;
    var length: usize = 0;
    var use_b64 = false;
    if (extractQueryParam(query, "offset")) |v| {
        offset = std.fmt.parseInt(i64, v, 10) catch 0;
    }
    if (extractQueryParam(query, "length")) |v| {
        length = std.fmt.parseInt(usize, v, 10) catch 0;
    }
    if (extractQueryParam(query, "enc")) |v| {
        use_b64 = std.mem.eql(u8, v, "base64");
    }

    var content_buf: []u8 = undefined;
    if (readRange(allocator, path, offset, length)) |actual| {
        content_buf = actual;
    } else |err| {
        const status: []const u8 = if (err == error.NotFound) "404 Not Found" else "500 Internal Server Error";
        const msg: []const u8 = if (err == error.NotFound)
            "{\"error\":\"not found\"}"
        else
            "{\"error\":\"read failed\"}";
        try main.writeResponse(client_fd, status, "application/json", msg);
        return;
    }
    defer allocator.free(content_buf);

    if (use_b64) {
        // Base64 output is JSON-safe as-is — no escaping pass, no size blowup
        // beyond the inherent 4/3.
        const enc = std.base64.standard.Encoder;
        const encoded = try allocator.alloc(u8, enc.calcSize(content_buf.len));
        defer allocator.free(encoded);
        _ = enc.encode(encoded, content_buf);
        const resp = try std.fmt.allocPrint(allocator, "{{\"content\":\"{s}\",\"encoding\":\"base64\"}}", .{encoded});
        defer allocator.free(resp);
        try main.writeResponse(client_fd, "200 OK", "application/json", resp);
        return;
    }

    // Legacy escaped-text response.
    const escaped = try exec.jsonEscape(allocator, content_buf);
    defer allocator.free(escaped);
    const resp = try std.fmt.allocPrint(allocator, "{{\"content\":\"{s}\"}}", .{escaped});
    defer allocator.free(resp);
    try main.writeResponse(client_fd, "200 OK", "application/json", resp);
}

/// readRange reads up to max_len bytes at offset from <workspace>/<path> into
/// a freshly allocated buffer with the CALLER's allocator (the caller frees it
/// with the same allocator — page_allocator-here/request-allocator-there was
/// UB and crashed /files/read under the DebugAllocator). max_len 0 = legacy
/// whole-file cap (64MB, KIP-16 M7); otherwise exactly the chunked-transfer
/// window: the buffer is bounded by the requested length, so pull never holds
/// more than one chunk in memory. Returns error.NotFound when the file is
/// missing, error.ReadFailed on I/O errors. Short reads (< requested) mean EOF.
pub fn readRange(allocator: std.mem.Allocator, path: []const u8, offset: i64, max_len: usize) ![]u8 {
    if (path.len == 0) return error.NotFound;
    const full_path = try path_util.resolveWorkspacePath(allocator, path);
    defer allocator.free(full_path);

    const fd_raw = std.os.linux.open(full_path.ptr, std.os.linux.O{ .ACCMODE = .RDONLY }, 0);
    const fd: isize = @bitCast(fd_raw);
    if (fd < 0) return error.NotFound;
    defer _ = std.os.linux.close(@intCast(fd));

    // Size the buffer to the actual file for whole-file reads (legacy
    // behavior allocated a full 64MB upfront then shrank — every small-file
    // read paid a 64MB alloc). Chunked reads (max_len > 0) stay exact.
    // statx matches the pattern used by fileMtime/fileFacts (no fstat in
    // std.os.linux).
    var stx: std.os.linux.Statx = undefined;
    const stx_rc = std.os.linux.statx(
        std.os.linux.AT.FDCWD,
        full_path.ptr,
        0,
        std.os.linux.STATX.BASIC_STATS,
        &stx,
    );
    const file_size: u64 = if (stx_rc == 0) stx.size else 64 * 1024 * 1024;
    const window: usize = if (max_len > 0)
        max_len
    else
        @intCast(@min(file_size, 64 * 1024 * 1024));
    const buf = try allocator.alloc(u8, window);
    errdefer allocator.free(buf);

    const n = std.os.linux.pread(@intCast(fd), buf.ptr, buf.len, offset);
    if (n < 0) return error.ReadFailed;
    const actual: usize = @intCast(n);

    if (actual == buf.len) return buf; // full window
    const out = try allocator.realloc(buf, actual);
    return out;
}

pub fn handleList(allocator: std.mem.Allocator, client_fd: i32, query: []const u8) !void {
    // Optional since=<unix_seconds>: only include files modified after it.
    var since: i64 = 0;
    if (extractQueryParam(query, "since")) |v| {
        since = std.fmt.parseInt(i64, v, 10) catch 0;
    }
    // Optional path=<dir>: list this subtree instead of the whole workspace.
    // The E2B SDK's files.list(path) asks for one directory, and walking
    // the ENTIRE workspace for it is O(workspace) — on a sandbox with a
    // populated .venv that is thousands of entries, each of which the
    // caller then stats. Listing the requested subtree keeps the cost
    // proportional to what was asked for.
    //
    // The path arrives percent-encoded (it contains "/"), so it must be
    // decoded before it is used as a directory.
    var root_buf: [4096]u8 = undefined;
    var root: []const u8 = "/workspace";
    if (extractQueryParam(query, "path")) |v| {
        if (v.len > 0) {
            if (urlDecode(&root_buf, v)) |decoded| {
                root = decoded;
            }
        }
    }
    // Optional depth=<n>: stop descending below n levels under the root.
    // depth=1 means the root's direct children only.
    var max_depth: i64 = -1; // -1 = unlimited
    if (extractQueryParam(query, "depth")) |v| {
        max_depth = std.fmt.parseInt(i64, v, 10) catch -1;
    }
    var entries = std.array_list.Managed(FileEntry).init(allocator);
    defer {
        for (entries.items) |e| allocator.free(e.path);
        entries.deinit();
    }

    listDirRecursive(allocator, &entries, root, "", since, max_depth, 0) catch {};

    // Build JSON array manually
    var json_buf = std.array_list.Managed(u8).init(allocator);
    defer json_buf.deinit();
    try json_buf.appendSlice("{\"files\":[");
    var first = true;
    for (entries.items) |e| {
        if (!first) try json_buf.append(',');
        first = false;
        const escaped = try exec.jsonEscape(allocator, e.path);
        defer allocator.free(escaped);
        const item = try std.fmt.allocPrint(allocator, "{{\"path\":\"{s}\",\"modified\":{d},\"type\":\"{s}\",\"size\":{d}}}", .{ escaped, e.modified, e.type, e.size });
        defer allocator.free(item);
        try json_buf.appendSlice(item);
    }
    try json_buf.appendSlice("]}");

    const resp = try json_buf.toOwnedSlice();
    defer allocator.free(resp);
    try main.writeResponse(client_fd, "200 OK", "application/json", resp);
}

/// listDirRecursive walks a directory tree, collecting file entries.
///
/// `root` is the absolute directory to walk; `sub` is the path relative to
/// it ("" at the root). `max_depth` bounds the descent (0 = the root's
/// direct files only, -1 = unlimited); `depth` is the current level.
fn listDirRecursive(allocator: std.mem.Allocator, entries: *std.array_list.Managed(FileEntry), root: []const u8, sub: []const u8, since: i64, max_depth: i64, depth: i64) !void {
    const full_path_raw = if (sub.len > 0)
        try std.fmt.allocPrint(allocator, "{s}/{s}", .{ root, sub })
    else
        try allocator.dupe(u8, root);
    defer allocator.free(full_path_raw);
    const full_path = try allocator.dupeSentinel(u8, full_path_raw, 0);
    defer allocator.free(full_path);

    const fd_raw = std.os.linux.open(full_path.ptr, std.os.linux.O{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0);
    // open() returns the NEGATED errno as a usize on failure, so `fd < 0`
    // on the raw usize never fires — the error then reached @intCast(fd)
    // and panicked in ReleaseSafe, killing sandboxd (the Pod's PID 1).
    const fd: isize = @bitCast(fd_raw);
    if (fd < 0) return;
    defer _ = std.os.linux.close(@intCast(fd));

    var buf: [4096]u8 align(@alignOf(std.os.linux.dirent64)) = undefined;
    while (true) {
        const n = std.os.linux.getdents64(@intCast(fd), @ptrCast(&buf), buf.len);
        const count = syscall.dirReadCount(n) orelse break;
        var pos: usize = 0;
        while (pos < count) {
            const dent = @as(*align(1) std.os.linux.dirent64, @ptrCast(&buf[pos]));
            pos += dent.reclen;
            const name = std.mem.sliceTo(@as([*:0]u8, @ptrCast(&dent.name)), 0);
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;

            const entry_path = if (sub.len > 0)
                try std.fmt.allocPrint(allocator, "{s}/{s}/{s}", .{ root, sub, name })
            else
                try std.fmt.allocPrint(allocator, "{s}/{s}", .{ root, name });
            errdefer allocator.free(entry_path);

            if (dent.type == std.os.linux.DT.DIR) {
                // Directories are walked, not reported (the E2B list
                // reports files; the caller stats what it gets).
                //
                // `depth` counts path SEGMENTS below the root, the same
                // measure the e2b layer filters with: a file directly
                // under the root has depth 1, a file under a subdirectory
                // has depth 2. A directory at depth L holds files of depth
                // L+1, so it is entered only when L+1 <= max_depth.
                if (max_depth >= 0 and depth + 1 > max_depth) {
                    allocator.free(entry_path);
                    continue;
                }
                const next_sub_raw = if (sub.len > 0)
                    try std.fmt.allocPrint(allocator, "{s}/{s}", .{ sub, name })
                else
                    try allocator.dupe(u8, name);
                defer allocator.free(next_sub_raw);
                try listDirRecursive(allocator, entries, root, next_sub_raw, since, max_depth, depth + 1);
                allocator.free(entry_path);
                continue;
            }
            // A file at `depth` segments below the root is kept when the
            // caller asked for at least that depth.
            if (max_depth >= 0 and depth + 1 > max_depth) {
                allocator.free(entry_path);
                continue;
            }

            // Modification time via statx (real mtime, not 0 — KIP-16 M2
            // enables diff/since-based incremental snapshots). Type/size ride
            // the same single list RPC so clients skip per-entry stats
            // (KIP-20 perf).
            const facts = fileFacts(entry_path, dent.type) orelse {
                allocator.free(entry_path);
                continue;
            };

            if (since > 0 and facts.mtime < since) {
                allocator.free(entry_path);
                continue;
            }

            try entries.append(.{ .path = entry_path, .modified = facts.mtime, .type = facts.type, .size = facts.size });
        }
    }
}

const FileEntry = struct {
    path: []u8,
    modified: i64,
    type: []const u8,
    size: i64,
};

/// fileFacts returns the entry's mtime (unix seconds), size, and type via the
/// statx syscall (or dent type fallback). size is 0 for directories; type is
/// one of "file" / "dir" / "symlink" / "other". Returns null on any error.
pub fn fileFacts(path: []const u8, dent_type: u8) ?struct { mtime: i64, size: i64, type: []const u8 } {
    var path_z_buf: [4096]u8 = undefined;
    if (path.len >= path_z_buf.len) return null;
    @memcpy(path_z_buf[0..path.len], path);
    path_z_buf[path.len] = 0;
    const path_z: [*:0]const u8 = @ptrCast(&path_z_buf);

    var stx: std.os.linux.Statx = undefined;
    const rc = std.os.linux.statx(
        std.os.linux.AT.FDCWD,
        path_z,
        0, // follow symlinks like read does
        std.os.linux.STATX.BASIC_STATS,
        &stx,
    );
    if (rc != 0) return null;
    // Check the mask actually reports mtime (varies by kernel/filesystem).
    // STATX_MTIME = 0x40 = bit 6.
    const stx_mask: u32 = @bitCast(stx.mask);
    const mtime_bit: u32 = 1 << 6;
    if (stx_mask & mtime_bit == 0) return null;
    const ftype: []const u8 = switch (dent_type) {
        std.os.linux.DT.DIR => "dir",
        std.os.linux.DT.REG => "file",
        std.os.linux.DT.LNK => "symlink",
        else => "other",
    };
    return .{ .mtime = stx.mtime.sec, .size = @intCast(stx.size), .type = ftype };
}

/// fileMtime returns the file's last-modification time (unix seconds) via the
/// statx syscall, or null on any error. statx works on Linux targets; the
/// caller treats null as mtime 0.
pub fn fileMtime(path: []const u8) ?i64 {
    var path_z_buf: [4096]u8 = undefined;
    if (path.len >= path_z_buf.len) return null;
    @memcpy(path_z_buf[0..path.len], path);
    path_z_buf[path.len] = 0;
    const path_z: [*:0]const u8 = @ptrCast(&path_z_buf);

    var stx: std.os.linux.Statx = undefined;
    const rc = std.os.linux.statx(
        std.os.linux.AT.FDCWD,
        path_z,
        0, // follow symlinks like read does
        std.os.linux.STATX.BASIC_STATS,
        &stx,
    );
    if (rc != 0) return null;
    // Check the mask actually reports mtime (varies by kernel/filesystem).
    // STATX_MTIME = 0x40 = bit 6.
    const stx_mask: u32 = @bitCast(stx.mask);
    const mtime_bit: u32 = 1 << 6;
    if (stx_mask & mtime_bit == 0) return null;
    return stx.mtime.sec;
}

/// urlDecode percent-decodes `src` into `buf` and returns the decoded
/// slice, or null when the input is malformed or does not fit.
///
/// Query values (a path, for instance) carry "/" percent-encoded, so they
/// must be decoded before they are used as a filesystem path.
pub fn urlDecode(buf: []u8, src: []const u8) ?[]const u8 {
    var out: usize = 0;
    var i: usize = 0;
    while (i < src.len) {
        if (out >= buf.len) return null;
        const c = src[i];
        if (c == '%') {
            if (i + 2 >= src.len) return null;
            const hi = hexVal(src[i + 1]) orelse return null;
            const lo = hexVal(src[i + 2]) orelse return null;
            buf[out] = (hi << 4) | lo;
            out += 1;
            i += 3;
            continue;
        }
        if (c == '+') {
            buf[out] = ' ';
            out += 1;
            i += 1;
            continue;
        }
        buf[out] = c;
        out += 1;
        i += 1;
    }
    return buf[0..out];
}

fn hexVal(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

/// extractQueryParam returns the raw (still percent-encoded) value of a
/// query parameter.
fn extractQueryParam(query: []const u8, key: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        var kv = std.mem.splitScalar(u8, pair, '=');
        const k = kv.next() orelse continue;
        const v = kv.next() orelse continue;
        if (std.mem.eql(u8, k, key)) return v;
    }
    return null;
}

// ─── Native filesystem operations (KIP-18 "ability downshift") ────────────
//
// These replace the e2b-server's shell-command workarounds (stat/mkdir/mv/rm
// via /bin/sh) with native syscalls: faster, no shell-injection surface, and
// the e2b layer can speak to them over the same JSON contract it already
// uses for write/read/list.

const PathRequest = struct {
    path: []const u8 = "",
};

const MoveRequest = struct {
    source: []const u8 = "",
    destination: []const u8 = "",
};

/// POST /files/stat {"path": "..."} → 200 {"type","size","mode","uid","gid","mtime","name"}
pub fn handleStat(allocator: std.mem.Allocator, client_fd: i32, body: []const u8) !void {
    const parsed = std.json.parseFromSlice(PathRequest, allocator, body, .{ .ignore_unknown_fields = true }) catch {
        try main.writeResponse(client_fd, "400 Bad Request", "application/json", "{\"error\":\"invalid json\"}");
        return;
    };
    defer parsed.deinit();
    const req = parsed.value;
    if (req.path.len == 0) {
        try main.writeResponse(client_fd, "400 Bad Request", "application/json", "{\"error\":\"path required\"}");
        return;
    }
    const full = try path_util.resolveWorkspacePath(allocator, req.path);
    defer allocator.free(full);

    var stx: std.os.linux.Statx = undefined;
    const rc = std.os.linux.statx(std.os.linux.AT.FDCWD, full.ptr, 0, std.os.linux.STATX.BASIC_STATS, &stx);
    if (rc != 0) {
        try main.writeResponse(client_fd, "404 Not Found", "application/json", "{\"error\":\"not found\"}");
        return;
    }
    const mode: u16 = stx.mode;
    const mode_u32: u32 = mode;
    const ftype = switch (mode_u32 & std.os.linux.S.IFMT) {
        std.os.linux.S.IFREG => "file",
        std.os.linux.S.IFDIR => "dir",
        std.os.linux.S.IFLNK => "symlink",
        else => "other",
    };
    // For symlinks, resolve the target with readlink (E2B EntryInfo
    // symlink_target; KIP-18 P2).
    var symlink_target: []const u8 = "";
    var target_buf: [4096]u8 = undefined;
    if (std.mem.eql(u8, ftype, "symlink")) {
        // readlink returns a raw syscall usize (negative errno when it
        // fails); treat values that fit an isize < 0 as failure.
        const path_z: [*:0]const u8 = full.ptr;
        const raw = std.os.linux.readlink(path_z, &target_buf, target_buf.len);
        const signed: isize = @bitCast(raw);
        if (signed >= 0) {
            symlink_target = target_buf[0..@as(usize, @intCast(signed))];
        }
    }
    const target_escaped = try exec.jsonEscape(allocator, symlink_target);
    defer allocator.free(target_escaped);

    const resp = try std.fmt.allocPrint(allocator, "{{\"type\":\"{s}\",\"size\":{d},\"mode\":\"{o}\",\"uid\":{d},\"gid\":{d},\"mtime\":{d},\"name\":\"{s}\",\"symlink_target\":\"{s}\"}}", .{ ftype, stx.size, mode_u32 & 0o7777, stx.uid, stx.gid, stx.mtime.sec, req.path, target_escaped });
    defer allocator.free(resp);
    try main.writeResponse(client_fd, "200 OK", "application/json", resp);
}

/// POST /files/mkdir {"path": "..."} → 200 {"ok":true} (or 409 already exists)
pub fn handleMkdir(allocator: std.mem.Allocator, client_fd: i32, body: []const u8) !void {
    const parsed = std.json.parseFromSlice(PathRequest, allocator, body, .{ .ignore_unknown_fields = true }) catch {
        try main.writeResponse(client_fd, "400 Bad Request", "application/json", "{\"error\":\"invalid json\"}");
        return;
    };
    defer parsed.deinit();
    const req = parsed.value;
    if (req.path.len == 0) {
        try main.writeResponse(client_fd, "400 Bad Request", "application/json", "{\"error\":\"path required\"}");
        return;
    }
    const full = try path_util.resolveWorkspacePath(allocator, req.path);
    defer allocator.free(full);

    const rc = std.os.linux.mkdir(full.ptr, 0o755);
    if (rc == 0) {
        try main.writeResponse(client_fd, "200 OK", "application/json", "{\"ok\":true}");
        return;
    }
    const err = syscall.errnoFromSyscall(rc);
    if (err == .EXIST) {
        try main.writeResponse(client_fd, "409 Conflict", "application/json", "{\"error\":\"already exists\"}");
        return;
    }
    try main.writeResponse(client_fd, "500 Internal Server Error", "application/json", "{\"error\":\"mkdir failed\"}");
}

/// POST /files/move {"source": "...", "destination": "..."} → 200 {"ok":true}
pub fn handleMove(allocator: std.mem.Allocator, client_fd: i32, body: []const u8) !void {
    const parsed = std.json.parseFromSlice(MoveRequest, allocator, body, .{ .ignore_unknown_fields = true }) catch {
        try main.writeResponse(client_fd, "400 Bad Request", "application/json", "{\"error\":\"invalid json\"}");
        return;
    };
    defer parsed.deinit();
    const req = parsed.value;
    if (req.source.len == 0 or req.destination.len == 0) {
        try main.writeResponse(client_fd, "400 Bad Request", "application/json", "{\"error\":\"source and destination required\"}");
        return;
    }
    const src = try path_util.resolveWorkspacePath(allocator, req.source);
    defer allocator.free(src);
    const dst = try path_util.resolveWorkspacePath(allocator, req.destination);
    defer allocator.free(dst);

    const rc = std.os.linux.rename(src.ptr, dst.ptr);
    if (rc == 0) {
        try main.writeResponse(client_fd, "200 OK", "application/json", "{\"ok\":true}");
        return;
    }
    const err = syscall.errnoFromSyscall(rc);
    if (err == .NOENT) {
        try main.writeResponse(client_fd, "404 Not Found", "application/json", "{\"error\":\"source not found\"}");
        return;
    }
    try main.writeResponse(client_fd, "500 Internal Server Error", "application/json", "{\"error\":\"move failed\"}");
}

/// POST /files/remove {"path": "..."} → 200 {"ok":true}. Removes files and
/// empty directories; non-empty directories are removed recursively (rm -r
/// semantics, matching the E2B SDK's files.remove).
pub fn handleRemove(allocator: std.mem.Allocator, client_fd: i32, body: []const u8) !void {
    const parsed = std.json.parseFromSlice(PathRequest, allocator, body, .{ .ignore_unknown_fields = true }) catch {
        try main.writeResponse(client_fd, "400 Bad Request", "application/json", "{\"error\":\"invalid json\"}");
        return;
    };
    defer parsed.deinit();
    const req = parsed.value;
    if (req.path.len == 0) {
        try main.writeResponse(client_fd, "400 Bad Request", "application/json", "{\"error\":\"path required\"}");
        return;
    }
    const full = try path_util.resolveWorkspacePath(allocator, req.path);
    defer allocator.free(full);
    // Null-terminated copy for the recursive walker.
    const full_z = try allocator.dupeSentinel(u8, full, 0);
    defer allocator.free(full_z);

    if (removeRecursive(full_z)) {
        try main.writeResponse(client_fd, "200 OK", "application/json", "{\"ok\":true}");
    } else {
        try main.writeResponse(client_fd, "404 Not Found", "application/json", "{\"error\":\"not found\"}");
    }
}

/// removeRecursive removes a file, empty dir, or non-empty dir tree.
/// Returns false when the path does not exist.
pub fn removeRecursive(path_z: [:0]u8) bool {
    var stx: std.os.linux.Statx = undefined;
    const st_rc = std.os.linux.statx(std.os.linux.AT.FDCWD, path_z.ptr, std.os.linux.AT.SYMLINK_NOFOLLOW, std.os.linux.STATX.BASIC_STATS, &stx);
    if (st_rc != 0) return false;
    const mode_u32: u32 = stx.mode;
    if (mode_u32 & std.os.linux.S.IFMT == std.os.linux.S.IFDIR) {
        // Walk and remove children first (deepest-first).
        const fd_raw = std.os.linux.open(path_z.ptr, std.os.linux.O{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0);
        // open() returns the NEGATED errno as a usize on failure, so the
        // check must reinterpret the word, not compare it as a signed
        // number.
        const fd: isize = @bitCast(fd_raw);
        if (fd >= 0) {
            var buf: [4096]u8 align(@alignOf(std.os.linux.dirent64)) = undefined;
            while (true) {
                const n = std.os.linux.getdents64(@intCast(fd), @ptrCast(&buf), buf.len);
                const count = syscall.dirReadCount(n) orelse break;
                var pos: usize = 0;
                while (pos < count) {
                    const dent = @as(*align(1) std.os.linux.dirent64, @ptrCast(&buf[pos]));
                    pos += dent.reclen;
                    const name = std.mem.sliceTo(@as([*:0]u8, @ptrCast(&dent.name)), 0);
                    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
                    var child_buf: [4200]u8 = undefined;
                    const child = std.fmt.bufPrintSentinel(&child_buf, "{s}/{s}", .{ path_z, name }, 0) catch continue;
                    _ = removeRecursive(child);
                }
            }
            _ = std.os.linux.close(@intCast(fd));
        }
        _ = std.os.linux.rmdir(path_z.ptr);
    } else {
        _ = std.os.linux.unlink(path_z.ptr);
    }
    return true;
}

const mkdir_path_buf_len: usize = 4096;
