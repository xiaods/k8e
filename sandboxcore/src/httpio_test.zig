const std = @import("std");
const testing = std.testing;
const httpio = @import("httpio.zig");

// Drive readRequest through a temp-file fd (same trick as sandboxd's
// httpio_test): reads on a regular file return up to the 16KiB header cap
// per call, so a large request deterministically produces the
// "first read carries headers + PARTIAL body" split that the framing
// invariants exist to handle.

const ReqFile = struct {
    tmp: std.testing.TmpDir,
    file: std.Io.File,

    fn init(bytes: []const u8) !ReqFile {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const f = try tmp.dir.createFile(testing.io, "request.bin", .{ .read = true });
        try f.writePositionalAll(testing.io, bytes, 0);
        return .{ .tmp = tmp, .file = f };
    }

    fn deinit(rf: *ReqFile) void {
        rf.file.close(testing.io);
        rf.tmp.cleanup();
    }
};

test "readRequest parses single-read GET" {
    const allocator = testing.allocator;
    const raw_req = "GET /v1/sandboxes?limit=5 HTTP/1.1\r\nHost: core\r\nContent-Length: 0\r\n\r\n";

    var rf = try ReqFile.init(raw_req);
    defer rf.deinit();

    const req = (try httpio.readRequest(allocator, rf.file.handle)) orelse return error.TestUnexpectedResult;
    defer allocator.free(req.alloc);

    try testing.expectEqualStrings("GET", req.method);
    try testing.expectEqualStrings("/v1/sandboxes", req.path);
    try testing.expectEqualStrings("limit=5", req.query);
    try testing.expectEqual(@as(usize, 0), req.body.len);
}

test "readRequest keeps later question marks in the query" {
    const allocator = testing.allocator;
    const raw_req = "GET /w/ac-000001/api?next=/a?b=1 HTTP/1.1\r\nHost: core\r\nContent-Length: 0\r\n\r\n";

    var rf = try ReqFile.init(raw_req);
    defer rf.deinit();

    const req = (try httpio.readRequest(allocator, rf.file.handle)) orelse return error.TestUnexpectedResult;
    defer allocator.free(req.alloc);

    try testing.expectEqualStrings("/w/ac-000001/api", req.path);
    try testing.expectEqualStrings("next=/a?b=1", req.query);
}

test "readRequest parses the Origin header" {
    const allocator = testing.allocator;
    const raw_req = "POST /v1/images HTTP/1.1\r\nHost: core\r\nOrigin: https://evil.example\r\nContent-Length: 2\r\n\r\n{}";

    var rf = try ReqFile.init(raw_req);
    defer rf.deinit();

    const req = (try httpio.readRequest(allocator, rf.file.handle)) orelse return error.TestUnexpectedResult;
    defer allocator.free(req.alloc);
    try testing.expectEqualStrings("https://evil.example", req.origin);
    try testing.expect(req.origin_present);
}

test "readRequest reports a present-but-empty Origin as present" {
    const allocator = testing.allocator;
    const raw_req = "POST /v1/images HTTP/1.1\r\nHost: core\r\nOrigin:\r\nContent-Length: 2\r\n\r\n{}";

    var rf = try ReqFile.init(raw_req);
    defer rf.deinit();

    const req = (try httpio.readRequest(allocator, rf.file.handle)) orelse return error.TestUnexpectedResult;
    defer allocator.free(req.alloc);
    try testing.expectEqualStrings("", req.origin);
    try testing.expect(req.origin_present);
}

test "readRequest reports no Origin when absent" {
    const allocator = testing.allocator;
    const raw_req = "POST /v1/images HTTP/1.1\r\nHost: core\r\nContent-Length: 2\r\n\r\n{}";

    var rf = try ReqFile.init(raw_req);
    defer rf.deinit();

    const req = (try httpio.readRequest(allocator, rf.file.handle)) orelse return error.TestUnexpectedResult;
    defer allocator.free(req.alloc);
    try testing.expectEqualStrings("", req.origin);
    try testing.expect(!req.origin_present);
}

test "readRequest reassembles body split across reads" {
    const allocator = testing.allocator;

    // 20000-byte body + ~70B headers exceeds the 16KiB first-read cap, so
    // the first read lands mid-body.
    const head = "POST /v1/sandboxes HTTP/1.1\r\nHost: core\r\nContent-Length: 20000\r\n\r\n";
    const buf = try testing.allocator.alloc(u8, head.len + 20000);
    defer testing.allocator.free(buf);
    @memcpy(buf[0..head.len], head);
    // Body bytes distinct per position so corruption would be detectable.
    for (buf[head.len..], 0..) |*b, i| b.* = @intCast(i % 251 + 1);

    var rf = try ReqFile.init(buf);
    defer rf.deinit();

    const req = (try httpio.readRequest(allocator, rf.file.handle)) orelse return error.TestUnexpectedResult;
    defer allocator.free(req.alloc);

    try testing.expectEqualStrings("POST", req.method);
    try testing.expectEqual(@as(usize, 20000), req.body.len);
    try testing.expectEqualSlices(u8, buf[head.len..], req.body);
}

test "readRequest rejects a body shorter than declared" {
    const allocator = testing.allocator;
    // Peer promises 100 bytes but sends 10 (EOF ends the read loop): a
    // partial body must not be delivered as a parsed request.
    const raw_req = "POST /v1/sandboxes HTTP/1.1\r\nContent-Length: 100\r\n\r\n0123456789";

    var rf = try ReqFile.init(raw_req);
    defer rf.deinit();

    const result = httpio.readRequest(allocator, rf.file.handle);
    try testing.expectError(error.Malformed, result);
}

