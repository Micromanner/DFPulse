const std = @import("std");
const ng = @import("navgraph.zig");
const dn = @import("density.zig");
const at = @import("attribution.zig");
const Voxel = ng.Voxel;
const NavGraph = ng.NavGraph;
const Agent = at.Agent;

test "tick: a settled agent accrues into dest, not transit" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    try g.setTile(.{ .x = 0, .y = 0, .z = 0 }, .open);

    var e = Engine.init(std.testing.allocator, &g, .{});
    defer e.deinit();

    const here = Voxel{ .x = 0, .y = 0, .z = 0 };
    const agents = [_]Agent{.{ .id = 1, .pos = here, .goal = null, .path_resolved = false }};
    try e.tick(&agents, 0);

    try std.testing.expect(e.destAt(here) > 0);
    try std.testing.expectEqual(@as(f32, 0.0), e.transitAt(here));
}

test "tick: an off-graph agent is dropped and counted" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    var e = Engine.init(std.testing.allocator, &g, .{});
    defer e.deinit();
    const agents = [_]Agent{.{ .id = 1, .pos = .{ .x = 9, .y = 9, .z = 9 }, .goal = null, .path_resolved = false }};
    try e.tick(&agents, 0);
    try std.testing.expectEqual(@as(u64, 1), e.dropped_observations);
}

test "tick: decay runs between ticks (density on idle voxel does not grow without bound)" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    try g.setTile(.{ .x = 0, .y = 0, .z = 0 }, .open);
    var e = Engine.init(std.testing.allocator, &g, .{});
    defer e.deinit();
    const here = Voxel{ .x = 0, .y = 0, .z = 0 };
    const agents = [_]Agent{.{ .id = 1, .pos = here, .goal = null, .path_resolved = false }};

    var t: i64 = 0;
    while (t < 100) : (t += 1) try e.tick(&agents, t);
    const d100 = e.destAt(here);
    while (t < 200) : (t += 1) try e.tick(&agents, t);
    const d200 = e.destAt(here);
    // Scale-invariant convergence: the relative gap between two late samples is
    // ~0.67% with correct decay but ~50% if decay were broken. Un-normalized
    // density makes D* large (~15), so an absolute tolerance would false-fail.
    try std.testing.expectApproxEqRel(d100, d200, 0.02);
}

test "Engine.snapshot borrows both fields for bulk read" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    try g.setTile(.{ .x = 0, .y = 0, .z = 0 }, .open);
    var e = Engine.init(std.testing.allocator, &g, .{});
    defer e.deinit();
    const here = Voxel{ .x = 0, .y = 0, .z = 0 };
    const agents = [_]Agent{.{ .id = 1, .pos = here, .goal = null, .path_resolved = false }};
    try e.tick(&agents, 0);
    const snap = e.snapshot();
    try std.testing.expect(snap.dest.get(here) > 0);
    try std.testing.expectEqual(@as(f32, 0.0), snap.transit.get(here));
}

test "tick: dynamic parameter tuning updates decay rate and bandwidth" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    var x: i32 = 0;
    while (x <= 5) : (x += 1) try g.setTile(.{ .x = x, .y = 0, .z = 0 }, .open);

    var e = Engine.init(std.testing.allocator, &g, .{ .lambda = 0.05, .bandwidth = 2.5 });
    defer e.deinit();

    const here = Voxel{ .x = 0, .y = 0, .z = 0 };
    const near = Voxel{ .x = 2, .y = 0, .z = 0 };
    const far = Voxel{ .x = 5, .y = 0, .z = 0 };
    const agents = [_]Agent{.{ .id = 1, .pos = here, .goal = null, .path_resolved = false }};

    try e.tick(&agents, 0);
    // At bandwidth = 2.5, near voxel (dist 2) receives density, but far (dist 5) does not
    try std.testing.expect(e.destAt(near) > 0);
    try std.testing.expectEqual(@as(f32, 0.0), e.destAt(far));

    // Increase bandwidth dynamically
    e.setBandwidth(6.0);
    try e.tick(&agents, 1);
    // Now far voxel (dist 5) receives density
    try std.testing.expect(e.destAt(far) > 0);

    // Increase lambda dynamically for fast decay
    e.setLambda(0.5);
    const before_decay = e.destAt(here);
    try e.tick(&[_]Agent{}, 10); // no agents, 9 ticks elapsed
    const after_decay = e.destAt(here);
    try std.testing.expect(after_decay < before_decay * 0.1);
}

