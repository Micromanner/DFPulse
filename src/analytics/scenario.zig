const std = @import("std");
const ng = @import("navgraph.zig");
const Voxel = ng.Voxel;
const NavGraph = ng.NavGraph;
const TileKind = ng.TileKind;
const Engine = @import("engine.zig").Engine;
const Agent = @import("attribution.zig").Agent;

test "fillRect sets an inclusive rectangle of tiles" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    try fillRect(&g, 0, 0, 0, 2, 2, .open);
    try std.testing.expect(g.isWalkable(.{ .x = 0, .y = 0, .z = 0 }));
    try std.testing.expect(g.isWalkable(.{ .x = 2, .y = 2, .z = 0 }));
    try std.testing.expect(!g.isWalkable(.{ .x = 3, .y = 3, .z = 0 })); // outside
}

test "stairColumn links all levels into one component" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    try stairColumn(&g, 0, 0, 0, 3);
    const out = try g.collectWithinRadius(std.testing.allocator, .{ .x = 0, .y = 0, .z = 0 }, 100.0);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqual(@as(usize, 4), out.len); // z=0..3 all reachable
}

pub fn fillRect(g: *NavGraph, z: i32, x0: i32, y0: i32, x1: i32, y1: i32, kind: TileKind) !void {
    var y = y0;
    while (y <= y1) : (y += 1) {
        var x = x0;
        while (x <= x1) : (x += 1) try g.setTile(.{ .x = x, .y = y, .z = z }, kind);
    }
}

pub fn stairColumn(g: *NavGraph, x: i32, y: i32, z0: i32, z1: i32) !void {
    var z = z0;
    while (z <= z1) : (z += 1) try g.setTile(.{ .x = x, .y = y, .z = z }, .updown_stair);
}

pub fn runTicks(e: *Engine, agents: []const Agent, ticks: usize, start: i64) !void {
    var i: usize = 0;
    while (i < ticks) : (i += 1) try e.tick(agents, start + @as(i64, @intCast(i)));
}
