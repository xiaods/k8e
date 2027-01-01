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

pub const worker_ready = "ready";
pub const actor_running = "running";
pub const actor_sleeping = "sleeping";
/// Transient status while runsc restore is mid-flight: the slot on the
/// target Worker is already held (the tally counts waking Actors), and
/// the Actor is neither sleepable nor wakeable until the route commits
/// (or rolls back to sleeping). A crash in the window leaves the record
/// waking on disk; the recovery path is deletion (stop is tolerant).
pub const actor_waking = "waking";

pub const ActorTransition = enum { missing, wrong_state, transitioned };

/// The lifecycle-relevant state of one Actor, for pre-flight validation
/// before any runsc invocation.
pub const ActorState = enum { missing, running, sleeping, waking, other };

/// Worker is a logical sandbox runtime with finite capacity for running
/// Actors (roadmap pillar 1: the WorkerPool is warm compute; Actors hold
/// state). The real containerd/runsc Worker lands with the Spike-A
/// follow-up; this prototype carries the scheduling state.
pub const Worker = struct {
    id: []const u8,
    status: []const u8,
    capacity: u32,
    created_at: i64,
};

/// Actor is the stateful scheduling unit: a session bound to a Worker
/// while running, released from compute when sleeping (checkpoint saved,
/// see Spike C). Sleeping Actors resume on ANY Worker with free capacity
/// — the assignment is not sticky.
pub const Actor = struct {
    id: []const u8,
    worker_id: []const u8,
    status: []const u8,
    tenant_id: []const u8,
    name: []const u8,
    /// Where the Worker stored the checkpoint while sleeping; "" while
    /// running. The prototype records the canonical path; producing the
    /// file is the Worker's job (runsc checkpoint, Spike C).
    checkpoint_ref: []const u8,
    created_at: i64,
    last_transition_at: i64,
};

const WorkerJSON = struct {
    id: []const u8,
    status: []const u8 = worker_ready,
    capacity: u32 = 1,
    createdAt: i64 = 0,
};

/// A task assignment (KIP-35 Phase 1): one goal handed to an Actor's
/// embedded workbench. The ledger is the core service's record; the
/// workbench's own goal state is the source of truth for execution —
/// the ledger's status tracks what the core service last observed
/// through the /w/{id}/ proxy.
pub const Task = struct {
    id: []const u8,
    actor_id: []const u8,
    goal_text: []const u8,
    /// dispatched (forwarded to the workbench) / accepted (workbench
    /// acknowledged) / failed (the proxy could not deliver it). The
    /// workbench's execution state (running/verified) is observed, not
    /// owned, by this ledger.
    status: []const u8,
    created_at: i64,
    updated_at: i64,
};

pub const task_dispatched = "dispatched";
pub const task_accepted = "accepted";
pub const task_failed = "failed";

const TaskJSON = struct {
    id: []const u8,
    actorId: []const u8,
    goalText: []const u8,
    status: []const u8,
    createdAt: i64 = 0,
    updatedAt: i64 = 0,
};

const ActorJSON = struct {
    id: []const u8,
    workerId: []const u8 = "",
    status: []const u8 = actor_running,
    tenantId: []const u8 = "",
    name: []const u8 = "",
    checkpointRef: []const u8 = "",
    createdAt: i64 = 0,
    lastTransitionAt: i64 = 0,
};

