//! Lease-based leader election for cluster mode (Cluster GA).
//!
//! One controller replica should run background maintenance (warm-pool
//! reclaim, safe reconcile heals) while every replica keeps serving the
//! fleet API. Kubernetes Lease objects (coordination.k8s.io/v1) are the
//! coordination primitive: the holder renews `renewTime` while it is
//! alive; a follower takes over once the lease is expired
//! (`renewTime + leaseDurationSeconds <= now`).
//!
//! This module is the pure decision layer — given the observed lease and
//! the local identity, what should this replica do this tick? The I/O
//! layer (leader_election.zig) does the GET/CREATE/PUT roundtrips and
//! maps the answer to leadership. Keeping the decision pure makes the
//! takeover rules (own lease renew, expired lease acquire, fresh foreign
//! lease wait, absent lease acquire) testable without a clock or a
//! cluster.
//!
//! Fail-closed: a decision is only ever "acquire"/"renew"/"wait"; the
//! I/O layer treats any API error as "not leader" for that tick rather
//! than assuming leadership on an error.

const std = @import("std");

/// The lease fields the election decision needs.
pub const LeaseView = struct {
    holder: []const u8,
    /// renewTime as unix seconds.
    renew_unix: i64,
    /// spec.leaseDurationSeconds.
    duration_secs: u32,
};

pub const Decision = enum {
    /// No lease, or the existing lease is expired: try to take it.
    acquire,
    /// We already hold the lease: renew it.
    renew,
    /// Someone else holds a fresh lease: do nothing this tick.
    wait,
};

/// The election decision for one tick (no clock-skew tolerance; see
/// decideWithSkew for the form the I/O layer uses).
pub fn decide(now_unix: i64, lease: ?LeaseView, identity: []const u8) Decision {
    return decideWithSkew(now_unix, lease, identity, 0);
}

/// The election decision with a clock-skew margin: a foreign lease is
/// only considered expired when `now_unix >= renew_unix + duration +
/// skew_secs`. Without the margin a follower whose clock runs ahead of
/// the holder's would take over while the holder is still renewing.
/// The I/O layer passes the lease duration as the margin (one full
/// duration of tolerated skew; worst-case failover is then
/// 2 x duration).
pub fn decideWithSkew(now_unix: i64, lease: ?LeaseView, identity: []const u8, skew_secs: u32) Decision {
    const l = lease orelse return .acquire;
    if (l.holder.len > 0 and std.mem.eql(u8, l.holder, identity)) return .renew;
    // An empty holder is a released lease: take it immediately.
    if (l.holder.len == 0) return .acquire;
    // A lease with no duration is malformed: never treat it as
    // expired on a guess (fail-closed — wait for the holder to renew
    // or an operator to clear it).
    if (l.duration_secs == 0) return .wait;
    if (now_unix >= l.renew_unix + @as(i64, l.duration_secs) + @as(i64, skew_secs)) return .acquire;
    return .wait;
}

/// A lease as parsed from the API response. Strings borrow the parsed
/// JSON document (the caller keeps it alive while using the view).
pub const LeaseRecord = struct {
    holder: []const u8,
    renew_unix: i64,
    duration_secs: u32,
    resource_version: []const u8,
};

/// Parses the Lease JSON and returns an owned LeaseRecord (the caller
/// frees holder/resource_version with `allocator`). A lease missing
/// renewTime/leaseDurationSeconds, or with an unparseable renewTime,
/// is LeaseMalformed — fail-closed, never "expired".
pub fn parseLeaseOwned(allocator: std.mem.Allocator, body: []const u8) !LeaseRecord {
    const Doc = struct {
        metadata: ?struct { resourceVersion: ?[]const u8 = null } = null,
        spec: ?struct {
            holderIdentity: ?[]const u8 = null,
            leaseDurationSeconds: ?u32 = null,
            renewTime: ?[]const u8 = null,
        } = null,
    };
    var parsed = std.json.parseFromSlice(Doc, allocator, body, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.LeaseMalformed,
    };
    defer parsed.deinit();
    const spec = parsed.value.spec orelse return error.LeaseMalformed;
    // Fail-closed: a lease whose renewTime or duration cannot be read
    // is malformed — the elector refuses to act on it (never treated
    // as expired, which would hand leadership to whoever parsed it).
    const renew_unix: i64 = blk: {
        const rt = spec.renewTime orelse return error.LeaseMalformed;
        break :blk parseRfc3339(rt) orelse return error.LeaseMalformed;
    };
    const duration_secs = spec.leaseDurationSeconds orelse return error.LeaseMalformed;
    if (duration_secs == 0) return error.LeaseMalformed;
    const holder_src = spec.holderIdentity orelse "";
    const holder = try allocator.dupe(u8, holder_src);
    errdefer allocator.free(holder);
    const rv_src = if (parsed.value.metadata) |m| (m.resourceVersion orelse "") else "";
    const rv = try allocator.dupe(u8, rv_src);
    errdefer allocator.free(rv);
    return .{
        .holder = holder,
        .renew_unix = renew_unix,
        .duration_secs = duration_secs,
        .resource_version = rv,
    };
}

