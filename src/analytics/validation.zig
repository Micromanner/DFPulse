const std = @import("std");
const ng = @import("navgraph.zig");
const Voxel = ng.Voxel;
const NavGraph = ng.NavGraph;
const Engine = @import("engine.zig").Engine;
const Agent = @import("attribution.zig").Agent;
const scn = @import("scenario.zig");

test "VALIDATION 2 — Parallel Floor: zero density on solid rock below" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    try scn.fillRect(&g, 1, 0, 0, 9, 0, .open); // traffic strip at z=1
    // z=0 left entirely solid (unset) — no stair links the layers.

    var e = Engine.init(std.testing.allocator, &g, .{});
    defer e.deinit();

    const agents = [_]Agent{
        .{ .id = 1, .pos = .{ .x = 0, .y = 0, .z = 1 }, .goal = .{ .x = 9, .y = 0, .z = 1 }, .path_resolved = true },
        .{ .id = 2, .pos = .{ .x = 4, .y = 0, .z = 1 }, .goal = .{ .x = 9, .y = 0, .z = 1 }, .path_resolved = true },
    };
    try scn.runTicks(&e, &agents, 50, 0);

    // Positive control: density MUST be present on the z=1 strip, otherwise the
    // z=0 zero-checks below would pass vacuously (a no-op engine also yields 0).
    try std.testing.expect(e.transitAt(.{ .x = 4, .y = 0, .z = 1 }) > 0.0);

    var x: i32 = 0;
    while (x <= 9) : (x += 1) {
        const below = Voxel{ .x = x, .y = 0, .z = 0 };
        try std.testing.expectEqual(@as(f32, 0.0), e.transitAt(below));
        try std.testing.expectEqual(@as(f32, 0.0), e.destAt(below));
    }
}

test "VALIDATION 3 — Unreachable Starvation: sealed seed shows zero dest" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    try scn.fillRect(&g, 0, 0, 0, 3, 0, .open); // corridor x=0..3
    try g.setTile(.{ .x = 6, .y = 0, .z = 0 }, .open); // seed, isolated (x=4,5 left solid)

    var e = Engine.init(std.testing.allocator, &g, .{});
    defer e.deinit();

    // Unit idles by the wall, goal is the unreachable seed, path never resolves.
    const agents = [_]Agent{.{ .id = 1, .pos = .{ .x = 3, .y = 0, .z = 0 }, .goal = .{ .x = 6, .y = 0, .z = 0 }, .path_resolved = false }};
    try scn.runTicks(&e, &agents, 100, 0);

    const seed = Voxel{ .x = 6, .y = 0, .z = 0 };
    try std.testing.expectEqual(@as(f32, 0.0), e.destAt(seed));
    try std.testing.expectEqual(@as(f32, 0.0), e.transitAt(seed));
    // Sanity: the unit DID accrue dest where it actually stands.
    try std.testing.expect(e.destAt(.{ .x = 3, .y = 0, .z = 0 }) > 0);
}

test "VALIDATION 4 — Spiral Staircase: shaft is one high-transit column above floor noise" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    try scn.stairColumn(&g, 0, 0, 0, 4); // shaft at (0,0) across z=0..4
    // Per-floor noise tiles (disconnected from the shaft by solid x=1).
    var z: i32 = 0;
    while (z <= 4) : (z += 1) try scn.fillRect(&g, z, 2, 0, 3, 0, .open);

    var e = Engine.init(std.testing.allocator, &g, .{});
    defer e.deinit();

    // Stair traffic (in transit toward distant resolved cross-floor goals).
    const stair_agents = [_]Agent{
        .{ .id = 1, .pos = .{ .x = 0, .y = 0, .z = 0 }, .goal = .{ .x = 0, .y = 0, .z = 4 }, .path_resolved = true },
        .{ .id = 2, .pos = .{ .x = 0, .y = 0, .z = 2 }, .goal = .{ .x = 0, .y = 0, .z = 0 }, .path_resolved = true },
        .{ .id = 3, .pos = .{ .x = 0, .y = 0, .z = 4 }, .goal = .{ .x = 0, .y = 0, .z = 0 }, .path_resolved = true },
    };
    // Idle floor noise (sink, minimal transit).
    var noise: [5]Agent = undefined;
    z = 0;
    while (z <= 4) : (z += 1) {
        noise[@intCast(z)] = .{ .id = @intCast(100 + z), .pos = .{ .x = 2, .y = 0, .z = z }, .goal = null, .path_resolved = false };
    }

    var all: [8]Agent = undefined;
    @memcpy(all[0..3], &stair_agents);
    @memcpy(all[3..8], &noise);
    try scn.runTicks(&e, &all, 60, 0);

    // (1) Contiguity: every shaft level carries transit density — the topological
    //     spread connects the column across all 5 floors with no vertical break.
    // (2) Channel isolation: idle floor noise lands in DEST (sink), never transit,
    //     so the vertical through-traffic column stands ALONE in the transit field.
    //     This is the robust, non-tautological form of "the staircase stands out
    //     above bedroom noise" — idle (sink) noise contributes exactly 0 transit.
    z = 0;
    while (z <= 4) : (z += 1) {
        try std.testing.expect(e.transitAt(.{ .x = 0, .y = 0, .z = z }) > 0); // column unbroken
        try std.testing.expectEqual(@as(f32, 0.0), e.transitAt(.{ .x = 2, .y = 0, .z = z })); // idle floor: no transit
        try std.testing.expect(e.destAt(.{ .x = 2, .y = 0, .z = z }) > 0); // but the floor IS active (sink)
    }
}

test "VALIDATION 1 — Stationary Idle: dest converges (finite), transit ~ 0" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    try scn.fillRect(&g, 0, 0, 0, 2, 2, .open); // 3x3 room

    var e = Engine.init(std.testing.allocator, &g, .{});
    defer e.deinit();

    // 9 idle units, one per room voxel.
    var agents: [9]Agent = undefined;
    var n: usize = 0;
    var y: i32 = 0;
    while (y <= 2) : (y += 1) {
        var x: i32 = 0;
        while (x <= 2) : (x += 1) {
            agents[n] = .{ .id = @intCast(n + 1), .pos = .{ .x = x, .y = y, .z = 0 }, .goal = null, .path_resolved = false };
            n += 1;
        }
    }

    const center = Voxel{ .x = 1, .y = 1, .z = 0 };
    try scn.runTicks(&e, &agents, 150, 0);
    const d_a = e.destAt(center);
    try scn.runTicks(&e, &agents, 50, 150);
    const d_b = e.destAt(center);

    try std.testing.expect(d_a > 0); // it actually accrued
    // Scale-invariant convergence check: the relative gap between two late
    // samples is ~0.5% with correct decay, but ~25% if decay were broken.
    // This honors the "no normalization constant" constraint (un-normalized
    // density makes D* large, so an ABSOLUTE tolerance here would false-fail).
    try std.testing.expectApproxEqRel(d_a, d_b, 0.02); // converged, not growing
    try std.testing.expectEqual(@as(f32, 0.0), e.transitAt(center)); // no transit for idle
}
