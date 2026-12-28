const std = @import("std");
const testing = std.testing;
const state = @import("state.zig");

test "create assigns sequential ids and records fields" {
    var store = state.Store.init(testing.allocator);
    defer store.deinit();

    const id1 = try store.create("alpha", "tenant-a", 1000);
    defer testing.allocator.free(id1);
    const id2 = try store.create("beta", "tenant-b", 2000);
    defer testing.allocator.free(id2);

    try testing.expectEqualStrings("sb-000001", id1);
    try testing.expectEqualStrings("sb-000002", id2);

    const record = (try store.getJSON(testing.allocator, id1)).?;
    defer testing.allocator.free(record);
    try testing.expectEqualStrings(
        "{\"id\":\"sb-000001\",\"name\":\"alpha\",\"tenantId\":\"tenant-a\",\"status\":\"registered\",\"runtime\":\"gvisor\",\"createdAt\":1000}",
        record,
    );
}

test "get returns null for unknown id" {
    var store = state.Store.init(testing.allocator);
    defer store.deinit();
    const record = try store.getJSON(testing.allocator, "sb-999999");
    try testing.expect(record == null);
}

test "delete removes the record exactly once" {
    var store = state.Store.init(testing.allocator);
    defer store.deinit();
    const id = try store.create("x", "", 5);
    defer testing.allocator.free(id);

    try testing.expect(try store.delete(id));
    try testing.expect(!try store.delete(id));
    try testing.expect((try store.getJSON(testing.allocator, id)) == null);
}

test "listJSON renders the collection" {
    var store = state.Store.init(testing.allocator);
    defer store.deinit();
    const id = try store.create("only", "t", 7);
    defer testing.allocator.free(id);

    const list = try store.listJSON(testing.allocator);
    defer testing.allocator.free(list);
    try testing.expectEqualStrings(
        "{\"sandboxes\":[{\"id\":\"sb-000001\",\"name\":\"only\",\"tenantId\":\"t\",\"status\":\"registered\",\"runtime\":\"gvisor\",\"createdAt\":7}]}",
        list,
    );
}

test "JSON escapes quotes and control characters in names" {
    var store = state.Store.init(testing.allocator);
    defer store.deinit();
    const id = try store.create("a\"b\\c\nd", "", 1);
    defer testing.allocator.free(id);

    const record = (try store.getJSON(testing.allocator, id)).?;
    defer testing.allocator.free(record);
    try testing.expectEqualStrings(
        "{\"id\":\"sb-000001\",\"name\":\"a\\\"b\\\\c\\nd\",\"tenantId\":\"\",\"status\":\"registered\",\"runtime\":\"gvisor\",\"createdAt\":1}",
        record,
    );

    // The escaped form must round-trip through the JSON parser.
    const state_bytes = try std.fmt.allocPrint(testing.allocator, "{{\"nextId\":2,\"sandboxes\":[{s}]}}", .{record});
    defer testing.allocator.free(state_bytes);
    var restored = try state.Store.fromJSON(testing.allocator, state_bytes);
    defer restored.deinit();
    const again = (try restored.getJSON(testing.allocator, id)).?;
    defer testing.allocator.free(again);
    try testing.expectEqualStrings(record, again);
}

test "toJSON/fromJSON round-trips state including the id counter" {
    var store = state.Store.init(testing.allocator);
    defer store.deinit();
    const id1 = try store.create("one", "t1", 10);
    defer testing.allocator.free(id1);
    const id2 = try store.create("two", "t2", 20);
    defer testing.allocator.free(id2);
    _ = try store.delete(id1);

    const bytes = try store.toJSON(testing.allocator);
    defer testing.allocator.free(bytes);

    var restored = try state.Store.fromJSON(testing.allocator, bytes);
    defer restored.deinit();

    try testing.expectEqual(@as(u64, 3), restored.next_id);
    try testing.expect((try restored.getJSON(testing.allocator, id1)) == null);
    const record = (try restored.getJSON(testing.allocator, id2)).?;
    defer testing.allocator.free(record);
    try testing.expectEqualStrings(
        "{\"id\":\"sb-000002\",\"name\":\"two\",\"tenantId\":\"t2\",\"status\":\"registered\",\"runtime\":\"gvisor\",\"createdAt\":20}",
        record,
    );

    // The restored store continues the id sequence without reuse.
    const id3 = try restored.create("three", "", 30);
    defer testing.allocator.free(id3);
    try testing.expectEqualStrings("sb-000003", id3);
}