pub fn freeLeaseRecord(allocator: std.mem.Allocator, rec: LeaseRecord) void {
    allocator.free(rec.holder);
    allocator.free(rec.resource_version);
}

/// Parses "YYYY-MM-DDTHH:MM:SSZ" (the form Kubernetes writes) into unix
/// seconds. Null on any other shape (fractional seconds, offsets) —
/// the caller treats an unparseable renewTime as an expired lease.
pub fn parseRfc3339(s: []const u8) ?i64 {
    // Minimal exact shape: 20 chars, digits where expected, 'T' at 10,
    // ':' at 13/16, 'Z' at 19.
    if (s.len != 20) return null;
    if (s[4] != '-' or s[7] != '-' or s[10] != 'T' or s[13] != ':' or s[16] != ':' or s[19] != 'Z') return null;
    const year = parseDigits(s[0..4]) orelse return null;
    const month = parseDigits(s[5..7]) orelse return null;
    const day = parseDigits(s[8..10]) orelse return null;
    const hour = parseDigits(s[11..13]) orelse return null;
    const minute = parseDigits(s[14..16]) orelse return null;
    const second = parseDigits(s[17..19]) orelse return null;
    if (month < 1 or month > 12 or day < 1 or day > 31) return null;
    if (hour > 23 or minute > 59 or second > 60) return null;
    const days = daysFromCivil(@intCast(year), @intCast(month), @intCast(day));
    return days * 86400 + @as(i64, @intCast(hour)) * 3600 + @as(i64, @intCast(minute)) * 60 + @as(i64, @intCast(second));
}

fn parseDigits(s: []const u8) ?u32 {
    var v: u32 = 0;
    for (s) |c| {
        if (c < '0' or c > '9') return null;
        v = v * 10 + (c - '0');
    }
    return v;
}

/// Howard Hinnant's days-from-civil (days since 1970-01-01).
fn daysFromCivil(year: i64, month: i64, day: i64) i64 {
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400; // [0, 399]
    const doy = @divFloor(153 * (if (month > 2) month - 3 else month + 9) + 2, 5) + day - 1; // [0, 365]
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy; // [0, 146096]
    return era * 146097 + doe - 719468;
}

/// Formats unix seconds as "YYYY-MM-DDTHH:MM:SSZ" into `buf` (20 bytes).
pub fn formatRfc3339(buf: *[20]u8, unix: i64) []const u8 {
    const days = @divFloor(unix, 86400);
    var rem = unix - days * 86400;
    const hour = @divFloor(rem, 3600);
    rem -= hour * 3600;
    const minute = @divFloor(rem, 60);
    const second = rem - minute * 60;
    const civil = civilFromDays(days);
    _ = std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        @as(u32, @intCast(civil.year)), @as(u32, @intCast(civil.month)), @as(u32, @intCast(civil.day)),
        @as(u32, @intCast(hour)),       @as(u32, @intCast(minute)),      @as(u32, @intCast(second)),
    }) catch unreachable;
    return buf[0..20];
}

const Civil = struct { year: i64, month: i64, day: i64 };

/// Howard Hinnant's civil-from-days.
fn civilFromDays(z_in: i64) Civil {
    const z = z_in + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097; // [0, 146096]
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365); // [0, 399]
    const y = yoe + era * 400;
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100)); // [0, 365]
    const mp = @divFloor(5 * doy + 2, 153); // [0, 11]
    const d = doy - @divFloor(153 * mp + 2, 5) + 1; // [1, 31]
    const m = if (mp < 10) mp + 3 else mp - 9; // [1, 12]
    return .{ .year = if (m <= 2) y + 1 else y, .month = m, .day = d };
}