test "readRequest rejects an invalid Content-Length" {
    const allocator = testing.allocator;
    const raw_req = "POST /v1/sandboxes HTTP/1.1\r\nContent-Length: 12x\r\n\r\n{}";

    var rf = try ReqFile.init(raw_req);
    defer rf.deinit();

    const result = httpio.readRequest(allocator, rf.file.handle);
    try testing.expectError(error.Malformed, result);
}

test "readRequest rejects non-decimal Content-Length spellings" {
    const allocator = testing.allocator;
    // Zig's parseInt accepts "+12" and "1_2"; strict framing must not.
    inline for (.{ "+12", "1_2" }) |bad| {
        const raw_req = "POST /v1/sandboxes HTTP/1.1\r\nContent-Length: " ++ bad ++ "\r\n\r\n{}";

        var rf = try ReqFile.init(raw_req);
        defer rf.deinit();

        const result = httpio.readRequest(allocator, rf.file.handle);
        try testing.expectError(error.Malformed, result);
    }
}

test "readRequest rejects a duplicated Content-Length" {
    const allocator = testing.allocator;
    const raw_req = "POST /v1/sandboxes HTTP/1.1\r\nContent-Length: 2\r\nContent-Length: 3\r\n\r\n{}";

    var rf = try ReqFile.init(raw_req);
    defer rf.deinit();

    const result = httpio.readRequest(allocator, rf.file.handle);
    try testing.expectError(error.Malformed, result);
}

test "readRequest ignores a Content-Length line inside the body" {
    const allocator = testing.allocator;
    // The scan is limited to the header block: a body line that looks
    // like a header must not replace the declared length.
    const raw_req = "POST /v1/sandboxes HTTP/1.1\r\nContent-Length: 5\r\n\r\ncontent-length: 999999";

    var rf = try ReqFile.init(raw_req);
    defer rf.deinit();

    const req = (try httpio.readRequest(allocator, rf.file.handle)) orelse return error.TestUnexpectedResult;
    defer allocator.free(req.alloc);

    try testing.expectEqualStrings("conte", req.body);
}

test "readRequest ignores pipelined bytes past the declared body" {
    const allocator = testing.allocator;
    // One request per connection: the extra bytes of a pipelined next
    // request stay in the allocation but are not part of this body.
    const raw_req = "POST /v1/sandboxes HTTP/1.1\r\nContent-Length: 3\r\n\r\nabcGET /healthz HTTP/1.1\r\n\r\n";

    var rf = try ReqFile.init(raw_req);
    defer rf.deinit();

    const req = (try httpio.readRequest(allocator, rf.file.handle)) orelse return error.TestUnexpectedResult;
    defer allocator.free(req.alloc);

    try testing.expectEqualStrings("abc", req.body);
    try testing.expectEqual(@as(usize, 3), req.body.len);
}

test "readRequest rejects a header block larger than the buffer" {
    const allocator = testing.allocator;

    // A pad header pushing the terminator past the 16KiB header buffer
    // can never complete: the accumulate loop must reject it instead of
    // blocking or wrapping.
    const pad = try testing.allocator.alloc(u8, 20000);
    defer testing.allocator.free(pad);
    @memset(pad, 'a');

    const raw_req = try std.fmt.allocPrint(
        testing.allocator,
        "POST /v1/sandboxes HTTP/1.1\r\nX-Pad: {s}\r\n\r\n",
        .{pad},
    );
    defer testing.allocator.free(raw_req);

    var rf = try ReqFile.init(raw_req);
    defer rf.deinit();

    const result = httpio.readRequest(allocator, rf.file.handle);
    try testing.expectError(error.Malformed, result);
}

test "readRequest rejects oversized declared body" {
    const allocator = testing.allocator;
    const raw_req = "POST /v1/sandboxes HTTP/1.1\r\nContent-Length: 999999999\r\n\r\nx";

    var rf = try ReqFile.init(raw_req);
    defer rf.deinit();

    const result = httpio.readRequest(allocator, rf.file.handle);
    try testing.expectError(error.TooLarge, result);
}

test "readRequest returns null for empty connection" {
    const allocator = testing.allocator;

    var rf = try ReqFile.init("");
    defer rf.deinit();

    const req = try httpio.readRequest(allocator, rf.file.handle);
    try testing.expect(req == null);
}

test "formatResponseHeader accumulates the full HTTP head" {
    var buf: [4096]u8 = undefined;

    const plain = try httpio.formatResponseHeader(&buf, "200 OK", "application/json", 42, null, null);
    try testing.expectEqualStrings("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 42\r\nConnection: close\r\n\r\n", plain);

    const redirect = try httpio.formatResponseHeader(&buf, "302 Found", "text/html", 0, null, "/w/ac-1/chat");
    try testing.expectEqualStrings("HTTP/1.1 302 Found\r\nContent-Type: text/html\r\nLocation: /w/ac-1/chat\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", redirect);

    // HEAD keeps the upstream representation length even though the
    // body sent on the wire is empty.
    const head = try httpio.formatResponseHeader(&buf, "200 OK", "text/html", 0, 4096, null);
    try testing.expectEqualStrings("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: 4096\r\nConnection: close\r\n\r\n", head);
}