test "fromJSON tolerates unknown fields and empty state" {
    var empty = try state.Store.fromJSON(testing.allocator, "{}");
    defer empty.deinit();
    try testing.expectEqual(@as(u64, 1), empty.next_id);

    const bytes = "{\"nextId\":9,\"sandboxes\":[{\"id\":\"sb-000004\",\"name\":\"legacy\",\"tenantId\":\"t\",\"status\":\"running\",\"runtime\":\"kata\",\"createdAt\":99,\"extraField\":true}]}";
    var restored = try state.Store.fromJSON(testing.allocator, bytes);
    defer restored.deinit();
    try testing.expectEqual(@as(u64, 9), restored.next_id);
    const record = (try restored.getJSON(testing.allocator, "sb-000004")).?;
    defer testing.allocator.free(record);
    try testing.expectEqualStrings(
        "{\"id\":\"sb-000004\",\"name\":\"legacy\",\"tenantId\":\"t\",\"status\":\"running\",\"runtime\":\"kata\",\"createdAt\":99}",
        record,
    );
}

test "fromJSON rejects malformed state" {
    try testing.expectError(error.MalformedState, state.Store.fromJSON(testing.allocator, "{not json"));
}

test "fromJSON raises next_id past every restored id" {
    // A stale or hand-edited counter must not cause id reuse: the restored
    // store continues past the highest sequential id it actually holds.
    const stale = "{\"nextId\":1,\"sandboxes\":[{\"id\":\"sb-000005\",\"name\":\"x\",\"tenantId\":\"\",\"status\":\"registered\",\"runtime\":\"gvisor\",\"createdAt\":1}]}";
    var restored = try state.Store.fromJSON(testing.allocator, stale);
    defer restored.deinit();
    try testing.expectEqual(@as(u64, 6), restored.next_id);
    const id = try restored.create("next", "", 2);
    defer testing.allocator.free(id);
    try testing.expectEqualStrings("sb-000006", id);

    // A larger persisted counter still wins (deleted ids are not reused).
    const ahead = "{\"nextId\":9,\"sandboxes\":[{\"id\":\"sb-000004\",\"name\":\"y\",\"tenantId\":\"\",\"status\":\"registered\",\"runtime\":\"gvisor\",\"createdAt\":1}]}";
    var restored2 = try state.Store.fromJSON(testing.allocator, ahead);
    defer restored2.deinit();
    try testing.expectEqual(@as(u64, 9), restored2.next_id);
}

test "restore recovers counters only from sequential ids in each collection" {
    const bytes =
        \\{"sandboxes":[
        \\  {"id":"sb-000042","name":"x","status":"registered"},
        \\  {"id":"legacy-900","name":"x","status":"registered"},
        \\  {"id":"sb-18446744073709551615","name":"x","status":"registered"}
        \\],"workers":[
        \\  {"id":"wk-000043"},{"id":"ac-900"},{"id":"wk-18446744073709551616"}
        \\],"actors":[
        \\  {"id":"ac-000044","status":"sleeping"},{"id":"wk-900","status":"sleeping"},{"id":"ac-18446744073709551615","status":"sleeping"}
        \\]}
    ;
    var restored = try state.Store.fromJSON(testing.allocator, bytes);
    defer restored.deinit();
    try testing.expectEqual(@as(u64, 43), restored.next_id);
    try testing.expectEqual(@as(u64, 44), restored.next_worker_id);
    try testing.expectEqual(@as(u64, 45), restored.next_actor_id);
    try testing.expectEqual(@as(usize, 3), restored.sandboxes.items.len);
    try testing.expectEqual(@as(usize, 3), restored.workers.items.len);
    try testing.expectEqual(@as(usize, 3), restored.actors.items.len);
}

