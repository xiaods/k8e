//! Tests for the node takeover planner (node_takeover.zig — Cluster GA).
//!
//! The planner is pure: node readiness, Pod placements, and the active
//! Actor ledger go in, an executable plan comes out. No Kubernetes API
//! or sockets involved, so every edge case in the recovery decision is
//! testable.

const std = @import("std");
const takeover = @import("node_takeover.zig");

const allocator = std.testing.allocator;

const NODES =
    \\{"items":[
    \\  {"metadata":{"name":"node-a"},"status":{"conditions":[{"type":"Ready","status":"True"},{"type":"MemoryPressure","status":"False"}]}},
    \\  {"metadata":{"name":"node-b"},"status":{"conditions":[{"type":"Ready","status":"True"}]}},
    \\  {"metadata":{"name":"node-dead"},"status":{"conditions":[{"type":"Ready","status":"False","reason":"NodeStatusUnknown"}]}},
    \\  {"metadata":{"name":"node-unknown"},"status":{}}
    \\]}
;

fn freeNodes(nodes: []takeover.NodeReadiness) void {
    for (nodes) |n| allocator.free(n.name);
    allocator.free(nodes);
}

fn freePods(pods: []takeover.PodLocation) void {
    for (pods) |p| {
        allocator.free(p.name);
        allocator.free(p.node);
    }
    allocator.free(pods);
}

test "parseNodeReadiness: tri-state readiness — explicit Ready=True, Ready!=True, unknown" {
    const nodes = try takeover.parseNodeReadiness(allocator, NODES);
    defer freeNodes(nodes);
    try std.testing.expectEqual(@as(usize, 4), nodes.len);
    try std.testing.expectEqualStrings("node-a", nodes[0].name);
    try std.testing.expectEqual(takeover.Readiness.ready, nodes[0].state);
    try std.testing.expectEqualStrings("node-b", nodes[1].name);
    try std.testing.expectEqual(takeover.Readiness.ready, nodes[1].state);
    try std.testing.expectEqualStrings("node-dead", nodes[2].name);
    try std.testing.expectEqual(takeover.Readiness.not_ready, nodes[2].state);
    // A node with no conditions is unknown: never scheduled onto,
    // and its Pods are never evicted on a guess.
    try std.testing.expectEqualStrings("node-unknown", nodes[3].name);
    try std.testing.expectEqual(takeover.Readiness.unknown, nodes[3].state);

    const ready = try takeover.readyNodes(allocator, nodes);
    defer {
        for (ready) |n| allocator.free(n);
        allocator.free(ready);
    }
    try std.testing.expectEqual(@as(usize, 2), ready.len);
    try std.testing.expectEqualStrings("node-a", ready[0]);
    try std.testing.expectEqualStrings("node-b", ready[1]);
}

