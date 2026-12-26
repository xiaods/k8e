//! Minimal HTTP/1.x request framing for the k8e-sandbox core service.
//!
//! Mirrors sandboxd/src/httpio.zig (kept as a separate copy until a shared
//! Zig library lands; the two services are still on independent module
//! roots). Owns the full read side: reads accumulate until the complete
//! header block arrives, then the remaining Content-Length bytes are
//! appended after any body bytes already carried with the last header
//! fragment. Uses std.posix.read only — the one posix wrapper that works
//! on a raw fd in Zig 0.17.1.
//!
//! Framing is strict: an invalid or duplicated Content-Length, a header
//! block that exceeds the buffer, and a body that ends before the
//! declared length arrives are all Malformed — a partial or ambiguous
//! frame never reaches the router as a parsed request.

const std = @import("std");

/// maxRequestBodyBytes caps a single HTTP request body. The core service
/// takes small JSON payloads for now; raise when file transfer moves here.
pub const maxRequestBodyBytes: usize = 8 * 1024 * 1024;

/// Formats a complete HTTP/1.1 response head into `buf`, returning the
/// exact slice written (every append accumulates onto the previous
/// bytes). Put here — rather than next to main's raw-fd writeAll — so
/// the header composition is host-portable and unit-testable.
pub fn formatResponseHeader(
    buf: []u8,
    status: []const u8,
    content_type: []const u8,
    body_len: usize,
    content_length: ?u64,
    location: ?[]const u8,
) ![]const u8 {
    var used: usize = 0;
    used += (try std.fmt.bufPrint(buf[used..], "HTTP/1.1 {s}\r\nContent-Type: {s}\r\n", .{ status, content_type })).len;
    if (location) |loc| {
        used += (try std.fmt.bufPrint(buf[used..], "Location: {s}\r\n", .{loc})).len;
    }
    used += (try std.fmt.bufPrint(buf[used..], "Content-Length: {d}\r\nConnection: close\r\n\r\n", .{content_length orelse body_len})).len;
    return buf[0..used];
}

pub const Error = error{
    ReadFailed,
    TooLarge,
    Malformed,
};

/// A parsed HTTP request. Every slice points into `alloc`; free it with the
/// same allocator passed to readRequest (free the FULL `alloc` slice).
pub const Request = struct {
    method: []const u8,
    path: []const u8,
    query: []const u8,
    /// Value of the Origin header (first one); meaningful only when
    /// `origin_present` is set — a present-but-empty Origin must stay
    /// distinguishable from a headerless request. Browsers always send
    /// Origin on POSTs; non-browser clients normally omit it.
    /// api.routeWithOrigin uses `origin_present` to reject
    /// browser-mediated writes to the image endpoint. Points into
    /// `alloc`, like the other fields.
    origin: []const u8 = "",
    origin_present: bool = false,
    body: []const u8,
    /// Full backing allocation: headers + the complete declared body (plus
    /// any pipelined bytes past it).
    alloc: []u8,
    /// The request bytes: headers + the complete declared body.
    raw: []const u8,
};

const header_buf_len: usize = 16384;
const header_terminator = "\r\n\r\n";