test "getCopy and restore round-trip a record" {
    var store = state.Store.init(testing.allocator);
    defer store.deinit();
    const id = try store.create("snap", "t", 8);
    defer testing.allocator.free(id);

    const copy = (try store.getCopy(id)).?;
    try testing.expect(try store.delete(id));
    try testing.expect((try store.getJSON(testing.allocator, id)) == null);

    try store.restore(copy);
    const again = (try store.getJSON(testing.allocator, id)).?;
    defer testing.allocator.free(again);
    try testing.expectEqualStrings(
        "{\"id\":\"sb-000001\",\"name\":\"snap\",\"tenantId\":\"t\",\"status\":\"registered\",\"runtime\":\"gvisor\",\"createdAt\":8}",
        again,
    );
}

test "snapshot sequence is monotonic and stale snapshots are detected" {
    var store = state.Store.init(testing.allocator);
    defer store.deinit();

    const id = try store.create("a", "", 1);
    defer testing.allocator.free(id);

    const snap1 = try store.beginSnapshot(testing.allocator);
    defer testing.allocator.free(snap1.bytes);
    try testing.expectEqual(@as(u64, 1), snap1.seq);

    _ = try store.delete(id);
    const snap2 = try store.beginSnapshot(testing.allocator);
    defer testing.allocator.free(snap2.bytes);
    try testing.expectEqual(@as(u64, 2), snap2.seq);

    // Publishing seq 2 first makes the older seq 1 snapshot stale: writing
    // it would resurrect the record deleted after it was rendered.
    try testing.expect(!store.staleSnapshot(snap2.seq));
    store.markPersisted(snap2.seq);
    try testing.expect(store.staleSnapshot(snap1.seq));
    try testing.expect(store.staleSnapshot(snap2.seq));
}

test "listHTML renders the fleet index with workbench links" {
    var store = state.Store.init(testing.allocator);
    defer store.deinit();
    const wid = try store.createWorker(1, 0);
    defer testing.allocator.free(wid);
    const scheduled = try store.scheduleActor("t", "web", 3);
    defer testing.allocator.free(scheduled.id);
    defer testing.allocator.free(scheduled.worker_id);

    const html = try store.listHTML(testing.allocator);
    defer testing.allocator.free(html);
    try testing.expect(std.mem.indexOf(u8, html, "<h1>k8e-sandbox core</h1>") != null);
    try testing.expect(std.mem.indexOf(u8, html, "<td>web</td>") != null);
    // The link uses the Actor id space the /w/{id} route resolves.
    try testing.expect(std.mem.indexOf(u8, html, "<a href=\"/w/ac-000001/\">workbench</a>") != null);
}

test "listHTML escapes html-sensitive characters" {
    var store = state.Store.init(testing.allocator);
    defer store.deinit();
    const wid = try store.createWorker(1, 0);
    defer testing.allocator.free(wid);
    const scheduled = try store.scheduleActor("", "<b>&amp;", 1);
    defer testing.allocator.free(scheduled.id);
    defer testing.allocator.free(scheduled.worker_id);

    const html = try store.listHTML(testing.allocator);
    defer testing.allocator.free(html);
    try testing.expect(std.mem.indexOf(u8, html, "<td>&lt;b&gt;&amp;amp;</td>") != null);
    try testing.expect(std.mem.indexOf(u8, html, "<b>&amp;</b>") == null);
}

test "restoring a stale counter continues above the highest restored ID" {
    const bytes =
        \\{"nextId":2,"sandboxes":[{"id":"sb-000042","name":"first","status":"registered"},
        \\{"id":"sb-000002","name":"second","status":"registered"}]}
    ;
    var store = try state.Store.fromJSON(testing.allocator, bytes);
    defer store.deinit();

    const id = try store.create("new", "", 1);
    defer testing.allocator.free(id);
    try testing.expectEqualStrings("sb-000043", id);
}

// ── Actor/Worker scheduling (roadmap pillar 1, minimal prototype) ──

test "createWorker assigns sequential ids and records capacity" {
    var store = state.Store.init(testing.allocator);
    defer store.deinit();

    const w1 = try store.createWorker(2, 100);
    defer testing.allocator.free(w1);
    const w2 = try store.createWorker(4, 200);
    defer testing.allocator.free(w2);

    try testing.expectEqualStrings("wk-000001", w1);
    try testing.expectEqualStrings("wk-000002", w2);

    const record = (try store.getWorkerJSON(testing.allocator, w1)).?;
    defer testing.allocator.free(record);
    try testing.expectEqualStrings(
        "{\"id\":\"wk-000001\",\"status\":\"ready\",\"capacity\":2,\"running\":0,\"createdAt\":100}",
        record,
    );
}