test "parseNodeReadiness: fail-closed on malformed or empty inventory" {
    try std.testing.expectError(error.InventoryMalformed, takeover.parseNodeReadiness(allocator, "not json"));
    try std.testing.expectError(error.InventoryMalformed, takeover.parseNodeReadiness(allocator, "{}"));
    const empty = try takeover.parseNodeReadiness(allocator, "{\"items\":[]}");
    defer freeNodes(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}

test "parsePodLocations: name, nodeName, deletionTimestamp" {
    const body =
        \\{"items":[
        \\  {"metadata":{"name":"ac-1"},"spec":{"nodeName":"node-dead"}},
        \\  {"metadata":{"name":"ac-2","deletionTimestamp":"2026-12-31T00:00:00Z"},"spec":{"nodeName":"node-dead"}},
        \\  {"metadata":{"name":"ac-3"}}
        \\]}
    ;
    const pods = try takeover.parsePodLocations(allocator, body);
    defer freePods(pods);
    try std.testing.expectEqual(@as(usize, 3), pods.len);
    try std.testing.expectEqualStrings("ac-1", pods[0].name);
    try std.testing.expectEqualStrings("node-dead", pods[0].node);
    try std.testing.expect(!pods[0].deleting);
    try std.testing.expect(pods[1].deleting);
    try std.testing.expectEqualStrings("", pods[2].node);
    try std.testing.expectError(error.InventoryMalformed, takeover.parsePodLocations(allocator, "{\"items\":[{}]}"));
}

test "plan: dead-node active Actors reschedule, orphans delete, draining/healthy/unknown untouched" {
    const nodes = try takeover.parseNodeReadiness(allocator, NODES);
    defer freeNodes(nodes);
    const body =
        \\{"items":[
        \\  {"metadata":{"name":"ac-1"},"spec":{"nodeName":"node-dead"}},
        \\  {"metadata":{"name":"ac-2"},"spec":{"nodeName":"node-unknown"}},
        \\  {"metadata":{"name":"ac-orphan"},"spec":{"nodeName":"node-dead"}},
        \\  {"metadata":{"name":"ac-draining","deletionTimestamp":"2026-12-31T00:00:00Z"},"spec":{"nodeName":"node-dead"}},
        \\  {"metadata":{"name":"ac-healthy"},"spec":{"nodeName":"node-a"}},
        \\  {"metadata":{"name":"ac-pending"}},
        \\  {"metadata":{"name":"ac-vanished-node"},"spec":{"nodeName":"node-missing-from-inventory"}}
        \\]}
    ;
    const pods = try takeover.parsePodLocations(allocator, body);
    defer freePods(pods);

    var active = std.StringHashMap(void).init(allocator);
    defer active.deinit();
    try active.put("ac-1", {});
    try active.put("ac-2", {});
    try active.put("ac-healthy", {});
    try active.put("ac-vanished-node", {});

    var p = try takeover.plan(allocator, nodes, pods, &active);
    defer p.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), p.healthy);
    try std.testing.expectEqual(@as(usize, 1), p.draining);
    try std.testing.expectEqual(@as(usize, 2), p.takeovers.len);
    // ac-2 (node-unknown, no conditions) and ac-vanished-node (node
    // absent from inventory) are unknown: neither is evicted.
    try std.testing.expectEqualStrings("ac-1", p.takeovers[0].actor_id);
    try std.testing.expectEqualStrings("node-dead", p.takeovers[0].dead_node);
    try std.testing.expect(p.takeovers[0].reschedule);
    try std.testing.expectEqualStrings("ac-orphan", p.takeovers[1].actor_id);
    try std.testing.expect(!p.takeovers[1].reschedule);
}

test "plan: a node absent from the inventory is never evicted (fail-closed)" {
    const nodes = try takeover.parseNodeReadiness(allocator,
        \\{"items":[{"metadata":{"name":"n1"},"status":{"conditions":[{"type":"Ready","status":"True"}]}}]}
    );
    defer freeNodes(nodes);
    const pods = try takeover.parsePodLocations(allocator,
        \\{"items":[{"metadata":{"name":"ac-1"},"spec":{"nodeName":"n-unknown"}}]}
    );
    defer freePods(pods);
    var active = std.StringHashMap(void).init(allocator);
    defer active.deinit();
    try active.put("ac-1", {});
    var p = try takeover.plan(allocator, nodes, pods, &active);
    defer p.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), p.takeovers.len);
    try std.testing.expectEqual(@as(usize, 0), p.healthy);
}

test "reportJSON: counts and escaped fields" {
    const outcomes = [_]takeover.Outcome{
        .{ .actor_id = "ac-1", .result = "taken_over" },
        .{ .actor_id = "ac-2", .result = "deleted_orphan" },
        .{ .actor_id = "ac-3", .result = "failed", .stage = "reschedule", .err = "PodCreateFailed" },
    };
    const body = try takeover.reportJSON(allocator, &outcomes, 2, 5, 1);
    defer allocator.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"readyNodes\":2") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"healthy\":5") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"draining\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"takenOver\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"failed\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"stage\":\"reschedule\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"error\":\"PodCreateFailed\"") != null);
}