test "tick: batch pruning runs on configured prune_interval" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    try g.setTile(.{ .x = 0, .y = 0, .z = 0 }, .open);

    var e = Engine.init(std.testing.allocator, &g, .{
        .lambda = 0.5,
        .decay_interval = 1,
        .prune_interval = 5,
        .prune_eps = 0.1,
    });
    defer e.deinit();

    const here = Voxel{ .x = 0, .y = 0, .z = 0 };
    const agents = [_]Agent{.{ .id = 1, .pos = here, .goal = null, .path_resolved = false }};

    try e.tick(&agents, 0);
    try std.testing.expect(e.dest.count() > 0);

    // Ticks 1 to 4: decay runs, but prune has not fired yet (prune_interval = 5)
    var t: i64 = 1;
    while (t < 5) : (t += 1) {
        try e.tick(&[_]Agent{}, t);
        try std.testing.expect(e.dest.count() > 0);
    }

    // Tick 5: density has decayed below 0.1 (0.75 * exp(-2.5) ≈ 0.0615)
    // and prune_interval threshold is reached (5 - 0 >= 5), so batch prune removes the sub-epsilon node!
    try e.tick(&[_]Agent{}, 5);
    try std.testing.expectEqual(@as(usize, 0), e.dest.count());
}

/// All tick quantities are in units of the `now` clock passed to `Engine.tick`
/// (DF game ticks in the live app), so lambda is a per-tick decay rate.
pub const Config = struct {
    lambda: f32 = 0.05,
    decay_interval: i64 = 1,
    bandwidth: f32 = 4,
    stair_penalty: f32 = 2.0,
    arrival_threshold: f32 = 1,
    prune_eps: f32 = 1e-3,
    prune_interval: i64 = 1,
    /// Longest stretch of ticks one observation may stand for. Longer gaps
    /// (reconnects) say nothing about where the agent was meanwhile.
    max_observation_gap: i64 = 10,
};

/// Weight of an observation standing for the last `ticks` ticks: the sum of
/// e^(-lambda * age) over them, i.e. what per-tick sampling would have left.
/// Keeps density independent of the stream rate.
fn observationWeight(lambda: f32, ticks: i64) f32 {
    const n: f32 = @floatFromInt(ticks);
    if (lambda <= 0) return n;
    return std.math.expm1(-lambda * n) / std.math.expm1(-lambda);
}

test "observationWeight: 1 for a single tick, tick count without decay" {
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), observationWeight(0.05, 1), 1e-6);
    try std.testing.expectEqual(@as(f32, 3.0), observationWeight(0, 3));
    const expected = 1.0 + @exp(@as(f32, -0.05)) + @exp(@as(f32, -0.10));
    try std.testing.expectApproxEqAbs(expected, observationWeight(0.05, 3), 1e-5);
}

test "tick: density does not depend on the sampling rate" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    const here = Voxel{ .x = 0, .y = 0, .z = 0 };
    try g.setTile(here, .floor);
    const agents = [_]Agent{.{ .id = 1, .pos = here, .goal = null, .path_resolved = false }};

    var density: [3]f32 = undefined;
    for ([_]i64{ 1, 3, 6 }, 0..) |step, i| {
        var e = Engine.init(std.testing.allocator, &g, .{ .lambda = 0.013 });
        defer e.deinit();
        var t: i64 = 0;
        while (t <= 300) : (t += step) try e.tick(&agents, t);
        density[i] = e.destAt(here);
    }
    try std.testing.expectApproxEqRel(density[0], density[1], 1e-3);
    try std.testing.expectApproxEqRel(density[0], density[2], 1e-3);
}

test "tick: resending a tick adds nothing; a long gap is capped" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    const here = Voxel{ .x = 0, .y = 0, .z = 0 };
    try g.setTile(here, .floor);
    var e = Engine.init(std.testing.allocator, &g, .{ .lambda = 0, .max_observation_gap = 10 });
    defer e.deinit();
    const agents = [_]Agent{.{ .id = 1, .pos = here, .goal = null, .path_resolved = false }};

    try e.tick(&agents, 0);
    try e.tick(&agents, 0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), e.destAt(here), 1e-6);
    try e.tick(&agents, 5000);
    try std.testing.expectApproxEqAbs(@as(f32, 0.75 * 11), e.destAt(here), 1e-4);
}