test "scheduleActor fills the emptiest worker and respects capacity" {
    var store = state.Store.init(testing.allocator);
    defer store.deinit();

    const w1 = try store.createWorker(2, 1);
    defer testing.allocator.free(w1);
    const w2 = try store.createWorker(1, 1);
    defer testing.allocator.free(w2);

    // First Actor goes to w2 (1 free of 1 beats 2 free of 2? No: most-free
    // wins, so w1 with 2 free slots is picked first).
    const a1 = try store.scheduleActor("t", "a1", 10);
    defer {
        testing.allocator.free(a1.id);
        testing.allocator.free(a1.worker_id);
    }
    try testing.expectEqualStrings("wk-000001", a1.worker_id);

    // w1 now has 1 free, w2 has 1 free — tie: first (w1) wins.
    const a2 = try store.scheduleActor("t", "a2", 11);
    defer {
        testing.allocator.free(a2.id);
        testing.allocator.free(a2.worker_id);
    }
    try testing.expectEqualStrings("wk-000001", a2.worker_id);

    // w1 full; only w2 has room.
    const a3 = try store.scheduleActor("t", "a3", 12);
    defer {
        testing.allocator.free(a3.id);
        testing.allocator.free(a3.worker_id);
    }
    try testing.expectEqualStrings("wk-000002", a3.worker_id);

    // Both full.
    try testing.expectError(error.NoCapacity, store.scheduleActor("t", "a4", 13));
}

test "sleep frees the Worker slot and records the checkpoint path" {
    var store = state.Store.init(testing.allocator);
    defer store.deinit();

    const w = try store.createWorker(1, 1);
    defer testing.allocator.free(w);
    const a = try store.scheduleActor("t", "x", 5);
    defer {
        testing.allocator.free(a.id);
        testing.allocator.free(a.worker_id);
    }

    // Worker full: a second Actor cannot schedule.
    try testing.expectError(error.NoCapacity, store.scheduleActor("t", "y", 6));

    // Sleep releases the slot and records the checkpoint path.
    try testing.expectEqual(.transitioned, try store.sleepActor(a.id, 7));
    const record = (try store.getActorJSON(testing.allocator, a.id)).?;
    defer testing.allocator.free(record);
    try testing.expect(std.mem.indexOf(u8, record, "\"status\":\"sleeping\"") != null);
    try testing.expect(std.mem.indexOf(u8, record, "\"checkpointRef\":\"/var/lib/k8e-sandbox/checkpoints/ac-000001.state\"") != null);
    try testing.expect(std.mem.indexOf(u8, record, "\"workerId\":\"wk-000001\"") != null);

    // The freed slot is reusable.
    const b = try store.scheduleActor("t", "y", 8);
    defer {
        testing.allocator.free(b.id);
        testing.allocator.free(b.worker_id);
    }
    try testing.expectEqualStrings("wk-000001", b.worker_id);
}

test "sleep is idempotent-rejected and wake reschedules onto any Worker" {
    var store = state.Store.init(testing.allocator);
    defer store.deinit();

    const w1 = try store.createWorker(1, 1);
    defer testing.allocator.free(w1);
    const w2 = try store.createWorker(1, 1);
    defer testing.allocator.free(w2);

    const a = try store.scheduleActor("t", "a", 1);
    defer {
        testing.allocator.free(a.id);
        testing.allocator.free(a.worker_id);
    }
    try testing.expectEqual(.transitioned, try store.sleepActor(a.id, 2));
    // Sleeping again is rejected (already sleeping).
    try testing.expectEqual(.wrong_state, try store.sleepActor(a.id, 3));

    // Fill w1; the wake must land on w2 (any Worker with room).
    const b = try store.scheduleActor("t", "b", 4);
    defer {
        testing.allocator.free(b.id);
        testing.allocator.free(b.worker_id);
    }
    try testing.expectEqualStrings("wk-000001", b.worker_id);

    try testing.expectEqual(.transitioned, try store.wakeActor(a.id, 5));
    const record = (try store.getActorJSON(testing.allocator, a.id)).?;
    defer testing.allocator.free(record);
    try testing.expect(std.mem.indexOf(u8, record, "\"status\":\"running\"") != null);
    try testing.expect(std.mem.indexOf(u8, record, "\"workerId\":\"wk-000002\"") != null);
    try testing.expect(std.mem.indexOf(u8, record, "\"checkpointRef\":\"\"") != null);

    // Waking again is rejected (already running).
    try testing.expectEqual(.wrong_state, try store.wakeActor(a.id, 6));

    try testing.expect(try store.deleteActor(a.id));
    try testing.expectEqual(.missing, try store.sleepActor(a.id, 7));
    try testing.expectEqual(.missing, try store.wakeActor(a.id, 7));
}

