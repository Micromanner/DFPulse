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
    // Being stuck is not arriving: no density where the unit stands either, but
    // every observation was seen (the zeros above are not vacuous).
    const stand = Voxel{ .x = 3, .y = 0, .z = 0 };
    try std.testing.expectEqual(@as(f32, 0.0), e.destAt(stand));
    try std.testing.expectEqual(@as(f32, 0.0), e.transitAt(stand));
    try std.testing.expectEqual(@as(u64, 100), e.blocked_observations);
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

test "VALIDATION 5 — Megafortress Scale: 210 citizens across 50 Z-levels with batch pruning" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();

    // 1. Construct 50-story megafortress topology (Z = 0..49)
    // Central staircase column at (0, 0, z) connecting all 50 levels
    try scn.stairColumn(&g, 0, 0, 0, 49);

    // On each floor z: a 10-voxel hallway from (0, 0, z) to (10, 0, z)
    var z: i32 = 0;
    while (z < 50) : (z += 1) {
        try scn.fillRect(&g, z, 0, 0, 10, 0, .floor);
    }
    // Designated meeting halls / rooms at z=10, 20, 30, 40 (y = -2..2 at x = 10)
    const hall_floors = [_]i32{ 10, 20, 30, 40 };
    for (hall_floors) |hz| {
        try scn.fillRect(&g, hz, 10, -2, 10, 2, .floor);
    }

    var e = Engine.init(std.testing.allocator, &g, .{
        .lambda = 0.04,
        .decay_interval = 1,
        .prune_interval = 5, // Batch pruning every 5 ticks
        .bandwidth = 3.0,
        .stair_penalty = 2.0,
        .prune_eps = 0.02,
    });
    defer e.deinit();

    // 2. Synthesize 210 citizens across 50 Z-levels
    var agents: [210]Agent = undefined;
    var agent_idx: usize = 0;

    // A. 60 vertical commuters moving between deep mines and high towers
    var vi: usize = 0;
    while (vi < 30) : (vi += 1) {
        const start_z: i32 = @intCast(vi);
        agents[agent_idx] = .{
            .id = @intCast(agent_idx + 1),
            .pos = .{ .x = 0, .y = 0, .z = start_z },
            .goal = .{ .x = 0, .y = 0, .z = 49 },
            .path_resolved = true,
        };
        agent_idx += 1;
    }
    while (vi < 60) : (vi += 1) {
        const start_z: i32 = @intCast(49 - (vi - 30));
        agents[agent_idx] = .{
            .id = @intCast(agent_idx + 1),
            .pos = .{ .x = 0, .y = 0, .z = start_z },
            .goal = .{ .x = 0, .y = 0, .z = 0 },
            .path_resolved = true,
        };
        agent_idx += 1;
    }

    // B. 70 horizontal transit workers distributed across floors 0..49
    var hi: usize = 0;
    while (hi < 70) : (hi += 1) {
        const fz: i32 = @intCast(hi % 50);
        const fx: i32 = @intCast((hi * 3) % 8 + 1);
        agents[agent_idx] = .{
            .id = @intCast(agent_idx + 1),
            .pos = .{ .x = fx, .y = 0, .z = fz },
            .goal = .{ .x = 10, .y = 0, .z = fz },
            .path_resolved = true,
        };
        agent_idx += 1;
    }

    // C. 80 idle / socializing citizens located in meeting halls (sinks)
    var ii: usize = 0;
    while (ii < 80) : (ii += 1) {
        const hz = hall_floors[ii % hall_floors.len];
        const rem: i32 = @intCast(ii % 5);
        const hy: i32 = rem - 2;
        agents[agent_idx] = .{
            .id = @intCast(agent_idx + 1),
            .pos = .{ .x = 10, .y = hy, .z = hz },
            .goal = null,
            .path_resolved = false,
        };
        agent_idx += 1;
    }

    try std.testing.expectEqual(@as(usize, 210), agent_idx);

    // 3. Run simulation for 60 ticks with batch pruning
    try scn.runTicks(&e, &agents, 60, 0);

    // 4. Academic & scale verifications:
    // (a) Zero dropped observations: all 210 citizens safely mapped
    try std.testing.expectEqual(@as(u64, 0), e.dropped_observations);

    // (b) 50-story vertical shaft continuity: every level z in 0..49 has transit density > 0
    z = 0;
    while (z < 50) : (z += 1) {
        const shaft_v = Voxel{ .x = 0, .y = 0, .z = z };
        try std.testing.expect(e.transitAt(shaft_v) > 0.0);
    }

    // (c) Attribution separation: meeting hall idle tiles accumulate DEST (sinks), zero transit
    for (hall_floors) |hz| {
        const sink_v = Voxel{ .x = 10, .y = 2, .z = hz };
        try std.testing.expect(e.destAt(sink_v) > 0.0);
        try std.testing.expectEqual(@as(f32, 0.0), e.transitAt(sink_v));
    }

    // (d) Scale stabilization: node counts in transit and dest stay bounded
    try std.testing.expect(e.transit.count() > 0);
    try std.testing.expect(e.dest.count() > 0);
    try std.testing.expect(e.transit.count() < 2000);
    try std.testing.expect(e.dest.count() < 1000);
}