/// readRequest reads one HTTP/1.x request from fd and parses its request
/// line, path, query string, and body.
///
/// A single socket read need not contain the whole header block, so reads
/// accumulate into `header_buf` until the header terminator arrives.
/// Body bytes that ride along with the final header fragment are kept:
/// the allocation is sized for headers + full body and the follow-up
/// reads append the remainder AFTER those bytes:
///
///   [ headers | body_in_head | remaining ]
///   ^buf                       ^append_at ^request end
///
/// Sizing the buffer without the `body_in_head` overlap both truncated the
/// allocation (panic: index past len) and made the append loop overwrite the
/// body bytes already copied from head.
///
/// Returns null only when the connection closes before any byte arrives
/// (keep-alive probes, empty connections). EOF mid-headers, EOF before
/// the declared Content-Length arrived, and a header block larger than
/// the buffer are error.Malformed; the caller maps that to a 400.
pub fn readRequest(allocator: std.mem.Allocator, fd: i32) !?Request {
    var header_buf: [header_buf_len]u8 = undefined;

    // Accumulate until the complete header block is present. A read()
    // may return any prefix of the request, so do not assume the first
    // segment carries the terminator (fragmented requests are normal
    // TCP behavior).
    var filled: usize = 0;
    var header_end: usize = undefined;
    while (true) {
        if (std.mem.indexOf(u8, header_buf[0..filled], header_terminator)) |end| {
            header_end = end;
            break;
        }
        if (filled == header_buf.len) return error.Malformed;
        const n = std.posix.read(fd, header_buf[filled..]) catch return error.ReadFailed;
        if (n == 0) {
            if (filled == 0) return null;
            return error.Malformed;
        }
        filled += n;
    }
    const head = header_buf[0..filled];

    // Parse Content-Length from the HEADER BLOCK ONLY. Scanning the whole
    // first read would let a body line starting with "content-length:"
    // replace the declared length. Invalid values and duplicates are
    // ambiguous framing: reject instead of guessing.
    var content_length: usize = 0;
    var seen_content_length = false;
    var head_lines = std.mem.splitScalar(u8, head[0..header_end], '\n');
    _ = head_lines.next(); // request line
    while (head_lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, &std.ascii.whitespace);
        if (std.ascii.startsWithIgnoreCase(trimmed, "content-length:")) {
            if (seen_content_length) return error.Malformed;
            seen_content_length = true;
            const val = std.mem.trim(u8, trimmed["content-length:".len..], &std.ascii.whitespace);
            // parseInt also accepts "+12" and "1_2"; strict framing allows
            // only a nonempty run of ASCII digits.
            if (val.len == 0) return error.Malformed;
            for (val) |ch| {
                if (ch < '0' or ch > '9') return error.Malformed;
            }
            content_length = std.fmt.parseInt(usize, val, 10) catch return error.Malformed;
        }
    }
    if (content_length > maxRequestBodyBytes) return error.TooLarge;

    const body_start = header_end + header_terminator.len;
    const body_in_head = if (head.len > body_start) head.len - body_start else 0;
    const remaining = if (body_in_head < content_length) content_length - body_in_head else 0;

    // Headers + FULL body. head.len can exceed body_start + content_length
    // when the peer pipelined extra bytes past this request, so size for
    // both and never overwrite the body bytes already copied from head.
    const buf_len = @max(head.len, body_start + content_length);
    const buf = try allocator.alloc(u8, buf_len);
    errdefer allocator.free(buf);
    @memcpy(buf[0..head.len], head);

    var read: usize = 0;
    while (read < remaining) {
        // Append after the partial body already copied from head.
        const n = std.posix.read(fd, buf[body_start + body_in_head + read .. body_start + content_length]) catch return error.Malformed;
        if (n == 0) return error.Malformed;
        read += n;
    }

    const raw = buf;

    var lines = std.mem.splitScalar(u8, raw, '\n');
    const request_line = lines.next() orelse return error.Malformed;
    var parts = std.mem.splitScalar(u8, std.mem.trim(u8, request_line, &std.ascii.whitespace), ' ');
    const method = parts.next() orelse return error.Malformed;
    const path_full = parts.next() orelse return error.Malformed;

    // Split at only the first '?': later '?' bytes belong to the query
    // value itself (e.g. ?next=/a?b=1) and must survive intact.
    const path_end = std.mem.indexOfScalar(u8, path_full, '?') orelse path_full.len;
    const path = path_full[0..path_end];
    const query = if (path_end < path_full.len) path_full[path_end + 1 ..] else "";

    // One request per connection: bytes the peer pipelined past the
    // declared body stay in the allocation but are not part of the body.
    const body = raw[body_start .. body_start + content_length];

    // Origin, scanned in the assembled head only (a body line must not
    // spoof it). First occurrence wins; slicing into `raw` keeps the
    // usual alloc-lifetime invariant.
    var origin: []const u8 = "";
    var origin_present = false;
    {
        var origin_lines = std.mem.splitScalar(u8, raw[0..header_end], '\n');
        _ = origin_lines.next(); // request line
        while (origin_lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, &std.ascii.whitespace);
            if (std.ascii.startsWithIgnoreCase(trimmed, "origin:")) {
                origin_present = true;
                origin = std.mem.trim(u8, trimmed["origin:".len..], &std.ascii.whitespace);
                break;
            }
        }
    }

    return .{ .method = method, .path = path, .query = query, .origin = origin, .origin_present = origin_present, .body = body, .alloc = buf, .raw = raw };
}