const StateJSON = struct {
    nextId: u64 = 1,
    nextWorkerId: u64 = 1,
    nextActorId: u64 = 1,
    nextTaskId: u64 = 1,
    sandboxes: []RecordJSON = &.{},
    workers: []WorkerJSON = &.{},
    actors: []ActorJSON = &.{},
    tasks: []TaskJSON = &.{},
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

/// Number of striped per-Actor lifecycle gates (see Store.gates).
const gate_count = 16;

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

/// freeWorkerFields releases the two owned strings of a Worker.
pub fn freeWorkerFields(allocator: std.mem.Allocator, rec: Worker) void {
    allocator.free(rec.id);
    allocator.free(rec.status);
}

/// freeActorFields releases the six owned strings of an Actor.
pub fn freeTaskFields(allocator: std.mem.Allocator, rec: Task) void {
    allocator.free(rec.id);
    allocator.free(rec.actor_id);
    allocator.free(rec.goal_text);
    allocator.free(rec.status);
}

/// Appends one Task's JSON (the Actor-scoped list rendering).
fn appendTaskJSON(out: *std.array_list.Managed(u8), rec: Task) !void {
    var c_buf: [32]u8 = undefined;
    const created = std.fmt.bufPrint(&c_buf, "{d}", .{rec.created_at}) catch unreachable;
    var u_buf: [32]u8 = undefined;
    const updated = std.fmt.bufPrint(&u_buf, "{d}", .{rec.updated_at}) catch unreachable;
    try out.appendSlice("{\"id\":\"");
    try appendEscapedJSON(out, rec.id);
    try out.appendSlice("\",\"actorId\":\"");
    try appendEscapedJSON(out, rec.actor_id);
    try out.appendSlice("\",\"goalText\":\"");
    try appendEscapedJSON(out, rec.goal_text);
    try out.appendSlice("\",\"status\":\"");
    try appendEscapedJSON(out, rec.status);
    try out.appendSlice("\",\"createdAt\":");
    try out.appendSlice(created);
    try out.appendSlice(",\"updatedAt\":");
    try out.appendSlice(updated);
    try out.appendSlice("}");
}

pub fn freeActorFields(allocator: std.mem.Allocator, rec: Actor) void {
    allocator.free(rec.id);
    allocator.free(rec.worker_id);
    allocator.free(rec.status);
    allocator.free(rec.tenant_id);
    allocator.free(rec.name);
    allocator.free(rec.checkpoint_ref);
}

/// dupeActor deep-copies every string field of an Actor.
fn dupeActor(
    allocator: std.mem.Allocator,
    id: []const u8,
    worker_id: []const u8,
    status: []const u8,
    tenant_id: []const u8,
    name: []const u8,
    checkpoint_ref: []const u8,
    created_at: i64,
    last_transition_at: i64,
) !Actor {
    const id_copy = try allocator.dupe(u8, id);
    errdefer allocator.free(id_copy);
    const worker_copy = try allocator.dupe(u8, worker_id);
    errdefer allocator.free(worker_copy);
    const status_copy = try allocator.dupe(u8, status);
    errdefer allocator.free(status_copy);
    const tenant_copy = try allocator.dupe(u8, tenant_id);
    errdefer allocator.free(tenant_copy);
    const name_copy = try allocator.dupe(u8, name);
    errdefer allocator.free(name_copy);
    const ckpt_copy = try allocator.dupe(u8, checkpoint_ref);
    errdefer allocator.free(ckpt_copy);
    return .{
        .id = id_copy,
        .worker_id = worker_copy,
        .status = status_copy,
        .tenant_id = tenant_copy,
        .name = name_copy,
        .checkpoint_ref = ckpt_copy,
        .created_at = created_at,
        .last_transition_at = last_transition_at,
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
    workers: std.array_list.Managed(Worker),
    actors: std.array_list.Managed(Actor),
    tasks: std.array_list.Managed(Task),
    next_id: u64 = 1,
    next_worker_id: u64 = 1,
    next_actor_id: u64 = 1,
    next_task_id: u64 = 1,
    // Monotonic count of in-memory mutations (create/delete/restore),
    // incremented inside the `mutex` critical section of each. beginSnapshot
    // stamps every snapshot with the count it reflects; the publisher only
    // writes snapshots that are still the newest (see staleSnapshot).
    mutations: u64 = 0,
    // Highest mutation sequence known to be durable on disk. Guarded by
    // persist_mutex, never read or written under `mutex` alone.
    persisted_seq: u64 = 0,
    // Per-Actor lifecycle gates, striped by actor id: lockActor(id)
    // serializes the whole lifecycle operation (validation, runsc effect,
    // store commit) for one Actor so concurrent requests cannot interleave
    // — e.g. a delete racing a create must never leave a started sandbox
    // whose record is already gone. Striped (not per-id map) so the table
    // is bounded and never needs cleanup; two ids colliding on a stripe
    // simply take turns.
    gates: [gate_count]StoreLock = @splat(.{}),

    pub fn init(allocator: std.mem.Allocator) Store {
        return .{
            .allocator = allocator,
            .sandboxes = std.array_list.Managed(Sandbox).init(allocator),
            .workers = std.array_list.Managed(Worker).init(allocator),
            .actors = std.array_list.Managed(Actor).init(allocator),
            .tasks = std.array_list.Managed(Task).init(allocator),
            .next_actor_id = 1,
            .next_task_id = 1,
            // gates default to @splat(.{}) (each stripe StoreLock's own
            // .unlocked default).
        };
    }

    pub fn deinit(self: *Store) void {
        for (self.sandboxes.items) |rec| freeRecordFields(self.allocator, rec);
        self.sandboxes.deinit();
        for (self.tasks.items) |rec| freeTaskFields(self.allocator, rec);
        self.tasks.deinit();
        for (self.workers.items) |rec| freeWorkerFields(self.allocator, rec);
        self.workers.deinit();
        for (self.actors.items) |rec| freeActorFields(self.allocator, rec);
        self.actors.deinit();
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

    /// lockActor/unlockActor bracket one Actor's lifecycle operation
    /// (create's runtime phase, sleep, wake, delete): the gate is held
    /// across validation, the runsc effect, and the store commit, so
    /// concurrent lifecycle requests for the same Actor serialize instead
    /// of interleaving. Never acquired inside `mutex` or persist_mutex.
    pub fn lockActor(self: *Store, id: []const u8) void {
        self.gates[gateIndex(id)].lock();
    }

    pub fn unlockActor(self: *Store, id: []const u8) void {
        self.gates[gateIndex(id)].unlock();
    }

    fn gateIndex(id: []const u8) usize {
        var sum: usize = 0;
        for (id) |b| sum +%= b;
        return sum % gate_count;
    }

    /// The lifecycle-relevant state of one Actor (no allocation): for
    /// pre-flight validation before any runsc invocation, and for the
    /// create path's re-validation under its gate.
    /// One row of the Actor inventory for reconciliation: the id and the
    /// status string the store holds. Owned by the caller.
    pub const ActorStatus = struct { id: []const u8, status: []const u8 };

    /// Snapshots every Actor's (id, status) under one mutex hold, so
    /// reconciliation sees a consistent inventory instead of reading
    /// mid-transition. Caller owns each row's strings.
    pub fn actorStatuses(self: *Store, allocator: std.mem.Allocator) ![]ActorStatus {
        self.mutex.lock();
        defer self.mutex.unlock();
        const rows = try allocator.alloc(ActorStatus, self.actors.items.len);
        var copied: usize = 0;
        errdefer {
            for (rows[0..copied]) |row| {
                allocator.free(row.id);
                allocator.free(row.status);
            }
            allocator.free(rows);
        }
        for (self.actors.items) |rec| {
            // Duplicate the id first with its own cleanup, then the
            // status: a failure in the second copy must release the
            // first, which neither the errdefer above (rows[copied] is
            // not assigned yet) nor the caller can reach.
            const id_dup = try allocator.dupe(u8, rec.id);
            errdefer allocator.free(id_dup);
            const status_dup = try allocator.dupe(u8, rec.status);
            errdefer allocator.free(status_dup);
            rows[copied] = .{ .id = id_dup, .status = status_dup };
            copied += 1;
        }
        return rows;
    }

    /// Frees an actorStatuses snapshot.
    pub fn freeActorStatuses(allocator: std.mem.Allocator, rows: []ActorStatus) void {
        for (rows) |row| {
            allocator.free(row.id);
            allocator.free(row.status);
        }
        allocator.free(rows);
    }

    /// Whether the Actor exists and is bound to a tenant. Tenantless
    /// records are warm-pool Actors awaiting claim: no tenant owns
    /// their sandbox yet, so tenant-facing traffic (the workbench
    /// proxy) must not be admitted to them before the claim binds.
    pub fn actorAssigned(self: *Store, id: []const u8) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.actors.items) |rec| {
            if (std.mem.eql(u8, rec.id, id)) return rec.tenant_id.len > 0;
        }
        return false;
    }

    pub fn actorState(self: *Store, id: []const u8) ActorState {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.actors.items) |rec| {
            if (!std.mem.eql(u8, rec.id, id)) continue;
            if (std.mem.eql(u8, rec.status, actor_running)) return .running;
            if (std.mem.eql(u8, rec.status, actor_sleeping)) return .sleeping;
            if (std.mem.eql(u8, rec.status, actor_waking)) return .waking;
            return .other;
        }
        return .missing;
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

    // ── Actor/Worker scheduling (roadmap pillar 1, minimal prototype) ──

    /// createWorker registers a logical sandbox runtime with room for
    /// `capacity` running Actors. Returns the caller-owned id.
    pub fn createWorker(self: *Store, capacity: u32, now_secs: i64) ![]const u8 {
        self.mutex.lock();
        defer self.mutex.unlock();

        const next_id = try std.math.add(u64, self.next_worker_id, 1);
        const id = try std.fmt.allocPrint(self.allocator, "wk-{d:0>6}", .{self.next_worker_id});
        defer self.allocator.free(id);
        // Duplicate the fields with a scoped errdefer each: a failure in
        // the status copy must release the id copy, which the record-level
        // cleanup below cannot reach yet.
        const rec = blk: {
            const id_dup = try self.allocator.dupe(u8, id);
            errdefer self.allocator.free(id_dup);
            const status_dup = try self.allocator.dupe(u8, worker_ready);
            errdefer self.allocator.free(status_dup);
            break :blk Worker{
                .id = id_dup,
                .status = status_dup,
                .capacity = capacity,
                .created_at = now_secs,
            };
        };
        errdefer freeWorkerFields(self.allocator, rec);
        const id_copy = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(id_copy);
        try self.workers.append(rec);
        self.next_worker_id = next_id;
        self.mutations += 1;
        return id_copy;
    }

    /// deleteWorker removes a Worker; error.WorkerHasActors when Actors
    /// are still assigned to it (re-schedule or sleep them first).
    pub fn deleteWorker(self: *Store, id: []const u8) !bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.workers.items, 0..) |rec, i| {
            if (std.mem.eql(u8, rec.id, id)) {
                if (try self.runningActorCountLocked(id) > 0) return error.WorkerHasActors;
                _ = self.workers.orderedRemove(i);
                freeWorkerFields(self.allocator, rec);
                self.mutations += 1;
                return true;
            }
        }
        return false;
    }

    /// runningActorCountLocked counts Actors occupying a Worker's capacity
    /// (running, plus waking — a restore in flight already holds its
    /// slot); caller holds `mutex`. Single-worker checks (deleteWorker)
    /// use this directly; multi-worker passes build a tally instead.
    fn runningActorCountLocked(self: *Store, worker_id: []const u8) !u32 {
        var count: u32 = 0;
        for (self.actors.items) |rec| {
            if (!std.mem.eql(u8, rec.worker_id, worker_id)) continue;
            if (occupiesCapacity(rec.status)) count += 1;
        }
        return count;
    }

    /// runningCountTally builds one worker_id -> capacity-holding Actor
    /// count (running and waking) map for a pass, so scheduling and
    /// rendering look up counts instead of rescanning the whole Actor
    /// collection per Worker. Caller holds `mutex`; the caller owns (and
    /// must deinit) the returned map.
    fn runningCountTally(self: *Store, allocator: std.mem.Allocator) !std.StringHashMap(u32) {
        var tally = std.StringHashMap(u32).init(allocator);
        errdefer tally.deinit();
        for (self.actors.items) |rec| {
            if (!occupiesCapacity(rec.status)) continue;
            const gop = try tally.getOrPut(rec.worker_id);
            if (!gop.found_existing) gop.value_ptr.* = 0;
            gop.value_ptr.* += 1;
        }
        return tally;
    }

    /// A status occupies Worker capacity while the sandbox is running or
    /// being restored into it (waking): the checkpoint-sleeping Actor has
    /// released its slot.
    fn occupiesCapacity(status: []const u8) bool {
        return std.mem.eql(u8, status, actor_running) or std.mem.eql(u8, status, actor_waking);
    }

    /// scheduleActor picks the ready Worker with the most free capacity
    /// (spread load; "resume on any available Worker" per KIP-35 D1) and
    /// registers a running Actor on it. error.NoCapacity when every
    /// Worker is full (or none exist).
    pub fn scheduleActor(self: *Store, tenant_id: []const u8, name: []const u8, now_secs: i64) !struct { id: []const u8, worker_id: []const u8 } {
        self.mutex.lock();
        defer self.mutex.unlock();

        // One Actor scan for the whole pass: per-Worker counts come from
        // the tally instead of rescanning the collection per Worker.
        var tally = try self.runningCountTally(self.allocator);
        defer tally.deinit();
        var best: ?*Worker = null;
        var best_free: u32 = 0;
        for (self.workers.items) |*w| {
            if (!std.mem.eql(u8, w.status, worker_ready)) continue;
            const running = tally.get(w.id) orelse 0;
            if (running >= w.capacity) continue;
            const free = w.capacity - running;
            if (best == null or free > best_free) {
                best = w;
                best_free = free;
            }
        }
        const worker = best orelse return error.NoCapacity;

        const next_id = try std.math.add(u64, self.next_actor_id, 1);
        const id = try std.fmt.allocPrint(self.allocator, "ac-{d:0>6}", .{self.next_actor_id});
        defer self.allocator.free(id);
        const rec = try dupeActor(self.allocator, id, worker.id, actor_running, tenant_id, name, "", now_secs, now_secs);
        errdefer freeActorFields(self.allocator, rec);
        // Both returned ids are duplicated BEFORE the append: after it the
        // record's fields belong to the store, and a failed allocation past
        // that point would run this errdefer against memory the store also
        // owns (the Actor would linger with freed fields).
        const id_copy = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(id_copy);
        const worker_id_copy = try self.allocator.dupe(u8, worker.id);
        errdefer self.allocator.free(worker_id_copy);
        try self.actors.append(rec);
        self.next_actor_id = next_id;
        self.mutations += 1;
        return .{ .id = id_copy, .worker_id = worker_id_copy };
    }

    /// A prepared sleeping transition: both replacement fields allocated
    /// up front (reserveSleep), so the commit after runsc checkpoint
    /// cannot fail on allocation and leave a stopped sandbox marked
    /// running. The reservation owns its strings until commit consumes
    /// them (or deinit releases them).
    pub const SleepReservation = struct {
        status: []const u8 = "",
        checkpoint: []const u8 = "",

        pub fn deinit(self: *SleepReservation, allocator: std.mem.Allocator) void {
            if (self.status.len > 0) allocator.free(self.status);
            if (self.checkpoint.len > 0) allocator.free(self.checkpoint);
            self.status = "";
            self.checkpoint = "";
        }
    };

    pub const SleepPrep = union(enum) { missing, wrong_state, reserved: SleepReservation };

    /// reserveSleep validates that the Actor is running and allocates
    /// every replacement field of the sleeping transition, without
    /// touching the record: the caller runs runsc checkpoint between this
    /// and commitSleep, and a failed checkpoint must leave the Actor
    // running with nothing half-prepared.
    pub fn reserveSleep(self: *Store, id: []const u8) !SleepPrep {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.actors.items) |rec| {
            if (!std.mem.eql(u8, rec.id, id)) continue;
            if (!std.mem.eql(u8, rec.status, actor_running)) return .wrong_state;
            const ckpt = try std.fmt.allocPrint(self.allocator, "/var/lib/k8e-sandbox/checkpoints/{s}.state", .{id});
            errdefer self.allocator.free(ckpt);
            const status_dup = try self.allocator.dupe(u8, actor_sleeping);
            errdefer self.allocator.free(status_dup);
            return .{ .reserved = .{ .status = status_dup, .checkpoint = ckpt } };
        }
        return .missing;
    }

    /// commitSleep installs a prepared transition: the sandbox is already
    /// checkpointed, so the record claims sleeping with no further
    /// allocation. Returns false only when the Actor vanished between
    /// reserve and commit (the caller releases the reservation). Under
    /// the Actor lifecycle gate the window cannot open; the check stays
    /// defensive.
    pub fn commitSleep(self: *Store, id: []const u8, res: *SleepReservation, now_secs: i64) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.actors.items) |*rec| {
            if (!std.mem.eql(u8, rec.id, id)) continue;
            self.allocator.free(rec.checkpoint_ref);
            rec.checkpoint_ref = res.checkpoint;
            self.allocator.free(rec.status);
            rec.status = res.status;
            res.checkpoint = "";
            res.status = "";
            rec.last_transition_at = now_secs;
            self.mutations += 1;
            return true;
        }
        return false;
    }

    /// sleepActor is the reserve+commit pair with no runtime between them
    /// (the no-runtime path), kept for the store-level tests.
    pub fn sleepActor(self: *Store, id: []const u8, now_secs: i64) !ActorTransition {
        var res = switch (try self.reserveSleep(id)) {
            .missing => return .missing,
            .wrong_state => return .wrong_state,
            .reserved => |r| r,
        };
        defer res.deinit(self.allocator);
        return if (self.commitSleep(id, &res, now_secs)) .transitioned else .missing;
    }

    /// A reserved waking transition: capacity is already held (the record
    /// sits in the transient waking status on the target Worker) and every
    /// replacement field is allocated up front, so commit and rollback
    /// perform no allocation. The reservation owns the moved-out original
    /// fields and the prepared final fields until one side consumes them.
    pub const WakeReservation = struct {
        // Final fields, installed by commit.
        final_status: []const u8 = "",
        final_checkpoint: []const u8 = "",
        // Original fields, re-installed by rollback (or freed by commit).
        original_worker_id: []const u8 = "",
        original_status: []const u8 = "",

        pub fn deinit(self: *WakeReservation, allocator: std.mem.Allocator) void {
            // Commit consumed the finals, rollback consumed the originals;
            // whichever side ran, each side's leftovers are freed here.
            if (self.final_status.len > 0) allocator.free(self.final_status);
            if (self.final_checkpoint.len > 0) allocator.free(self.final_checkpoint);
            if (self.original_worker_id.len > 0) allocator.free(self.original_worker_id);
            if (self.original_status.len > 0) allocator.free(self.original_status);
            self.final_status = "";
            self.final_checkpoint = "";
            self.original_worker_id = "";
            self.original_status = "";
        }
    };

    pub const WakePrep = union(enum) { missing, wrong_state, reserved: WakeReservation };

    /// beginWake reserves Worker capacity and prepares the transition
    /// BEFORE any runsc invocation: the Actor moves to the transient
    /// waking status on the target Worker (its slot is held and no other
    /// scheduling pass can take it), and every replacement field is
    /// allocated. error.NoCapacity when no Worker has room — the check
    /// happens before restore, not after it. A caller that cannot commit
    /// must call rollbackWake (or deinit the reservation).
    pub fn beginWake(self: *Store, id: []const u8, now_secs: i64) !WakePrep {
        self.mutex.lock();
        defer self.mutex.unlock();
        var target: ?*Actor = null;
        for (self.actors.items) |*rec| {
            if (std.mem.eql(u8, rec.id, id)) {
                if (!std.mem.eql(u8, rec.status, actor_sleeping)) return .wrong_state;
                target = rec;
                break;
            }
        }
        const rec = target orelse return .missing;

        // One Actor scan for the whole pass (see scheduleActor).
        var tally = try self.runningCountTally(self.allocator);
        defer tally.deinit();
        var best: ?*Worker = null;
        var best_free: u32 = 0;
        for (self.workers.items) |*w| {
            if (!std.mem.eql(u8, w.status, worker_ready)) continue;
            const running = tally.get(w.id) orelse 0;
            if (running >= w.capacity) continue;
            const free = w.capacity - running;
            if (best == null or free > best_free) {
                best = w;
                best_free = free;
            }
        }
        const worker = best orelse return error.NoCapacity;

        // Prepare every field first: a failure here must leave the
        // sleeping record untouched (nothing has run and no slot is held).
        const worker_id_dup = try self.allocator.dupe(u8, worker.id);
        errdefer self.allocator.free(worker_id_dup);
        const waking_status = try self.allocator.dupe(u8, actor_waking);
        errdefer self.allocator.free(waking_status);
        const final_status = try self.allocator.dupe(u8, actor_running);
        errdefer self.allocator.free(final_status);
        const final_ckpt = try self.allocator.dupe(u8, "");
        errdefer self.allocator.free(final_ckpt);
        // Move the original fields into the reservation before installing
        // the waking state: rollback re-installs exactly these strings.
        const original_worker_id = rec.worker_id;
        const original_status = rec.status;
        // Reserve the slot: the waking status occupies capacity from here
        // on, and the checkpoint_ref stays (runsc restore reads it).
        rec.worker_id = worker_id_dup;
        rec.status = waking_status;
        rec.last_transition_at = now_secs;
        self.mutations += 1;
        return .{ .reserved = .{
            .final_status = final_status,
            .final_checkpoint = final_ckpt,
            .original_worker_id = original_worker_id,
            .original_status = original_status,
        } };
    }

    /// commitWake finishes a successful restore: the record claims
    /// running with an empty checkpoint_ref, without any allocation.
    pub fn commitWake(self: *Store, id: []const u8, res: *WakeReservation) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.actors.items) |*rec| {
            if (!std.mem.eql(u8, rec.id, id)) continue;
            self.allocator.free(rec.status);
            rec.status = res.final_status;
            self.allocator.free(rec.checkpoint_ref);
            rec.checkpoint_ref = res.final_checkpoint;
            self.allocator.free(res.original_worker_id);
            self.allocator.free(res.original_status);
            res.final_status = "";
            res.final_checkpoint = "";
            res.original_worker_id = "";
            res.original_status = "";
            self.mutations += 1;
            return true;
        }
        return false;
    }

    /// rollbackWake undoes a failed restore: the Actor returns to
    /// sleeping on its original Worker with its checkpoint_ref intact
    /// (it was never cleared), releasing the reserved slot. Like commit,
    /// allocation-free. The transition advances `mutations` like every
    /// other record change so the persist path picks the rolled-back
    /// state up; a crash before the next mutation would otherwise leave
    /// the transient waking status on disk. A missing Actor (deleted
    /// mid-flight, impossible under the lifecycle gate) frees the
    /// reservation instead.
    pub fn rollbackWake(self: *Store, id: []const u8, res: *WakeReservation) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.actors.items) |*rec| {
            if (!std.mem.eql(u8, rec.id, id)) continue;
            self.allocator.free(rec.status);
            rec.status = res.original_status;
            self.allocator.free(rec.worker_id);
            rec.worker_id = res.original_worker_id;
            self.allocator.free(res.final_status);
            self.allocator.free(res.final_checkpoint);
            res.final_status = "";
            res.final_checkpoint = "";
            res.original_status = "";
            res.original_worker_id = "";
            self.mutations += 1;
            return;
        }
        res.deinit(self.allocator);
    }

    /// wakeActor is the begin+commit pair with no runtime between them
    /// (the no-runtime path), kept for the store-level tests.
    pub fn wakeActor(self: *Store, id: []const u8, now_secs: i64) !ActorTransition {
        var res = switch (try self.beginWake(id, now_secs)) {
            .missing => return .missing,
            .wrong_state => return .wrong_state,
            .reserved => |r| r,
        };
        defer res.deinit(self.allocator);
        return if (self.commitWake(id, &res)) .transitioned else .missing;
    }

    /// deleteActor removes an Actor by id; returns false when absent.
    pub fn deleteActor(self: *Store, id: []const u8) !bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.actors.items, 0..) |rec, i| {
            if (std.mem.eql(u8, rec.id, id)) {
                _ = self.actors.orderedRemove(i);
                freeActorFields(self.allocator, rec);
                // Tasks belong to the Actor's assignment history: reclaim
                // them with the Actor so deleted Actors cannot grow the
                // shared snapshot without bound.
                var ti: usize = 0;
                while (ti < self.tasks.items.len) {
                    if (std.mem.eql(u8, self.tasks.items[ti].actor_id, id)) {
                        freeTaskFields(self.allocator, self.tasks.items[ti]);
                        _ = self.tasks.orderedRemove(ti);
                    } else {
                        ti += 1;
                    }
                }
                self.mutations += 1;
                return true;
            }
        }
        return false;
    }

    /// listWorkersJSON renders the Worker collection with live utilization
    /// (`{"workers":[{"id",...,"running":N}]}`).
    pub fn listWorkersJSON(self: *Store, allocator: std.mem.Allocator) ![]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        var tally = try self.runningCountTally(allocator);
        defer tally.deinit();
        var out = std.array_list.Managed(u8).init(allocator);
        errdefer out.deinit();
        try out.appendSlice("{\"workers\":[");
        for (self.workers.items, 0..) |rec, i| {
            if (i > 0) try out.append(',');
            try appendWorkerJSON(&out, rec, tally.get(rec.id) orelse 0);
        }
        try out.appendSlice("]}");
        return out.toOwnedSlice();
    }

    /// getWorkerJSON renders one Worker with utilization, or null.
    pub fn getWorkerJSON(self: *Store, allocator: std.mem.Allocator, id: []const u8) !?[]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.workers.items) |rec| {
            if (std.mem.eql(u8, rec.id, id)) {
                var out = std.array_list.Managed(u8).init(allocator);
                errdefer out.deinit();
                try appendWorkerJSON(&out, rec, try self.runningActorCountLocked(rec.id));
                return try out.toOwnedSlice();
            }
        }
        return null;
    }

    /// The ids of all live Actors (the ledger's authority on which
    /// cluster Pod names correspond to active sessions, for node
    /// takeover). The returned map's keys are allocated by `allocator`;
    /// deinit frees them.
    pub fn activeActorIds(self: *Store, allocator: std.mem.Allocator) !std.StringHashMap(void) {
        self.mutex.lock();
        defer self.mutex.unlock();
        var ids = std.StringHashMap(void).init(allocator);
        errdefer {
            var it = ids.keyIterator();
            while (it.next()) |k| allocator.free(k.*);
            ids.deinit();
        }
        for (self.actors.items) |a| {
            const key = try allocator.dupe(u8, a.id);
            errdefer allocator.free(key);
            try ids.put(key, {});
        }
        return ids;
    }

    /// listActorsJSON renders the Actor collection.
    pub fn listActorsJSON(self: *Store, allocator: std.mem.Allocator) ![]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        var out = std.array_list.Managed(u8).init(allocator);
        errdefer out.deinit();
        try out.appendSlice("{\"actors\":[");
        for (self.actors.items, 0..) |rec, i| {
            if (i > 0) try out.append(',');
            try appendActorJSON(&out, rec);
        }
        try out.appendSlice("]}");
        return out.toOwnedSlice();
    }

    /// getActorCopy returns an owned copy of one Actor record (the warm
    /// pool's inventory scan reads fields the JSON rendering would
    /// re-encode). Caller frees with freeActorFields.
    pub fn getActorCopy(self: *Store, id: []const u8) !?Actor {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.actors.items) |rec| {
            if (std.mem.eql(u8, rec.id, id)) {
                return try dupeActor(self.allocator, rec.id, rec.worker_id, rec.status, rec.tenant_id, rec.name, rec.checkpoint_ref, rec.created_at, rec.last_transition_at);
            }
        }
        return null;
    }

    /// bindActor rebinds an Actor's tenant and name (the warm pool's
    /// claim: a pool-owned, tenant-less warm Actor becomes a tenant's
    /// session). Fails (false) when the id is unknown. The caller holds
    /// the Actor's lifecycle gate.
    pub fn bindActor(self: *Store, id: []const u8, tenant_id: []const u8, name: []const u8, now_secs: i64) !bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.actors.items) |*rec| {
            if (!std.mem.eql(u8, rec.id, id)) continue;
            const tenant_dup = try self.allocator.dupe(u8, tenant_id);
            errdefer self.allocator.free(tenant_dup);
            const name_dup = try self.allocator.dupe(u8, name);
            errdefer self.allocator.free(name_dup);
            self.allocator.free(rec.tenant_id);
            self.allocator.free(rec.name);
            rec.tenant_id = tenant_dup;
            rec.name = name_dup;
            rec.last_transition_at = now_secs;
            self.mutations += 1;
            return true;
        }
        return false;
    }

    /// getActorJSON renders one Actor, or null when the id is unknown.
    pub fn getActorJSON(self: *Store, allocator: std.mem.Allocator, id: []const u8) !?[]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.actors.items) |rec| {
            if (std.mem.eql(u8, rec.id, id)) {
                var out = std.array_list.Managed(u8).init(allocator);
                errdefer out.deinit();
                try appendActorJSON(&out, rec);
                return try out.toOwnedSlice();
            }
        }
        return null;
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
    /// Actor list + links into each Actor's workbench). The rows are
    /// Actors (ac-*), the same id space the /w/{id} route resolves;
    /// sandbox registrations (sb-*) have no Actor and no workbench.
    pub fn listHTML(self: *Store, allocator: std.mem.Allocator) ![]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        var out = std.array_list.Managed(u8).init(allocator);
        errdefer out.deinit();
        try out.appendSlice("<!doctype html><html><head><title>k8e-sandbox</title></head><body>" ++
            "<h1>k8e-sandbox core</h1>" ++
            "<p>Fleet index (KIP-35 Phase 0 skeleton). Schedule Actors " ++
            "through the API; this page lists the Actors the core service " ++
            "has scheduled, with links into their workbenches.</p>" ++
            "<table border=\"1\"><tr><th>id</th><th>name</th><th>tenant</th><th>status</th>" ++
            "<th>worker</th><th>created (unix)</th><th>workbench</th></tr>");
        for (self.actors.items) |rec| {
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
            try appendHtmlEscaped(&out, rec.worker_id);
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
        // One Actor scan for the whole snapshot instead of one per Worker
        // (every persisted mutation pays for this render).
        var tally = try self.runningCountTally(allocator);
        defer tally.deinit();
        var num_buf: [32]u8 = undefined;
        const next = std.fmt.bufPrint(&num_buf, "{d}", .{self.next_id}) catch unreachable;
        var nw_buf: [32]u8 = undefined;
        const next_w = std.fmt.bufPrint(&nw_buf, "{d}", .{self.next_worker_id}) catch unreachable;
        var na_buf: [32]u8 = undefined;
        const next_a = std.fmt.bufPrint(&na_buf, "{d}", .{self.next_actor_id}) catch unreachable;
        try out.appendSlice("{\"nextId\":");
        try out.appendSlice(next);
        try out.appendSlice(",\"nextWorkerId\":");
        try out.appendSlice(next_w);
        try out.appendSlice(",\"nextActorId\":");
        try out.appendSlice(next_a);
        var nt_buf: [32]u8 = undefined;
        const next_t = std.fmt.bufPrint(&nt_buf, "{d}", .{self.next_task_id}) catch unreachable;
        try out.appendSlice(",\"nextTaskId\":");
        try out.appendSlice(next_t);
        try out.appendSlice(",\"sandboxes\":[");
        for (self.sandboxes.items, 0..) |rec, i| {
            if (i > 0) try out.append(',');
            try appendRecordJSON(&out, rec);
        }
        try out.appendSlice("],\"workers\":[");
        for (self.workers.items, 0..) |rec, i| {
            if (i > 0) try out.append(',');
            try appendWorkerJSON(&out, rec, tally.get(rec.id) orelse 0);
        }
        try out.appendSlice("],\"actors\":[");
        for (self.actors.items, 0..) |rec, i| {
            if (i > 0) try out.append(',');
            try appendActorJSON(&out, rec);
        }
        try out.appendSlice("],\"tasks\":[");
        for (self.tasks.items, 0..) |rec, i| {
            if (i > 0) try out.append(',');
            try appendTaskJSON(&out, rec);
        }
        try out.appendSlice("]}");
        return out.toOwnedSlice();
    }

    /// setCheckpointRef updates one Actor's checkpoint_ref (the clone
    /// route points the clone at its own copy after the files land).
    /// False when the Actor is unknown.
    pub fn setCheckpointRef(self: *Store, id: []const u8, checkpoint_ref: []const u8, now_secs: i64) !bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.actors.items) |*rec| {
            if (std.mem.eql(u8, rec.id, id)) {
                if (std.mem.eql(u8, rec.checkpoint_ref, checkpoint_ref)) return true;
                const dup = try self.allocator.dupe(u8, checkpoint_ref);
                self.allocator.free(rec.checkpoint_ref);
                rec.checkpoint_ref = dup;
                rec.last_transition_at = now_secs;
                self.mutations += 1;
                return true;
            }
        }
        return false;
    }

    /// cloneActor records a clone of a sleeping Actor: a new running
    /// Actor on a fresh id whose checkpoint_ref points at the clone's
    /// own copy (the caller copies the checkpoint files; the ledger
    /// only records the lineage). The source must be sleeping — a
    /// running Actor has no checkpoint to branch from.
    pub fn cloneActor(self: *Store, source_id: []const u8, tenant_id: []const u8, name: []const u8, clone_checkpoint_ref: []const u8, now_secs: i64) !struct { id: []const u8, worker_id: []const u8 } {
        self.mutex.lock();
        defer self.mutex.unlock();
        var source: ?Actor = null;
        for (self.actors.items) |rec| {
            if (std.mem.eql(u8, rec.id, source_id)) {
                source = rec;
                break;
            }
        }
        const src = source orelse return error.UnknownActor;
        if (!std.mem.eql(u8, src.status, actor_sleeping)) return error.WrongState;
        // The Worker capacity check mirrors scheduleActor's (the clone
        // is a new running Actor consuming a slot).
        var best: ?Worker = null;
        var best_free: i64 = 0;
        for (self.workers.items) |worker| {
            if (!std.mem.eql(u8, worker.status, worker_ready)) continue;
            var running: i64 = 0;
            for (self.actors.items) |rec| {
                if (std.mem.eql(u8, rec.worker_id, worker.id) and std.mem.eql(u8, rec.status, actor_running)) running += 1;
            }
            const free = @as(i64, worker.capacity) - running;
            if (free > best_free or best == null) {
                best_free = free;
                best = worker;
            }
        }
        const worker = best orelse return error.NoCapacity;
        if (best_free <= 0) return error.NoCapacity;

        // The same allocation order scheduleActor documents: dupe every
        // field BEFORE the append, so a failed allocation past that
        // point never runs an errdefer against memory the store also
        // owns (a double free or a lingering record with freed fields).
        const id = try std.fmt.allocPrint(self.allocator, "ac-{d:0>6}", .{self.next_actor_id});
        errdefer self.allocator.free(id);
        const worker_dup = try self.allocator.dupe(u8, worker.id);
        errdefer self.allocator.free(worker_dup);
        const tenant_dup = try self.allocator.dupe(u8, tenant_id);
        errdefer self.allocator.free(tenant_dup);
        const name_dup = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(name_dup);
        const ckpt_dup = try self.allocator.dupe(u8, clone_checkpoint_ref);
        errdefer self.allocator.free(ckpt_dup);
        const status_dup = try self.allocator.dupe(u8, actor_sleeping);
        errdefer self.allocator.free(status_dup);
        const owned = Actor{
            .id = id,
            .worker_id = worker_dup,
            .status = status_dup,
            .tenant_id = tenant_dup,
            .name = name_dup,
            .checkpoint_ref = ckpt_dup,
            .created_at = now_secs,
            .last_transition_at = now_secs,
        };
        try self.actors.append(owned);
        self.next_actor_id += 1;
        self.mutations += 1;
        // The caller gets its own copies (the store owns the record).
        return .{
            .id = try self.allocator.dupe(u8, owned.id),
            .worker_id = try self.allocator.dupe(u8, owned.worker_id),
        };
    }

    /// createTask records one task assignment against an Actor. The
    /// Actor must exist; the task starts as `dispatched` (the caller
    /// upgrades it after the proxy attempt). Caller frees with
    /// freeTaskFields.
    pub fn createTask(self: *Store, actor_id: []const u8, goal_text: []const u8, now_secs: i64) !Task {
        self.mutex.lock();
        defer self.mutex.unlock();
        var exists = false;
        for (self.actors.items) |rec| {
            if (std.mem.eql(u8, rec.id, actor_id)) {
                exists = true;
                break;
            }
        }
        if (!exists) return error.UnknownActor;
        const next_id = try std.math.add(u64, self.next_task_id, 1);
        const id = try std.fmt.allocPrint(self.allocator, "tk-{d}", .{self.next_task_id});
        defer self.allocator.free(id);
        // Duplicate the fields with a scoped errdefer each: a failure in a
        // later copy must release the earlier ones, which the record-level
        // cleanup below cannot reach yet. Once the record is built the
        // record-level errdefer is its sole cleanup owner until append.
        const owned = blk: {
            const id_dup = try self.allocator.dupe(u8, id);
            errdefer self.allocator.free(id_dup);
            const actor_dup = try self.allocator.dupe(u8, actor_id);
            errdefer self.allocator.free(actor_dup);
            const goal_dup = try self.allocator.dupe(u8, goal_text);
            errdefer self.allocator.free(goal_dup);
            const status_dup = try self.allocator.dupe(u8, task_dispatched);
            errdefer self.allocator.free(status_dup);
            break :blk Task{
                .id = id_dup,
                .actor_id = actor_dup,
                .goal_text = goal_dup,
                .status = status_dup,
                .created_at = now_secs,
                .updated_at = now_secs,
            };
        };
        errdefer freeTaskFields(self.allocator, owned);
        try self.tasks.append(owned);
        self.next_task_id = next_id;
        self.mutations += 1;
        return owned;
    }

    /// setTaskStatus updates one task's status (the proxy's dispatch
    /// outcome or an observed workbench state). False when unknown.
    pub fn setTaskStatus(self: *Store, id: []const u8, status: []const u8, now_secs: i64) !bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.tasks.items) |*rec| {
            if (std.mem.eql(u8, rec.id, id)) {
                if (std.mem.eql(u8, rec.status, status)) return true;
                const dup = try self.allocator.dupe(u8, status);
                self.allocator.free(rec.status);
                rec.status = dup;
                rec.updated_at = now_secs;
                self.mutations += 1;
                return true;
            }
        }
        return false;
    }

    /// setPreparedTaskStatus installs a caller-allocated status buffer on
    /// one task without allocating under the store lock. Returns true when
    /// ownership of `status` transferred to the store; false when the task
    /// is unknown or already has that status (the caller keeps `status`).
    pub fn setPreparedTaskStatus(self: *Store, id: []const u8, status: []u8, now_secs: i64) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.tasks.items) |*rec| {
            if (!std.mem.eql(u8, rec.id, id)) continue;
            if (std.mem.eql(u8, rec.status, status)) return false;
            self.allocator.free(rec.status);
            rec.status = status;
            rec.updated_at = now_secs;
            self.mutations += 1;
            return true;
        }
        return false;
    }

    /// listTasksJSON renders the whole ledger (the fleet index — the
    /// operator's cross-Actor view). Caller frees.
    pub fn listTasksJSON(self: *Store, allocator: std.mem.Allocator) ![]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        var out = std.array_list.Managed(u8).init(allocator);
        errdefer out.deinit();
        try out.appendSlice("[");
        for (self.tasks.items, 0..) |rec, i| {
            if (i > 0) try out.append(',');
            try appendTaskJSON(&out, rec);
        }
        try out.appendSlice("]");
        return out.toOwnedSlice();
    }

    /// tasksForActorJSON renders one Actor's task list (newest last).
    /// Caller frees.
    pub fn tasksForActorJSON(self: *Store, allocator: std.mem.Allocator, actor_id: []const u8) ![]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        var out = std.array_list.Managed(u8).init(allocator);
        errdefer out.deinit();
        try out.appendSlice("[");
        var first = true;
        for (self.tasks.items) |rec| {
            if (!std.mem.eql(u8, rec.actor_id, actor_id)) continue;
            if (!first) try out.append(',');
            first = false;
            try appendTaskJSON(&out, rec);
        }
        try out.appendSlice("]");
        return out.toOwnedSlice();
    }

    /// getTaskJSON renders one task of `actor_id`. Caller frees; null when
    /// unknown or when the task belongs to a different Actor.
    pub fn getTaskJSON(self: *Store, allocator: std.mem.Allocator, actor_id: []const u8, id: []const u8) !?[]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.tasks.items) |rec| {
            if (!std.mem.eql(u8, rec.id, id)) continue;
            if (!std.mem.eql(u8, rec.actor_id, actor_id)) return null;
            var out = std.array_list.Managed(u8).init(allocator);
            errdefer out.deinit();
            try appendTaskJSON(&out, rec);
            return try out.toOwnedSlice();
        }
        return null;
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
            min_next = @max(min_next, sequentialIdSuccessor(rec.id, "sb-") orelse 1);
        }
        store.next_id = @max(@max(1, parsed.value.nextId), min_next);

        // Restored-id indexes: duplicate rejection and the running-Actor
        // reference check below need id lookups, and rescanning the
        // growing collections would be quadratic in the snapshot size.
        var worker_ids = std.StringHashMap(void).init(store.allocator);
        defer worker_ids.deinit();
        var min_next_w: u64 = 1;
        for (parsed.value.workers) |rec| {
            // A snapshot with two records sharing an id corrupts every
            // id-addressed operation (delete removes the first, reads
            // still find the second) — reject it outright.
            const gop = try worker_ids.getOrPut(rec.id);
            if (gop.found_existing) return error.MalformedState;
            // Duplicate the fields with a scoped errdefer each: a failure
            // in the status copy must release the id copy, which neither
            // store.deinit() (the Worker was never appended) nor the
            // append-failure cleanup below can reach.
            const owned = blk: {
                const id_dup = try store.allocator.dupe(u8, rec.id);
                errdefer store.allocator.free(id_dup);
                const status_dup = try store.allocator.dupe(u8, rec.status);
                errdefer store.allocator.free(status_dup);
                break :blk Worker{
                    .id = id_dup,
                    .status = status_dup,
                    .capacity = rec.capacity,
                    .created_at = rec.createdAt,
                };
            };
            store.workers.append(owned) catch |err| {
                freeWorkerFields(store.allocator, owned);
                return err;
            };
            min_next_w = @max(min_next_w, sequentialIdSuccessor(rec.id, "wk-") orelse 1);
        }
        store.next_worker_id = @max(@max(1, parsed.value.nextWorkerId), min_next_w);

        var actor_ids = std.StringHashMap(void).init(store.allocator);
        defer actor_ids.deinit();
        var min_next_a: u64 = 1;
        for (parsed.value.actors) |rec| {
            const gop = try actor_ids.getOrPut(rec.id);
            if (gop.found_existing) return error.MalformedState;
            // A running Actor must reference a restored Worker, otherwise
            // it reports running while consuming no slot on any Worker.
            // Sleeping Actors are exempt: their previous Worker may have
            // been deleted after they released its slot.
            if (std.mem.eql(u8, rec.status, actor_running)) {
                if (!worker_ids.contains(rec.workerId)) return error.MalformedState;
            }
            const owned = try dupeActor(store.allocator, rec.id, rec.workerId, rec.status, rec.tenantId, rec.name, rec.checkpointRef, rec.createdAt, rec.lastTransitionAt);
            store.actors.append(owned) catch |err| {
                freeActorFields(store.allocator, owned);
                return err;
            };
            min_next_a = @max(min_next_a, sequentialIdSuccessor(rec.id, "ac-") orelse 1);
        }
        store.next_actor_id = @max(@max(1, parsed.value.nextActorId), min_next_a);

        var task_ids = std.StringHashMap(void).init(store.allocator);
        defer task_ids.deinit();
        var min_next_t: u64 = 1;
        for (parsed.value.tasks) |rec| {
            const gop = try task_ids.getOrPut(rec.id);
            if (gop.found_existing) return error.MalformedState;
            const owned = blk: {
                const id_dup = try store.allocator.dupe(u8, rec.id);
                errdefer store.allocator.free(id_dup);
                const actor_dup = try store.allocator.dupe(u8, rec.actorId);
                errdefer store.allocator.free(actor_dup);
                const goal_dup = try store.allocator.dupe(u8, rec.goalText);
                errdefer store.allocator.free(goal_dup);
                const status_dup = try store.allocator.dupe(u8, rec.status);
                errdefer store.allocator.free(status_dup);
                break :blk Task{
                    .id = id_dup,
                    .actor_id = actor_dup,
                    .goal_text = goal_dup,
                    .status = status_dup,
                    .created_at = rec.createdAt,
                    .updated_at = rec.updatedAt,
                };
            };
            store.tasks.append(owned) catch |err| {
                freeTaskFields(store.allocator, owned);
                return err;
            };
            min_next_t = @max(min_next_t, sequentialIdSuccessor(rec.id, "tk-") orelse 1);
        }
        store.next_task_id = @max(@max(1, parsed.value.nextTaskId), min_next_t);
        return store;
    }
};