test "VALIDATION 6 — Moving Commute: walking paints transit along the route, dest only at the goal" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    try scn.fillRect(&g, 0, 0, 0, 20, 0, .floor); // corridor x=0..20

    var e = Engine.init(std.testing.allocator, &g, .{});
    defer e.deinit();

    const goal = Voxel{ .x = 20, .y = 0, .z = 0 };
    var t: i64 = 0;
    // Walk one voxel per tick from x=0 to the goal, path resolved throughout.
    while (t <= 20) : (t += 1) {
        const a = [_]Agent{.{ .id = 1, .pos = .{ .x = @intCast(t), .y = 0, .z = 0 }, .goal = goal, .path_resolved = true }};
        try e.tick(&a, t);
    }
    // Then work at the goal for a while (DF clears the step list on arrival).
    const settled = [_]Agent{.{ .id = 1, .pos = goal, .goal = goal, .path_resolved = false }};
    try scn.runTicks(&e, &settled, 100, t);

    // Mid-route: transit only, a through-route by the §3.1 metric.
    const mid = Voxel{ .x = 8, .y = 0, .z = 0 };
    try std.testing.expect(e.transitAt(mid) > 0);
    try std.testing.expectEqual(@as(f32, 0.0), e.destAt(mid));
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), e.intentSpeed(mid), 1e-6);

    // Goal: dominated by dest, a sink by the §3.1 metric.
    try std.testing.expect(e.destAt(goal) > 0);
    try std.testing.expect(e.intentSpeed(goal) < 0.05);

    // Dest never reaches the start of the route.
    try std.testing.expectEqual(@as(f32, 0.0), e.destAt(.{ .x = 0, .y = 0, .z = 0 }));
}

test "VALIDATION 7 — Moving Stair Climb: a climbing agent leaves one column, no bleed into sealed rooms" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    try scn.stairColumn(&g, 0, 0, 0, 9); // shaft z=0..9
    // Rooms directly beside the shaft on every level, sealed by solid x=1.
    var z: i32 = 0;
    while (z <= 9) : (z += 1) try scn.fillRect(&g, z, 2, 0, 4, 0, .floor);

    var e = Engine.init(std.testing.allocator, &g, .{});
    defer e.deinit();

    const top = Voxel{ .x = 0, .y = 0, .z = 9 };
    var t: i64 = 0;
    while (t <= 9) : (t += 1) {
        const a = [_]Agent{.{ .id = 1, .pos = .{ .x = 0, .y = 0, .z = @intCast(t) }, .goal = top, .path_resolved = true }};
        try e.tick(&a, t);
    }

    z = 0;
    while (z <= 8) : (z += 1) {
        try std.testing.expect(e.transitAt(.{ .x = 0, .y = 0, .z = z }) > 0); // column unbroken
        var x: i32 = 2;
        while (x <= 4) : (x += 1) {
            const room = Voxel{ .x = x, .y = 0, .z = z };
            try std.testing.expectEqual(@as(f32, 0.0), e.transitAt(room));
            try std.testing.expectEqual(@as(f32, 0.0), e.destAt(room));
        }
    }
}

test "VALIDATION 8 — Ramp Ascent: density follows the ramp onto the landing, not through the wall" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    // z=0: corridor x=0..2 ending in a ramp at x=3; x=4 at z=0 is wall.
    try scn.fillRect(&g, 0, 0, 0, 2, 0, .floor);
    try g.setTile(.{ .x = 3, .y = 0, .z = 0 }, .ramp);
    // z=1: landing corridor x=4..8 on top of the wall.
    try scn.fillRect(&g, 1, 4, 0, 8, 0, .floor);

    var e = Engine.init(std.testing.allocator, &g, .{});
    defer e.deinit();

    const goal = Voxel{ .x = 8, .y = 0, .z = 1 };
    // Walk the lower corridor up to the ramp, but never step onto the landing.
    var x: i32 = 0;
    while (x <= 3) : (x += 1) {
        const a = [_]Agent{.{ .id = 1, .pos = .{ .x = x, .y = 0, .z = 0 }, .goal = goal, .path_resolved = true }};
        try e.tick(&a, x);
    }

    try std.testing.expectEqual(@as(u64, 0), e.dropped_observations);
    // Kernel spread crossed the ramp edge (ramp -> landing costs stair_penalty 2,
    // landing -> x=5 costs 1, total 3 < bandwidth 4) although nobody stood there.
    try std.testing.expect(e.transitAt(.{ .x = 4, .y = 0, .z = 1 }) > 0);
    try std.testing.expect(e.transitAt(.{ .x = 5, .y = 0, .z = 1 }) > 0);
    // Network distance from the ramp to x=6 is 4: on the kernel boundary, so zero.
    try std.testing.expectEqual(@as(f32, 0.0), e.transitAt(.{ .x = 6, .y = 0, .z = 1 }));
}
