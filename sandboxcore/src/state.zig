//! In-memory sandbox store + JSON (de)serialization for the k8e-sandbox
//! core service (KIP-35 Phase 0 skeleton).
//!
//! Pure logic only — no file or socket I/O — so the module is host-portable
//! and unit-tested on any dev machine (see state_test.zig). Persistence
//! wrappers live in main.zig (std.os.linux syscalls, the same pattern as
//! sandboxd's events.zig) because the std file API is in flux; the repo
//! builds with Zig 0.17.1 everywhere (CI, release, and local).
//!
//! The store is the skeleton of the core service's lifecycle ownership
//! (KIP-35 D1): it registers sandboxes and hands out ids. The standalone
//! Worker (Spike A) transitions records through running/stopped/terminated;
//! the API only creates `registered` records until that lands.

const std = @import("std");

pub const default_runtime = "gvisor";
pub const status_registered = "registered";

pub const Sandbox = struct {
    id: []const u8,
    name: []const u8,
    tenant_id: []const u8,
    status: []const u8,
    runtime: []const u8,
    created_at: i64,
};

/// A rendered state snapshot together with the mutation sequence it
/// reflects. The publisher (main.zig persistStore) writes it under the
/// persist lock and skips stale ones, so the state file can never regress
/// to an older state even when handlers publish out of order.
pub const Snapshot = struct {
    bytes: []u8,
    seq: u64,
};

/// Wire/persistence shape of a record (camelCase, matching the JSON API).
const RecordJSON = struct {
    id: []const u8,
    name: []const u8,
    tenantId: []const u8 = "",
    status: []const u8,
    runtime: []const u8 = default_runtime,
    createdAt: i64 = 0,
};

const StateJSON = struct {
    nextId: u64 = 1,
    sandboxes: []RecordJSON = &.{},
};

/// StoreLock is a blocking lock over std.atomic.Mutex: spin on tryLock,
/// yielding the CPU between attempts.
const StoreLock = struct {
    state: std.atomic.Mutex = .unlocked,

    fn lock(self: *StoreLock) void {
        while (!self.state.tryLock()) {
            std.Thread.yield() catch {};
        }
    }

    fn unlock(self: *StoreLock) void {
        self.state.unlock();
    }
};

/// freeRecordFields releases the five owned strings of a record (see
/// dupeRecord). The record itself is a value; slices must not be used after.
pub fn freeRecordFields(allocator: std.mem.Allocator, rec: Sandbox) void {
    allocator.free(rec.id);
    allocator.free(rec.name);
    allocator.free(rec.tenant_id);
    allocator.free(rec.status);
    allocator.free(rec.runtime);
}

/// dupeRecord deep-copies every string field, releasing each copy already
/// made when a later duplication fails — no partial record leaks.
fn dupeRecord(
    allocator: std.mem.Allocator,
    id: []const u8,
    name: []const u8,
    tenant_id: []const u8,
    status: []const u8,
    runtime: []const u8,
    created_at: i64,
) !Sandbox {
    const id_copy = try allocator.dupe(u8, id);
    errdefer allocator.free(id_copy);
    const name_copy = try allocator.dupe(u8, name);
    errdefer allocator.free(name_copy);
    const tenant_copy = try allocator.dupe(u8, tenant_id);
    errdefer allocator.free(tenant_copy);
    const status_copy = try allocator.dupe(u8, status);
    errdefer allocator.free(status_copy);
    const runtime_copy = try allocator.dupe(u8, runtime);
    errdefer allocator.free(runtime_copy);
    return .{
        .id = id_copy,
        .name = name_copy,
        .tenant_id = tenant_copy,
        .status = status_copy,
        .runtime = runtime_copy,
        .created_at = created_at,
    };
}