test "wake with no capacity returns NoCapacity" {
    var store = state.Store.init(testing.allocator);
    defer store.deinit();

    const w = try store.createWorker(1, 1);
    defer testing.allocator.free(w);
    const a = try store.scheduleActor("t", "a", 1);
    defer {
        testing.allocator.free(a.id);
        testing.allocator.free(a.worker_id);
    }
    try testing.expectEqual(.transitioned, try store.sleepActor(a.id, 2));

    // Fill the Worker's single slot with another Actor.
    const b = try store.scheduleActor("t", "b", 3);
    defer {
        testing.allocator.free(b.id);
        testing.allocator.free(b.worker_id);
    }

    try testing.expectError(error.NoCapacity, store.wakeActor(a.id, 4));
}

test "rollbackWake restores sleeping and advances the mutation count" {
    var store = state.Store.init(testing.allocator);
    defer store.deinit();

    const w = try store.createWorker(1, 1);
    defer testing.allocator.free(w);
    const a = try store.scheduleActor("t", "a", 1);
    defer {
        testing.allocator.free(a.id);
        testing.allocator.free(a.worker_id);
    }
    try testing.expectEqual(.transitioned, try store.sleepActor(a.id, 2));

    // A failed restore (the API rolls back after runsc restore fails):
    // the reservation is opened, then rolled back.
    const before = store.mutations;
    var res = switch (try store.beginWake(a.id, 3)) {
        .missing => return error.UnexpectedMissing,
        .wrong_state => return error.UnexpectedWrongState,
        .reserved => |r| r,
    };
    store.rollbackWake(a.id, &res);
    // beginWake and rollback are both record changes: the persist path
    // keys off the count, so the rolled-back (sleeping) state is the one
    // the next snapshot reflects.
    try testing.expectEqual(@as(u64, before + 2), store.mutations);

    const record = (try store.getActorJSON(testing.allocator, a.id)).?;
    defer testing.allocator.free(record);
    try testing.expect(std.mem.indexOf(u8, record, "\"status\":\"sleeping\"") != null);
    // The original Worker and checkpoint survive the failed wake.
    try testing.expect(std.mem.indexOf(u8, record, "\"workerId\":\"wk-000001\"") != null);
    try testing.expect(std.mem.indexOf(u8, record, "\"checkpointRef\":\"/var/lib/k8e-sandbox/checkpoints/ac-000001.state\"") != null);
}

test "deleteWorker rejects assigned Workers and removes free ones" {
    var store = state.Store.init(testing.allocator);
    defer store.deinit();

    const w1 = try store.createWorker(1, 1);
    defer testing.allocator.free(w1);
    const w2 = try store.createWorker(1, 1);
    defer testing.allocator.free(w2);

    const a = try store.scheduleActor("t", "a", 1);
    defer {
        testing.allocator.free(a.id);
        testing.allocator.free(a.worker_id);
    }

    // w1 hosts the running Actor.
    try testing.expectError(error.WorkerHasActors, store.deleteWorker(w1));
    // w2 is free.
    try testing.expect(try store.deleteWorker(w2));
    try testing.expect((try store.getWorkerJSON(testing.allocator, w2)) == null);
    try testing.expect(!try store.deleteActor("ac-999999"));
}