test "tick: a blocked agent is counted but adds no density" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    const here = Voxel{ .x = 0, .y = 0, .z = 0 };
    try g.setTile(here, .floor);
    var e = Engine.init(std.testing.allocator, &g, .{});
    defer e.deinit();
    const agents = [_]Agent{.{ .id = 1, .pos = here, .goal = .{ .x = 9, .y = 0, .z = 0 }, .path_resolved = false }};

    try e.tick(&agents, 0);
    try std.testing.expectEqual(@as(u64, 1), e.blocked_observations);
    try std.testing.expectEqual(@as(f32, 0.0), e.destAt(here));
    try std.testing.expectEqual(@as(f32, 0.0), e.transitAt(here));
}

test "tick: a clock that jumps backwards re-anchors decay instead of stalling it" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    try g.setTile(.{ .x = 0, .y = 0, .z = 0 }, .open);
    var e = Engine.init(std.testing.allocator, &g, .{ .lambda = 0.5 });
    defer e.deinit();
    const here = Voxel{ .x = 0, .y = 0, .z = 0 };
    const agents = [_]Agent{.{ .id = 1, .pos = here, .goal = null, .path_resolved = false }};

    try e.tick(&agents, 1000);
    try e.tick(&[_]Agent{}, 10); // older save loaded: clock restarts lower
    const before = e.destAt(here);
    try e.tick(&[_]Agent{}, 20);
    try std.testing.expect(e.destAt(here) < before * 0.01);
}

test "intentSpeed: 1 on pure transit, 0 on pure sink, 0 where nothing happened" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    var x: i32 = 0;
    while (x <= 20) : (x += 1) try g.setTile(.{ .x = x, .y = 0, .z = 0 }, .open);
    var e = Engine.init(std.testing.allocator, &g, .{ .bandwidth = 2 });
    defer e.deinit();
    const agents = [_]Agent{
        .{ .id = 1, .pos = .{ .x = 0, .y = 0, .z = 0 }, .goal = .{ .x = 20, .y = 0, .z = 0 }, .path_resolved = true },
        .{ .id = 2, .pos = .{ .x = 15, .y = 0, .z = 0 }, .goal = null, .path_resolved = false },
    };
    try e.tick(&agents, 0);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), e.intentSpeed(.{ .x = 0, .y = 0, .z = 0 }), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), e.intentSpeed(.{ .x = 15, .y = 0, .z = 0 }), 1e-6);
    try std.testing.expectEqual(@as(f32, 0.0), e.intentSpeed(.{ .x = 8, .y = 0, .z = 0 }));
}

fn cmpAgentId(_: void, a: Agent, b: Agent) bool {
    return a.id < b.id;
}