pub const Store = struct {
    allocator: std.mem.Allocator,
    // Blocking lock built on std.atomic.Mutex + Thread.yield: neither Zig
    // version this repo builds with exposes a portable blocking Mutex
    // (std.Thread.Mutex is gone, std.Io.Mutex needs an Io instance), and
    // the critical sections here are short JSON renders.
    mutex: StoreLock = .{},
    // Serializes whole snapshot publications (toJSON + file write +
    // rename, owned by main.zig) so two handlers can never publish out
    // of order or share one truncating tmp file. Separate from `mutex`:
    // toJSON takes `mutex` internally, and no path holding `mutex` ever
    // waits on this lock, so the order persist -> store cannot invert.
    persist_mutex: StoreLock = .{},
    sandboxes: std.array_list.Managed(Sandbox),
    next_id: u64 = 1,
    // Monotonic count of in-memory mutations (create/delete/restore),
    // incremented inside the `mutex` critical section of each. beginSnapshot
    // stamps every snapshot with the count it reflects; the publisher only
    // writes snapshots that are still the newest (see staleSnapshot).
    mutations: u64 = 0,
    // Highest mutation sequence known to be durable on disk. Guarded by
    // persist_mutex, never read or written under `mutex` alone.
    persisted_seq: u64 = 0,

    pub fn init(allocator: std.mem.Allocator) Store {
        return .{
            .allocator = allocator,
            .sandboxes = std.array_list.Managed(Sandbox).init(allocator),
        };
    }

    pub fn deinit(self: *Store) void {
        for (self.sandboxes.items) |rec| freeRecordFields(self.allocator, rec);
        self.sandboxes.deinit();
    }

    /// lockPersist/unlockPersist serialize snapshot publication; see the
    /// persist_mutex field. main.zig holds it across beginSnapshot's file
    /// write + rename and releases it before answering the client.
    pub fn lockPersist(self: *Store) void {
        self.persist_mutex.lock();
    }

    pub fn unlockPersist(self: *Store) void {
        self.persist_mutex.unlock();
    }

    /// create registers a sandbox and returns its id (a caller-owned copy
    /// allocated with the store's allocator; the store keeps its own copy
    /// and frees it in deinit). Ids are sequential (`sb-000001`, ...)
    /// and monotonic across restarts via the persisted nextId counter.
    pub fn create(self: *Store, name: []const u8, tenant_id: []const u8, now_secs: i64) ![]const u8 {
        self.mutex.lock();
        defer self.mutex.unlock();

        // Overflow guard: next_id must never wrap (a wrapped id would
        // collide with a caller still holding the old one).
        const next_id = try std.math.add(u64, self.next_id, 1);
        const id = try std.fmt.allocPrint(self.allocator, "sb-{d:0>6}", .{self.next_id});
        // Temp formatting result: rec.id and the returned id_copy are own
        // dupes, so this is freed on every path (errdefer would leak it on
        // success).
        defer self.allocator.free(id);
        const rec = try dupeRecord(self.allocator, id, name, tenant_id, status_registered, default_runtime, now_secs);
        // On append failure the errdefers above free rec's fields; after a
        // successful append the fields are store-owned.
        errdefer freeRecordFields(self.allocator, rec);
        // Caller-owned copy: the record keeps its own id, so the returned
        // slice must not alias store-owned memory.
        const id_copy = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(id_copy);
        try self.sandboxes.append(rec);
        self.next_id = next_id;
        self.mutations += 1;
        return id_copy;
    }

    /// delete removes a record by id; returns false when absent.
    pub fn delete(self: *Store, id: []const u8) !bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.sandboxes.items, 0..) |rec, i| {
            if (std.mem.eql(u8, rec.id, id)) {
                _ = self.sandboxes.orderedRemove(i);
                freeRecordFields(self.allocator, rec);
                self.mutations += 1;
                return true;
            }
        }
        return false;
    }

    /// getCopy returns a deep copy of one record (caller frees it with
    /// freeRecordFields), or null when the id is unknown. api.zig snapshots
    /// a record before deleting it so a failed commit can be rolled back.
    pub fn getCopy(self: *Store, id: []const u8) !?Sandbox {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.sandboxes.items) |rec| {
            if (std.mem.eql(u8, rec.id, id)) {
                return try dupeRecord(self.allocator, rec.id, rec.name, rec.tenant_id, rec.status, rec.runtime, rec.created_at);
            }
        }
        return null;
    }

    /// restore re-inserts a record previously captured with getCopy,
    /// taking ownership of its strings in all cases: on failure they are
    /// freed here. Used to roll back a delete whose persistence failed.
    pub fn restore(self: *Store, rec: Sandbox) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        errdefer freeRecordFields(self.allocator, rec);
        try self.sandboxes.append(rec);
        self.mutations += 1;
    }

    /// listJSON renders the sandbox collection (`{"sandboxes":[...]}`).
    pub fn listJSON(self: *Store, allocator: std.mem.Allocator) ![]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        var out = std.array_list.Managed(u8).init(allocator);
        errdefer out.deinit();
        try out.appendSlice("{\"sandboxes\":[");
        for (self.sandboxes.items, 0..) |rec, i| {
            if (i > 0) try out.append(',');
            try appendRecordJSON(&out, rec);
        }
        try out.appendSlice("]}");
        return out.toOwnedSlice();
    }

    /// getJSON renders one record, or null when the id is unknown.
    pub fn getJSON(self: *Store, allocator: std.mem.Allocator, id: []const u8) !?[]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.sandboxes.items) |rec| {
            if (std.mem.eql(u8, rec.id, id)) {
                var out = std.array_list.Managed(u8).init(allocator);
                errdefer out.deinit();
                try appendRecordJSON(&out, rec);
                return try out.toOwnedSlice();
            }
        }
        return null;
    }

    /// listHTML renders the fleet index page (KIP-35 D2: a thin index —
    /// sandbox list + links into each sandbox's workbench, which the core
    /// service will proxy once Spike B lands).
    pub fn listHTML(self: *Store, allocator: std.mem.Allocator) ![]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        var out = std.array_list.Managed(u8).init(allocator);
        errdefer out.deinit();
        try out.appendSlice("<!doctype html><html><head><title>k8e-sandbox</title></head><body>" ++
            "<h1>k8e-sandbox core</h1>" ++
            "<p>Fleet index (KIP-35 Phase 0 skeleton). Create and manage sandboxes " ++
            "through the SandboxService API; this page lists what the core service " ++
            "has registered.</p>" ++
            "<table border=\"1\"><tr><th>id</th><th>name</th><th>tenant</th><th>status</th>" ++
            "<th>runtime</th><th>created (unix)</th><th>workbench</th></tr>");
        for (self.sandboxes.items) |rec| {
            var num_buf: [32]u8 = undefined;
            const created = std.fmt.bufPrint(&num_buf, "{d}", .{rec.created_at}) catch unreachable;
            try out.appendSlice("<tr><td>");
            try appendHtmlEscaped(&out, rec.id);
            try out.appendSlice("</td><td>");
            try appendHtmlEscaped(&out, rec.name);
            try out.appendSlice("</td><td>");
            try appendHtmlEscaped(&out, rec.tenant_id);
            try out.appendSlice("</td><td>");
            try appendHtmlEscaped(&out, rec.status);
            try out.appendSlice("</td><td>");
            try appendHtmlEscaped(&out, rec.runtime);
            try out.appendSlice("</td><td>");
            try out.appendSlice(created);
            try out.appendSlice("</td><td><a href=\"/w/");
            try appendHtmlEscaped(&out, rec.id);
            try out.appendSlice("/\">workbench</a></td></tr>");
        }
        try out.appendSlice("</table></body></html>");
        return out.toOwnedSlice();
    }

    /// toJSON renders the full persisted state (state file content).
    pub fn toJSON(self: *Store, allocator: std.mem.Allocator) ![]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.renderStateJSON(allocator);
    }

    /// beginSnapshot renders the current state and stamps it with the
    /// mutation sequence it reflects. Pair with staleSnapshot/markPersisted
    /// under lockPersist for an ordered commit (see persistStore in
    /// main.zig).
    pub fn beginSnapshot(self: *Store, allocator: std.mem.Allocator) !Snapshot {
        self.mutex.lock();
        defer self.mutex.unlock();
        return .{ .bytes = try self.renderStateJSON(allocator), .seq = self.mutations };
    }

    /// staleSnapshot reports whether a newer snapshot has already been
    /// published (caller holds the persist lock). Writing an older one
    /// would regress the file: e.g. a create's snapshot published after a
    /// concurrent delete's would resurrect the deleted record.
    pub fn staleSnapshot(self: *Store, seq: u64) bool {
        return seq <= self.persisted_seq;
    }

    /// markPersisted records the sequence now durable on disk (caller
    /// holds the persist lock). Call only after the file write succeeded.
    pub fn markPersisted(self: *Store, seq: u64) void {
        self.persisted_seq = seq;
    }

    /// renderStateJSON renders the state file content; caller holds `mutex`.
    fn renderStateJSON(self: *Store, allocator: std.mem.Allocator) ![]u8 {
        var out = std.array_list.Managed(u8).init(allocator);
        errdefer out.deinit();
        var num_buf: [32]u8 = undefined;
        const next = std.fmt.bufPrint(&num_buf, "{d}", .{self.next_id}) catch unreachable;
        try out.appendSlice("{\"nextId\":");
        try out.appendSlice(next);
        try out.appendSlice(",\"sandboxes\":[");
        for (self.sandboxes.items, 0..) |rec, i| {
            if (i > 0) try out.append(',');
            try appendRecordJSON(&out, rec);
        }
        try out.appendSlice("]}");
        return out.toOwnedSlice();
    }

    /// fromJSON rebuilds a store from persisted state bytes. The store takes
    /// ownership of duplicated record strings; the caller keeps `bytes`.
    pub fn fromJSON(allocator: std.mem.Allocator, bytes: []const u8) !Store {
        var store = Store.init(allocator);
        errdefer store.deinit();
        const parsed = std.json.parseFromSlice(StateJSON, allocator, bytes, .{ .ignore_unknown_fields = true }) catch {
            return error.MalformedState;
        };
        defer parsed.deinit();
        var min_next: u64 = 1;
        for (parsed.value.sandboxes) |rec| {
            const owned = try dupeRecord(store.allocator, rec.id, rec.name, rec.tenantId, rec.status, rec.runtime, rec.createdAt);
            // On append failure the record is not store-owned yet, so we
            // free it here; on success store.deinit owns the fields.
            store.sandboxes.append(owned) catch |err| {
                freeRecordFields(store.allocator, owned);
                return err;
            };
            // Keep the id counter ahead of every restored sequential id,
            // even when the persisted counter is missing or stale (a
            // hand-edited or legacy file), so create() can never reuse an
            // id a caller still holds. A larger persisted counter wins,
            // preserving ids of records deleted before the restart.
            if (sequentialIdNumber(rec.id)) |n| {
                // A sequential id at the top of the u64 range cannot have a
                // successor — the state is inconsistent, refuse to load.
                min_next = @max(min_next, std.math.add(u64, n, 1) catch return error.MalformedState);
            }
        }
        store.next_id = @max(@max(1, parsed.value.nextId), min_next);
        return store;
    }
};