/// Returns the next number after a sequential id in this collection.
/// Keep legacy ids and suffixes without a representable successor as
/// records, but leave them out of counter recovery.
fn sequentialIdSuccessor(id: []const u8, prefix: []const u8) ?u64 {
    if (!std.mem.startsWith(u8, id, prefix)) return null;
    const digits = id[prefix.len..];
    for (digits) |digit| {
        if (!std.ascii.isDigit(digit)) return null;
    }
    const n = std.fmt.parseInt(u64, digits, 10) catch return null;
    return std.math.add(u64, n, 1) catch null;
}

/// appendWorkerJSON renders one Worker with its live running-Actor count.
fn appendWorkerJSON(out: *std.array_list.Managed(u8), rec: Worker, running: u32) !void {
    var num_buf: [32]u8 = undefined;
    const created = std.fmt.bufPrint(&num_buf, "{d}", .{rec.created_at}) catch unreachable;
    var cap_buf: [16]u8 = undefined;
    const capacity = std.fmt.bufPrint(&cap_buf, "{d}", .{rec.capacity}) catch unreachable;
    var run_buf: [16]u8 = undefined;
    const running_s = std.fmt.bufPrint(&run_buf, "{d}", .{running}) catch unreachable;
    try out.appendSlice("{\"id\":\"");
    try appendEscapedJSON(out, rec.id);
    try out.appendSlice("\",\"status\":\"");
    try appendEscapedJSON(out, rec.status);
    try out.appendSlice("\",\"capacity\":");
    try out.appendSlice(capacity);
    try out.appendSlice(",\"running\":");
    try out.appendSlice(running_s);
    try out.appendSlice(",\"createdAt\":");
    try out.appendSlice(created);
    try out.appendSlice("}");
}