test "deleteActor removes the record" {
    var store = state.Store.init(testing.allocator);
    defer store.deinit();

    const w = try store.createWorker(1, 1);
    defer testing.allocator.free(w);
    const a = try store.scheduleActor("t", "a", 1);
    defer {
        testing.allocator.free(a.id);
        testing.allocator.free(a.worker_id);
    }

    try testing.expect(try store.deleteActor(a.id));
    try testing.expect((try store.getActorJSON(testing.allocator, a.id)) == null);
    try testing.expect(!try store.deleteActor(a.id));
}

test "state round-trip preserves Workers and Actors with id counters" {
    var store = state.Store.init(testing.allocator);
    defer store.deinit();

    const w = try store.createWorker(3, 1);
    defer testing.allocator.free(w);
    const a = try store.scheduleActor("t", "actor", 2);
    defer {
        testing.allocator.free(a.id);
        testing.allocator.free(a.worker_id);
    }
    try testing.expectEqual(.transitioned, try store.sleepActor(a.id, 3));

    const bytes = try store.toJSON(testing.allocator);
    defer testing.allocator.free(bytes);

    var restored = try state.Store.fromJSON(testing.allocator, bytes);
    defer restored.deinit();

    try testing.expectEqual(@as(u64, 2), restored.next_worker_id);
    try testing.expectEqual(@as(u64, 2), restored.next_actor_id);

    const wrec = (try restored.getWorkerJSON(testing.allocator, w)).?;
    defer testing.allocator.free(wrec);
    try testing.expect(std.mem.indexOf(u8, wrec, "\"capacity\":3") != null);

    const arec = (try restored.getActorJSON(testing.allocator, a.id)).?;
    defer testing.allocator.free(arec);
    try testing.expect(std.mem.indexOf(u8, arec, "\"status\":\"sleeping\"") != null);
    try testing.expect(std.mem.indexOf(u8, arec, "\"checkpointRef\":\"/var/lib/k8e-sandbox/checkpoints/ac-000001.state\"") != null);

    // The restored store continues both id sequences.
    const w2 = try restored.createWorker(1, 10);
    defer testing.allocator.free(w2);
    try testing.expectEqualStrings("wk-000002", w2);
    const a2 = try restored.scheduleActor("t", "b", 11);
    defer {
        testing.allocator.free(a2.id);
        testing.allocator.free(a2.worker_id);
    }
    try testing.expectEqualStrings("ac-000002", a2.id);
}

test "scheduleActor leaves no partial record when any allocation fails" {
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        const allocator = failing.allocator();
        var store = state.Store.init(allocator);
        defer store.deinit();

        // The returned ids are now duplicated BEFORE the Actor is appended,
        // so a failure past the append is impossible: either the schedule
        // committed exactly one fully-owned record, or the store is
        // unchanged (a post-append failure used to leave an Actor with
        // freed fields behind).
        if (store.createWorker(2, 1)) |wid| {
            defer allocator.free(wid);
            const before = store.actors.items.len;
            if (store.scheduleActor("t", "n", 2)) |scheduled| {
                defer {
                    allocator.free(scheduled.id);
                    allocator.free(scheduled.worker_id);
                }
                try testing.expectEqual(before + 1, store.actors.items.len);
                return;
            } else |err| switch (err) {
                error.OutOfMemory => {
                    // Injected failure: the store must be unchanged — no
                    // partially owned Actor may linger.
                    try testing.expectEqual(before, store.actors.items.len);
                },
                else => return err, // a logic regression must fail the test
            }
        } else |err| switch (err) {
            error.OutOfMemory => {
                try testing.expectEqual(@as(usize, 0), store.workers.items.len);
                try testing.expectEqual(@as(usize, 0), store.actors.items.len);
            },
            else => return err,
        }
    }
}

