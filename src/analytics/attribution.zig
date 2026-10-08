const std = @import("std");
const ng = @import("navgraph.zig");
const Voxel = ng.Voxel;
const NavGraph = ng.NavGraph;

fn line(g: *NavGraph, x0: i32, x1: i32) !void {
    var x = x0;
    while (x <= x1) : (x += 1) try g.setTile(.{ .x = x, .y = 0, .z = 0 }, .open);
}

test "route: no goal => sink" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    try line(&g, 0, 0);
    const a = Agent{ .id = 1, .pos = .{ .x = 0, .y = 0, .z = 0 }, .goal = null, .path_resolved = false };
    try std.testing.expectEqual(Motion.sink, try route(&g, std.testing.allocator, a, 1.0));
}

test "route: resolved far goal => transit; near goal => sink" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    try line(&g, 0, 5);
    const far = Agent{ .id = 1, .pos = .{ .x = 0, .y = 0, .z = 0 }, .goal = .{ .x = 5, .y = 0, .z = 0 }, .path_resolved = true };
    const near = Agent{ .id = 2, .pos = .{ .x = 0, .y = 0, .z = 0 }, .goal = .{ .x = 1, .y = 0, .z = 0 }, .path_resolved = true };
    try std.testing.expectEqual(Motion.transit, try route(&g, std.testing.allocator, far, 1.0));
    try std.testing.expectEqual(Motion.sink, try route(&g, std.testing.allocator, near, 1.0));
}

test "route: unresolved goal, or goal not in graph => blocked" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    try line(&g, 0, 5);
    const unresolved = Agent{ .id = 1, .pos = .{ .x = 0, .y = 0, .z = 0 }, .goal = .{ .x = 5, .y = 0, .z = 0 }, .path_resolved = false };
    const offgraph = Agent{ .id = 2, .pos = .{ .x = 0, .y = 0, .z = 0 }, .goal = .{ .x = 99, .y = 0, .z = 0 }, .path_resolved = true };
    try std.testing.expectEqual(Motion.blocked, try route(&g, std.testing.allocator, unresolved, 1.0));
    try std.testing.expectEqual(Motion.blocked, try route(&g, std.testing.allocator, offgraph, 1.0));
}

test "route: arrived at goal with an emptied path => sink, not blocked" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    try line(&g, 0, 5);
    const arrived = Agent{ .id = 1, .pos = .{ .x = 5, .y = 0, .z = 0 }, .goal = .{ .x = 5, .y = 0, .z = 0 }, .path_resolved = false };
    try std.testing.expectEqual(Motion.sink, try route(&g, std.testing.allocator, arrived, 1.0));
}

pub const Agent = struct {
    id: u32,
    pos: Voxel,
    goal: ?Voxel,
    path_resolved: bool,
};

pub const Motion = enum { transit, sink, blocked };

pub fn route(
    graph: *NavGraph,
    allocator: std.mem.Allocator,
    agent: Agent,
    arrival_threshold: f32,
) !Motion {
    const goal = agent.goal orelse return .sink;
    // Arrival wins over path state: DF clears the step list once a unit reaches its goal.
    if (try graph.withinNetworkDistance(allocator, agent.pos, goal, arrival_threshold)) return .sink;
    if (!graph.isWalkable(goal)) return .blocked;
    if (!agent.path_resolved) return .blocked;
    return .transit;
}