/// appendActorJSON renders one Actor.
fn appendActorJSON(out: *std.array_list.Managed(u8), rec: Actor) !void {
    var num_buf: [32]u8 = undefined;
    const created = std.fmt.bufPrint(&num_buf, "{d}", .{rec.created_at}) catch unreachable;
    var tr_buf: [32]u8 = undefined;
    const transitioned = std.fmt.bufPrint(&tr_buf, "{d}", .{rec.last_transition_at}) catch unreachable;
    try out.appendSlice("{\"id\":\"");
    try appendEscapedJSON(out, rec.id);
    try out.appendSlice("\",\"workerId\":\"");
    try appendEscapedJSON(out, rec.worker_id);
    try out.appendSlice("\",\"status\":\"");
    try appendEscapedJSON(out, rec.status);
    try out.appendSlice("\",\"tenantId\":\"");
    try appendEscapedJSON(out, rec.tenant_id);
    try out.appendSlice("\",\"name\":\"");
    try appendEscapedJSON(out, rec.name);
    try out.appendSlice("\",\"checkpointRef\":\"");
    try appendEscapedJSON(out, rec.checkpoint_ref);
    try out.appendSlice("\",\"createdAt\":");
    try out.appendSlice(created);
    try out.appendSlice(",\"lastTransitionAt\":");
    try out.appendSlice(transitioned);
    try out.appendSlice("}");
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
pub fn appendEscapedJSON(out: *std.array_list.Managed(u8), s: []const u8) !void {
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