/// sequentialIdNumber extracts N from an `sb-NNNNNN` id, or null for
/// ids outside the sequential space (legacy/hand-written records).
fn sequentialIdNumber(id: []const u8) ?u64 {
    if (!std.mem.startsWith(u8, id, "sb-")) return null;
    const digits = id["sb-".len..];
    if (digits.len == 0) return null;
    return std.fmt.parseInt(u64, digits, 10) catch null;
}

fn appendRecordJSON(out: *std.array_list.Managed(u8), rec: Sandbox) !void {
    var num_buf: [32]u8 = undefined;
    const created = std.fmt.bufPrint(&num_buf, "{d}", .{rec.created_at}) catch unreachable;
    try out.appendSlice("{\"id\":\"");
    try appendEscapedJSON(out, rec.id);
    try out.appendSlice("\",\"name\":\"");
    try appendEscapedJSON(out, rec.name);
    try out.appendSlice("\",\"tenantId\":\"");
    try appendEscapedJSON(out, rec.tenant_id);
    try out.appendSlice("\",\"status\":\"");
    try appendEscapedJSON(out, rec.status);
    try out.appendSlice("\",\"runtime\":\"");
    try appendEscapedJSON(out, rec.runtime);
    try out.appendSlice("\",\"createdAt\":");
    try out.appendSlice(created);
    try out.appendSlice("}");
}

/// appendEscapedJSON appends `s` as the inside of a JSON string literal
/// (quotes, backslashes, and control characters escaped).
fn appendEscapedJSON(out: *std.array_list.Managed(u8), s: []const u8) !void {
    var num_buf: [8]u8 = undefined;
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice("\\\""),
            '\\' => try out.appendSlice("\\\\"),
            '\n' => try out.appendSlice("\\n"),
            '\r' => try out.appendSlice("\\r"),
            '\t' => try out.appendSlice("\\t"),
            else => {
                if (c < 0x20) {
                    const hex = std.fmt.bufPrint(&num_buf, "\\u{x:0>4}", .{c}) catch unreachable;
                    try out.appendSlice(hex);
                } else {
                    try out.append(c);
                }
            },
        }
    }
}

/// appendHtmlEscaped appends `s` with `&`, `<`, `>` escaped for element
/// content in the fleet index page.
fn appendHtmlEscaped(out: *std.array_list.Managed(u8), s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '&' => try out.appendSlice("&amp;"),
            '<' => try out.appendSlice("&lt;"),
            '>' => try out.appendSlice("&gt;"),
            else => try out.append(c),
        }
    }
}