test "sleep and wake keep records intact when their allocations fail" {
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        const allocator = failing.allocator();
        var store = state.Store.init(allocator);
        defer store.deinit();

        const wid = store.createWorker(1, 1) catch |err| switch (err) {
            error.OutOfMemory => continue,
            else => return err,
        };
        defer allocator.free(wid);
        const scheduled = store.scheduleActor("t", "n", 2) catch |err| switch (err) {
            error.OutOfMemory => continue,
            else => return err,
        };
        defer {
            allocator.free(scheduled.id);
            allocator.free(scheduled.worker_id);
        }

        // Replacement fields are prepared before the old ones are freed:
        // after any failed transition the record must still be readable
        // and hold its pre-transition state (no dangling fields, no
        // double free at deinit). Non-OOM errors are logic regressions
        // and fail the test instead of retrying forever.
        var sleeping = false;
        if (store.sleepActor(scheduled.id, 3)) |outcome| {
            try testing.expectEqual(.transitioned, outcome);
            sleeping = true;
        } else |err| switch (err) {
            // sleepActor only fails on allocation (its error set has no
            // logic errors), so an OOM here is the injected failure.
            error.OutOfMemory => {},
        }
        {
            const rec = (try store.getActorJSON(testing.allocator, scheduled.id)).?;
            defer testing.allocator.free(rec);
            if (sleeping) {
                try testing.expect(std.mem.indexOf(u8, rec, "\"status\":\"sleeping\"") != null);
            } else {
                try testing.expect(std.mem.indexOf(u8, rec, "\"status\":\"running\"") != null);
            }
        }
        if (!sleeping) continue;

        var woke = false;
        if (store.wakeActor(scheduled.id, 4)) |outcome| {
            try testing.expectEqual(.transitioned, outcome);
            woke = true;
        } else |err| switch (err) {
            error.OutOfMemory => {},
            else => return err,
        }
        {
            const rec = (try store.getActorJSON(testing.allocator, scheduled.id)).?;
            defer testing.allocator.free(rec);
            if (woke) {
                try testing.expect(std.mem.indexOf(u8, rec, "\"status\":\"running\"") != null);
            } else {
                try testing.expect(std.mem.indexOf(u8, rec, "\"status\":\"sleeping\"") != null);
            }
        }
        if (woke) return;
    }
}

test "fromJSON rejects duplicate ids and running Actors without a Worker" {
    // Duplicate Worker ids corrupt every id-addressed operation (delete
    // removes the first, reads still find the second).
    const dup_worker =
        \\{"nextId":1,"workers":[
        \\{"id":"wk-000001","status":"ready","capacity":1,"createdAt":1},
        \\{"id":"wk-000001","status":"ready","capacity":2,"createdAt":2}
        \\]}
    ;
    try testing.expectError(error.MalformedState, state.Store.fromJSON(testing.allocator, dup_worker));

    // Duplicate Actor ids: same rejection.
    const dup_actor =
        \\{"nextId":1,"workers":[{"id":"wk-000001","status":"ready","capacity":2,"createdAt":1}],"actors":[
        \\{"id":"ac-000001","workerId":"wk-000001","status":"running","tenantId":"t","name":"a","checkpointRef":"","createdAt":1,"lastTransitionAt":1},
        \\{"id":"ac-000001","workerId":"wk-000001","status":"running","tenantId":"t","name":"b","checkpointRef":"","createdAt":2,"lastTransitionAt":2}
        \\]}
    ;
    try testing.expectError(error.MalformedState, state.Store.fromJSON(testing.allocator, dup_actor));

    // Duplicate Task ids: same rejection.
    const dup_task =
        \\{"nextId":1,"tasks":[
        \\{"id":"tk-1","actorId":"ac-000001","goalText":"a","status":"dispatched","createdAt":1,"updatedAt":1},
        \\{"id":"tk-1","actorId":"ac-000001","goalText":"b","status":"dispatched","createdAt":2,"updatedAt":2}
        \\]}
    ;
    try testing.expectError(error.MalformedState, state.Store.fromJSON(testing.allocator, dup_task));

    // A running Actor must reference a restored Worker, otherwise it
    // reports running while consuming no slot anywhere.
    const orphan_running =
        \\{"nextId":1,"actors":[
        \\{"id":"ac-000001","workerId":"wk-000001","status":"running","tenantId":"t","name":"a","checkpointRef":"","createdAt":1,"lastTransitionAt":1}
        \\]}
    ;
    try testing.expectError(error.MalformedState, state.Store.fromJSON(testing.allocator, orphan_running));

    // A sleeping Actor may outlive its Worker (the slot was released when
    // it went to sleep).
    const orphan_sleeping =
        \\{"nextId":1,"actors":[
        \\{"id":"ac-000001","workerId":"wk-000001","status":"sleeping","tenantId":"t","name":"a","checkpointRef":"/var/lib/k8e-sandbox/checkpoints/ac-000001.state","createdAt":1,"lastTransitionAt":1}
        \\]}
    ;
    var restored = try state.Store.fromJSON(testing.allocator, orphan_sleeping);
    defer restored.deinit();
    try testing.expectEqual(@as(usize, 1), restored.actors.items.len);

    // An id at the top of the u64 range has no representable successor:
    // the load must succeed instead of failing with MalformedState.
    const oversized =
        \\{"nextId":1,"workers":[{"id":"wk-18446744073709551615","status":"ready","capacity":1,"createdAt":1}]}
    ;
    var restored2 = try state.Store.fromJSON(testing.allocator, oversized);
    defer restored2.deinit();
    try testing.expectEqual(@as(usize, 1), restored2.workers.items.len);
}

