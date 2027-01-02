//! Lease-based leader election I/O layer (Cluster GA): the pure decision
//! lives in leader.zig; this module does the GET / POST / PUT roundtrips
//! against the coordination.k8s.io/v1 Lease object and maps the answer to
//! leadership.
//!
//! Contract:
//!   - `step()` returns true only when this replica holds the lease
//!     after the roundtrip.
//!   - Any API or transport error returns false (not leader this tick) —
//!     an error never promotes a replica (fail-closed).
//!   - A 409 on create/update means another replica won the race: false.
//!   - The lease is renewed with its own resourceVersion (optimistic
//!     concurrency), so two replicas racing for an expired lease cannot
//!     both think they won.

const std = @import("std");
const kube = @import("kube.zig");
const leader = @import("leader.zig");

/// Default lease duration: a dead holder's lease expires after this many
/// seconds, bounding the maintenance gap after a crash.
pub const default_lease_duration_secs: u32 = 15;

pub const Elector = struct {
    allocator: std.mem.Allocator,
    client: kube.Client,
    /// This replica's holder identity (unique per Pod, e.g. hostname or
    /// POD_NAME).
    identity: []const u8,
    /// The Lease object name in the controller namespace.
    lease_name: []const u8,
    lease_duration_secs: u32 = default_lease_duration_secs,
    /// Whether the last step ended with this replica holding the lease.
    is_leader: bool = false,

    pub fn init(
        allocator: std.mem.Allocator,
        client: kube.Client,
        identity: []const u8,
        lease_name: []const u8,
    ) Elector {
        return .{
            .allocator = allocator,
            .client = client,
            .identity = identity,
            .lease_name = lease_name,
        };
    }

    /// How often the election must be ticked for the holder to renew
    /// well inside its lease: a third of the lease duration (5s for the
    /// default 15s lease). The maintenance loop ticks the election at
    /// this cadence, independently of the maintenance interval.
    pub fn renewIntervalNs(self: *const Elector) u64 {
        const secs = @max(@as(u32, 1), self.lease_duration_secs / 3);
        return @as(u64, secs) * std.time.ns_per_s;
    }

    /// One election tick at `now_unix`. Returns whether this replica is
    /// the leader after the tick.
    pub fn step(self: *Elector, now_unix: i64, deadline_ns: ?u64) !bool {
        self.is_leader = false;

        const get_res = self.client.getLease(self.lease_name, deadline_ns) catch return false;
        defer self.allocator.free(get_res.body);

        var lease_view: ?leader.LeaseView = null;
        var resource_version: []const u8 = "";
        var rec_opt: ?leader.LeaseRecord = null;
        defer if (rec_opt) |rec| leader.freeLeaseRecord(self.allocator, rec);

        if (get_res.status == 200) {
            const rec = leader.parseLeaseOwned(self.allocator, get_res.body) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return false, // malformed lease: never claim it
            };
            rec_opt = rec;
            lease_view = .{
                .holder = rec.holder,
                .renew_unix = rec.renew_unix,
                .duration_secs = rec.duration_secs,
            };
            resource_version = rec.resource_version;
        } else if (get_res.status != 404) {
            return false;
        }

        // One full lease duration of clock-skew tolerance: a follower
        // whose clock runs ahead does not steal a live lease. Worst-
        // case failover after a crash is then 2 x duration.
        const decision = leader.decideWithSkew(now_unix, lease_view, self.identity, self.lease_duration_secs);
        switch (decision) {
            .wait => return false,
            .acquire, .renew => {},
        }

        const body = try kube.leaseBody(
            self.allocator,
            self.lease_name,
            self.identity,
            self.lease_duration_secs,
            now_unix,
            resource_version,
        );
        defer self.allocator.free(body);

        const res = if (get_res.status == 404)
            self.client.createLease(body, deadline_ns) catch return false
        else
            self.client.updateLease(self.lease_name, body, deadline_ns) catch return false;
        defer self.allocator.free(res.body);

        // 200 (update) or 201 (create) means this replica holds the
        // lease. 409 = another replica updated/created it first.
        self.is_leader = (res.status == 200 or res.status == 201);
        return self.is_leader;
    }
};