pub const Engine = struct {
    allocator: std.mem.Allocator,
    graph: *NavGraph,
    transit: dn.DensityField,
    dest: dn.DensityField,
    cfg: Config,
    last_decay_tick: i64 = 0,
    last_prune_tick: i64 = 0,
    last_observation_tick: i64 = 0,
    has_decayed: bool = false,
    /// Agents standing on a tile the graph does not know as walkable.
    dropped_observations: u64 = 0,
    /// Agents with a destination but no path to it: neither transit nor sink.
    blocked_observations: u64 = 0,
    dedup: std.AutoHashMap(u32, Agent),
    agent_list: std.ArrayList(Agent) = .empty,

    pub const Snapshot = struct { transit: *dn.DensityField, dest: *dn.DensityField };

    /// Read contract for downstream consumers (B live feed, C renderer):
    /// borrow both density fields for bulk read via DensityField.iterator().
    pub fn snapshot(self: *Engine) Snapshot {
        return .{ .transit = &self.transit, .dest = &self.dest };
    }

    pub fn init(allocator: std.mem.Allocator, graph: *NavGraph, cfg: Config) Engine {
        graph.stair_penalty = cfg.stair_penalty;
        return .{
            .allocator = allocator,
            .graph = graph,
            .transit = dn.DensityField.init(allocator),
            .dest = dn.DensityField.init(allocator),
            .cfg = cfg,
            .dedup = std.AutoHashMap(u32, Agent).init(allocator),
            .agent_list = .empty,
        };
    }

    pub fn deinit(self: *Engine) void {
        self.transit.deinit();
        self.dest.deinit();
        self.dedup.deinit();
        self.agent_list.deinit(self.allocator);
    }

    pub fn transitAt(self: *Engine, v: Voxel) f32 {
        return self.transit.get(v);
    }
    pub fn destAt(self: *Engine, v: Voxel) f32 {
        return self.dest.get(v);
    }

    /// research §3.1 divergence metric: kernel-weighted, time-decayed mean intent
    /// speed of agents at `v`. Transit agents carry ||u|| = 1, settled agents 0,
    /// so the mean is D_transit / (D_transit + D_dest): ~1 on through-routes,
    /// -> 0 at sinks. Averaging the norms (not the vectors) keeps two-way
    /// corridors at ~1 instead of cancelling opposing traffic to 0.
    pub fn intentSpeed(self: *Engine, v: Voxel) f32 {
        const t = self.transit.get(v);
        const total = t + self.dest.get(v);
        if (total <= 0) return 0;
        return t / total;
    }

    pub fn setLambda(self: *Engine, lambda: f32) void {
        self.cfg.lambda = lambda;
    }

    pub fn setBandwidth(self: *Engine, bandwidth: f32) void {
        self.cfg.bandwidth = bandwidth;
    }

    pub fn setPruneInterval(self: *Engine, interval: i64) void {
        self.cfg.prune_interval = interval;
    }

    pub fn pruneNow(self: *Engine) !void {
        try self.transit.prune(self.cfg.prune_eps);
        try self.dest.prune(self.cfg.prune_eps);
    }

    fn decayTo(self: *Engine, now: i64) !void {
        const elapsed = now - self.last_decay_tick;
        const factor = std.math.exp(-self.cfg.lambda * @as(f32, @floatFromInt(elapsed)));
        self.transit.decay(factor);
        self.dest.decay(factor);
        self.last_decay_tick = now;

        // Batch pruning: run prune pass at configured interval (Phase 5 Fort Scale)
        if (now - self.last_prune_tick >= self.cfg.prune_interval) {
            try self.transit.prune(self.cfg.prune_eps);
            try self.dest.prune(self.cfg.prune_eps);
            self.last_prune_tick = now;
        }
    }

    pub fn tick(self: *Engine, obs: []const Agent, now: i64) !void {
        var observed_ticks: i64 = 1;
        // --- Decay phase (research §2.2) ---
        if (!self.has_decayed or now < self.last_decay_tick) {
            // First tick, or the clock went backwards (e.g. an older save was
            // loaded): re-anchor so decay resumes instead of stalling.
            self.last_decay_tick = now;
            self.last_prune_tick = now;
            self.has_decayed = true;
        } else {
            observed_ticks = std.math.clamp(now - self.last_observation_tick, 0, self.cfg.max_observation_gap);
            if (now - self.last_decay_tick >= self.cfg.decay_interval) try self.decayTo(now);
        }
        self.last_observation_tick = now;
        if (observed_ticks == 0) return; // this tick is already accounted for
        const weight = observationWeight(self.cfg.lambda, observed_ticks);

        // --- Dedupe by id (last wins), then sort by id ---
        self.dedup.clearRetainingCapacity();
        for (obs) |a| try self.dedup.put(a.id, a);

        self.agent_list.clearRetainingCapacity();
        var it = self.dedup.valueIterator();
        while (it.next()) |a| try self.agent_list.append(self.allocator, a.*);
        std.mem.sort(Agent, self.agent_list.items, {}, cmpAgentId);

        // --- Accumulation phase ---
        for (self.agent_list.items) |a| {
            if (!self.graph.isWalkable(a.pos)) {
                self.dropped_observations += 1;
                continue;
            }
            const motion = try at.route(self.graph, self.allocator, a, self.cfg.arrival_threshold);
            const field = switch (motion) {
                .transit => &self.transit,
                .sink => &self.dest,
                .blocked => {
                    self.blocked_observations += 1;
                    continue;
                },
            };
            const vds = try self.graph.collectWithinRadiusBuf(a.pos, self.cfg.bandwidth);
            for (vds) |vd| {
                const w = dn.epanechnikov(vd.dist / self.cfg.bandwidth);
                if (w > 0) try field.accumulate(vd.voxel, w * weight);
            }
        }
    }
};