test "createTask rejects a nonexistent Actor and an exhausted id counter" {
    var store = state.Store.init(testing.allocator);
    defer store.deinit();
    try testing.expectError(error.UnknownActor, store.createTask("ac-000001", "goal", 1));

    const wid = try store.createWorker(1, 0);
    testing.allocator.free(wid);
    const scheduled = try store.scheduleActor("t", "worker", 0);
    defer testing.allocator.free(scheduled.id);
    defer testing.allocator.free(scheduled.worker_id);

    store.next_task_id = std.math.maxInt(u64);
    try testing.expectError(error.Overflow, store.createTask(scheduled.id, "goal", 1));
    try testing.expectEqual(@as(usize, 0), store.tasks.items.len);
    try testing.expectEqual(std.math.maxInt(u64), store.next_task_id);
}

test "setPreparedTaskStatus installs a caller buffer without allocating" {
    var store = state.Store.init(testing.allocator);
    defer store.deinit();
    const wid = try store.createWorker(1, 0);
    testing.allocator.free(wid);
    const scheduled = try store.scheduleActor("t", "worker", 0);
    defer testing.allocator.free(scheduled.id);
    defer testing.allocator.free(scheduled.worker_id);
    const task = try store.createTask(scheduled.id, "goal", 1);

    const buf = try testing.allocator.dupe(u8, "accepted");
    try testing.expect(store.setPreparedTaskStatus(task.id, buf, 2));
    const rendered = (try store.getTaskJSON(testing.allocator, scheduled.id, task.id)).?;
    defer testing.allocator.free(rendered);
    try testing.expect(std.mem.indexOf(u8, rendered, "\"status\":\"accepted\"") != null);
    // A later status update frees the installed buffer as store-owned.
    try testing.expect(try store.setTaskStatus(task.id, "failed", 3));

    // Unknown task id: ownership stays with the caller.
    const orphan = try testing.allocator.dupe(u8, "accepted");
    defer testing.allocator.free(orphan);
    try testing.expect(!store.setPreparedTaskStatus("tk-999999", orphan, 4));
}

test "deleteActor reclaims its task records and keeps other Actors' tasks" {
    var store = state.Store.init(testing.allocator);
    defer store.deinit();
    const wid = try store.createWorker(2, 0);
    testing.allocator.free(wid);
    const a = try store.scheduleActor("t", "a", 0);
    defer testing.allocator.free(a.id);
    defer testing.allocator.free(a.worker_id);
    const b = try store.scheduleActor("t", "b", 0);
    defer testing.allocator.free(b.id);
    defer testing.allocator.free(b.worker_id);
    const t1 = try store.createTask(a.id, "goal-a", 1);
    const t2 = try store.createTask(b.id, "goal-b", 2);
    _ = t1.id;
    _ = t2.id;

    try testing.expect(try store.deleteActor(a.id));
    try testing.expectEqual(@as(usize, 1), store.tasks.items.len);
    try testing.expectEqualStrings(b.id, store.tasks.items[0].actor_id);
    const list = try store.tasksForActorJSON(testing.allocator, a.id);
    defer testing.allocator.free(list);
    try testing.expectEqualStrings("[]", list);
}
