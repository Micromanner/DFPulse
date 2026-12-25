const std = @import("std");

pub const Voxel = struct {
    x: i32,
    y: i32,
    z: i32,

    pub fn eql(a: Voxel, b: Voxel) bool {
        return a.x == b.x and a.y == b.y and a.z == b.z;
    }
};

pub const TileKind = enum(u8) {
    solid = 0,
    floor = 1,
    open = 2,
    up_stair = 3,
    down_stair = 4,
    updown_stair = 5,
    /// A ramp units can climb. The map source sends unusable ramps as floor.
    ramp = 6,

    pub fn isWalkable(k: TileKind) bool {
        return k != .solid;
    }

    pub fn fromInt(val: u8) ?TileKind {
        return switch (val) {
            0 => .solid,
            1 => .floor,
            2 => .open,
            3 => .up_stair,
            4 => .down_stair,
            5 => .updown_stair,
            6 => .ramp,
            else => null,
        };
    }
};

test "Voxel.eql compares all three axes" {
    try std.testing.expect(Voxel.eql(.{ .x = 1, .y = 2, .z = 3 }, .{ .x = 1, .y = 2, .z = 3 }));
    try std.testing.expect(!Voxel.eql(.{ .x = 1, .y = 2, .z = 3 }, .{ .x = 1, .y = 2, .z = 4 }));
}

test "TileKind.isWalkable: only solid is impassable" {
    try std.testing.expect(!TileKind.isWalkable(.solid));
    try std.testing.expect(TileKind.isWalkable(.floor));
    try std.testing.expect(TileKind.isWalkable(.updown_stair));
    try std.testing.expectEqual(TileKind.floor, TileKind.fromInt(1).?);
    try std.testing.expectEqual(TileKind.ramp, TileKind.fromInt(6).?);
    try std.testing.expect(TileKind.fromInt(99) == null);
}

pub const Neighbor = struct { voxel: Voxel, cost: f32 };

/// Upper bound on edges per voxel: 8 horizontal + 2 stair + 8 ramp-up + 8 ramp-down.
pub const max_neighbors = 26;

const Direction = struct { dx: i32, dy: i32, cost: f32 };

/// DF moves in 8 directions and lets units cut corners between walls. A
/// diagonal step covers (and takes) sqrt(2) times an orthogonal one.
const directions = [_]Direction{
    .{ .dx = 1, .dy = 0, .cost = 1.0 },
    .{ .dx = -1, .dy = 0, .cost = 1.0 },
    .{ .dx = 0, .dy = 1, .cost = 1.0 },
    .{ .dx = 0, .dy = -1, .cost = 1.0 },
    .{ .dx = 1, .dy = 1, .cost = std.math.sqrt2 },
    .{ .dx = 1, .dy = -1, .cost = std.math.sqrt2 },
    .{ .dx = -1, .dy = 1, .cost = std.math.sqrt2 },
    .{ .dx = -1, .dy = -1, .cost = std.math.sqrt2 },
};

fn allowsUp(k: TileKind) bool {
    return switch (k) {
        .up_stair, .updown_stair => true,
        else => false,
    };
}
fn allowsDown(k: TileKind) bool {
    return switch (k) {
        .down_stair, .updown_stair => true,
        else => false,
    };
}

pub const VoxelDist = struct { voxel: Voxel, dist: f32 };

const QItem = struct { v: Voxel, d: f32 };
fn cmpQItem(_: void, a: QItem, b: QItem) std.math.Order {
    return std.math.order(a.d, b.d);
}

pub const NavGraph = struct {
    allocator: std.mem.Allocator,
    tiles: std.AutoHashMap(Voxel, TileKind),
    stair_penalty: f32 = 2.0,

    scratch_best: std.AutoHashMap(Voxel, f32),
    scratch_pq: std.PriorityQueue(QItem, void, cmpQItem) = .empty,
    scratch_out: std.ArrayList(VoxelDist) = .empty,

    pub fn init(allocator: std.mem.Allocator) NavGraph {
        return .{
            .allocator = allocator,
            .tiles = std.AutoHashMap(Voxel, TileKind).init(allocator),
            .scratch_best = std.AutoHashMap(Voxel, f32).init(allocator),
            .scratch_pq = .empty,
            .scratch_out = .empty,
        };
    }

    pub fn deinit(self: *NavGraph) void {
        self.tiles.deinit();
        self.scratch_best.deinit();
        self.scratch_pq.deinit(self.allocator);
        self.scratch_out.deinit(self.allocator);
    }

    pub fn clear(self: *NavGraph) void {
        self.tiles.clearRetainingCapacity();
    }

    pub fn count(self: *NavGraph) usize {
        return self.tiles.count();
    }

    pub fn setTile(self: *NavGraph, v: Voxel, k: TileKind) !void {
        try self.tiles.put(v, k);
    }

    pub fn tileAt(self: *NavGraph, v: Voxel) TileKind {
        return self.tiles.get(v) orelse .solid;
    }

    pub fn isWalkable(self: *NavGraph, v: Voxel) bool {
        return self.tileAt(v).isWalkable();
    }

    pub fn neighbors(self: *NavGraph, v: Voxel, buf: *[max_neighbors]Neighbor) []Neighbor {
        if (!self.isWalkable(v)) return buf[0..0];
        var n: usize = 0;
        const here = self.tileAt(v);

        for (directions) |d| {
            const side = Voxel{ .x = v.x + d.dx, .y = v.y + d.dy, .z = v.z };
            if (self.isWalkable(side)) {
                buf[n] = .{ .voxel = side, .cost = d.cost };
                n += 1;
            }

            // A usable ramp leads to any walkable tile around its ramp top.
            if (here == .ramp) {
                const landing = Voxel{ .x = side.x, .y = side.y, .z = v.z + 1 };
                if (self.isWalkable(landing)) {
                    buf[n] = .{ .voxel = landing, .cost = self.stair_penalty };
                    n += 1;
                }
            }

            // Reverse ramp edge: v is a landing next to a ramp one level down.
            const ramp_below = Voxel{ .x = side.x, .y = side.y, .z = v.z - 1 };
            if (self.tileAt(ramp_below) == .ramp) {
                buf[n] = .{ .voxel = ramp_below, .cost = self.stair_penalty };
                n += 1;
            }
        }

        if (allowsUp(here)) {
            const up = Voxel{ .x = v.x, .y = v.y, .z = v.z + 1 };
            if (allowsDown(self.tileAt(up))) {
                buf[n] = .{ .voxel = up, .cost = self.stair_penalty };
                n += 1;
            }
        }
        if (allowsDown(here)) {
            const dn = Voxel{ .x = v.x, .y = v.y, .z = v.z - 1 };
            if (allowsUp(self.tileAt(dn))) {
                buf[n] = .{ .voxel = dn, .cost = self.stair_penalty };
                n += 1;
            }
        }
        return buf[0..n];
    }

    /// Reusable buffer inward/outward Dijkstra traversal (zero per-tick allocations).
    pub fn collectWithinRadiusBuf(
        self: *NavGraph,
        origin: Voxel,
        r: f32,
    ) ![]const VoxelDist {
        self.scratch_out.clearRetainingCapacity();
        if (!self.isWalkable(origin)) return self.scratch_out.items;

        self.scratch_best.clearRetainingCapacity();
        self.scratch_pq.clearRetainingCapacity();

        try self.scratch_best.put(origin, 0);
        try self.scratch_pq.push(self.allocator, .{ .v = origin, .d = 0 });

        while (self.scratch_pq.pop()) |item| {
            if (self.scratch_best.get(item.v)) |bd| {
                if (item.d > bd) continue; // stale entry
            }
            try self.scratch_out.append(self.allocator, .{ .voxel = item.v, .dist = item.d });

            var nbuf: [max_neighbors]Neighbor = undefined;
            const ns = self.neighbors(item.v, &nbuf);
            for (ns) |nb| {
                const nd = item.d + nb.cost;
                if (nd > r) continue;
                const prev = self.scratch_best.get(nb.voxel);
                if (prev == null or nd < prev.?) {
                    try self.scratch_best.put(nb.voxel, nd);
                    try self.scratch_pq.push(self.allocator, .{ .v = nb.voxel, .d = nd });
                }
            }
        }
        return self.scratch_out.items;
    }

    /// Legacy caller / test interface: returns owned slice.
    pub fn collectWithinRadius(
        self: *NavGraph,
        allocator: std.mem.Allocator,
        origin: Voxel,
        r: f32,
    ) ![]VoxelDist {
        const slice = try self.collectWithinRadiusBuf(origin, r);
        return allocator.dupe(VoxelDist, slice);
    }

    pub fn withinNetworkDistance(
        self: *NavGraph,
        allocator: std.mem.Allocator,
        a: Voxel,
        b: Voxel,
        max_dist: f32,
    ) !bool {
        _ = allocator;
        if (Voxel.eql(a, b)) return true;
        const out = try self.collectWithinRadiusBuf(a, max_dist);
        for (out) |vd| {
            if (Voxel.eql(vd.voxel, b)) return true;
        }
        return false;
    }
};

test "NavGraph: unset voxels are solid; set voxels report their kind" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    try g.setTile(.{ .x = 5, .y = 5, .z = 0 }, .floor);

    try std.testing.expectEqual(TileKind.floor, g.tileAt(.{ .x = 5, .y = 5, .z = 0 }));
    try std.testing.expectEqual(TileKind.solid, g.tileAt(.{ .x = 0, .y = 0, .z = 0 }));
    try std.testing.expect(g.isWalkable(.{ .x = 5, .y = 5, .z = 0 }));
    try std.testing.expect(!g.isWalkable(.{ .x = 0, .y = 0, .z = 0 }));
}

test "neighbors: horizontal edges lead to walkable tiles only" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    try g.setTile(.{ .x = 0, .y = 0, .z = 0 }, .floor);
    try g.setTile(.{ .x = 1, .y = 0, .z = 0 }, .floor); // walkable east
    // west/north/south left solid

    var buf: [max_neighbors]Neighbor = undefined;
    const ns = g.neighbors(.{ .x = 0, .y = 0, .z = 0 }, &buf);
    try std.testing.expectEqual(@as(usize, 1), ns.len);
    try std.testing.expect(Voxel.eql(ns[0].voxel, .{ .x = 1, .y = 0, .z = 0 }));
    try std.testing.expectEqual(@as(f32, 1.0), ns[0].cost);
}

test "neighbors: 8-connected, diagonals cost sqrt(2) and may cut corners" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    // Only two diagonal tiles; both orthogonal tiles between them are walls.
    try g.setTile(.{ .x = 0, .y = 0, .z = 0 }, .floor);
    try g.setTile(.{ .x = 1, .y = 1, .z = 0 }, .floor);

    var buf: [max_neighbors]Neighbor = undefined;
    const ns = g.neighbors(.{ .x = 0, .y = 0, .z = 0 }, &buf);
    try std.testing.expectEqual(@as(usize, 1), ns.len);
    try std.testing.expect(Voxel.eql(ns[0].voxel, .{ .x = 1, .y = 1, .z = 0 }));
    try std.testing.expectApproxEqAbs(@as(f32, 1.41421356), ns[0].cost, 1e-6);
}

test "neighbors: stacked updown_stairs connect vertically at stair_penalty" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    g.stair_penalty = 2.0;
    try g.setTile(.{ .x = 0, .y = 0, .z = 0 }, .updown_stair);
    try g.setTile(.{ .x = 0, .y = 0, .z = 1 }, .updown_stair);

    var buf: [max_neighbors]Neighbor = undefined;
    const ns = g.neighbors(.{ .x = 0, .y = 0, .z = 0 }, &buf);
    try std.testing.expectEqual(@as(usize, 1), ns.len);
    try std.testing.expect(Voxel.eql(ns[0].voxel, .{ .x = 0, .y = 0, .z = 1 }));
    try std.testing.expectEqual(@as(f32, 2.0), ns[0].cost);
}

test "neighbors: a plain floor does not connect vertically" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    try g.setTile(.{ .x = 0, .y = 0, .z = 1 }, .open);
    try g.setTile(.{ .x = 0, .y = 0, .z = 0 }, .open);
    var buf: [max_neighbors]Neighbor = undefined;
    const ns = g.neighbors(.{ .x = 0, .y = 0, .z = 1 }, &buf);
    try std.testing.expectEqual(@as(usize, 0), ns.len);
}

test "neighbors: ramp leads onto the landing above an adjacent wall, both ways" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    g.stair_penalty = 2.0;
    const ramp = Voxel{ .x = 0, .y = 0, .z = 0 };
    const landing = Voxel{ .x = 1, .y = 0, .z = 1 }; // above solid (1,0,0)
    try g.setTile(ramp, .ramp);
    try g.setTile(landing, .floor);

    var buf: [max_neighbors]Neighbor = undefined;
    const up = g.neighbors(ramp, &buf);
    try std.testing.expectEqual(@as(usize, 1), up.len);
    try std.testing.expect(Voxel.eql(up[0].voxel, landing));
    try std.testing.expectEqual(@as(f32, 2.0), up[0].cost);

    const down = g.neighbors(landing, &buf);
    try std.testing.expectEqual(@as(usize, 1), down.len);
    try std.testing.expect(Voxel.eql(down[0].voxel, ramp));
}

test "neighbors: a ramp does not connect to the tile straight above" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    try g.setTile(.{ .x = 0, .y = 0, .z = 0 }, .ramp);
    try g.setTile(.{ .x = 0, .y = 0, .z = 1 }, .ramp);

    var buf: [max_neighbors]Neighbor = undefined;
    try std.testing.expectEqual(@as(usize, 0), g.neighbors(.{ .x = 0, .y = 0, .z = 0 }, &buf).len);
}

test "neighbors: a ramp climbs diagonally, both ways" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    const ramp = Voxel{ .x = 0, .y = 0, .z = 0 };
    const landing = Voxel{ .x = 1, .y = 1, .z = 1 };
    try g.setTile(ramp, .ramp);
    try g.setTile(landing, .floor);

    var buf: [max_neighbors]Neighbor = undefined;
    const up = g.neighbors(ramp, &buf);
    try std.testing.expectEqual(@as(usize, 1), up.len);
    try std.testing.expect(Voxel.eql(up[0].voxel, landing));
    const down = g.neighbors(landing, &buf);
    try std.testing.expectEqual(@as(usize, 1), down.len);
    try std.testing.expect(Voxel.eql(down[0].voxel, ramp));
}

test "neighbors: worst case fits max_neighbors" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    var z: i32 = -1;
    while (z <= 1) : (z += 1) {
        var y: i32 = -1;
        while (y <= 1) : (y += 1) {
            var x: i32 = -1;
            while (x <= 1) : (x += 1) try g.setTile(.{ .x = x, .y = y, .z = z }, .ramp);
        }
    }
    var buf: [max_neighbors]Neighbor = undefined;
    const origin = Voxel{ .x = 0, .y = 0, .z = 0 };
    try std.testing.expectEqual(@as(usize, 24), g.neighbors(origin, &buf).len);
}

fn floorRow(g: *NavGraph, x0: i32, x1: i32) !void {
    var x = x0;
    while (x <= x1) : (x += 1) try g.setTile(.{ .x = x, .y = 0, .z = 0 }, .open);
}

test "collectWithinRadius: corridor distances, bounded by r, no wall crossing" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    try floorRow(&g, 0, 10); // open strip x=0..10 at y=0,z=0

    const out = try g.collectWithinRadius(std.testing.allocator, .{ .x = 0, .y = 0, .z = 0 }, 3.0);
    defer std.testing.allocator.free(out);

    // Reachable within network distance 3: x = 0,1,2,3  → 4 voxels
    try std.testing.expectEqual(@as(usize, 4), out.len);
    for (out) |vd| {
        try std.testing.expect(vd.dist <= 3.0);
        try std.testing.expectEqual(@as(f32, @floatFromInt(vd.voxel.x)), vd.dist);
    }
}

test "collectWithinRadius: solid floor below is never reached (no vertical bleed)" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    try g.setTile(.{ .x = 0, .y = 0, .z = 1 }, .open); // traffic tile
    // z=0 left solid (unset)

    const out = try g.collectWithinRadius(std.testing.allocator, .{ .x = 0, .y = 0, .z = 1 }, 5.0);
    defer std.testing.allocator.free(out);
    for (out) |vd| try std.testing.expect(vd.voxel.z != 0);
}

test "withinNetworkDistance: true for self, neighbor; false beyond reach" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    try floorRow(&g, 0, 5);
    const o = Voxel{ .x = 0, .y = 0, .z = 0 };
    try std.testing.expect(try g.withinNetworkDistance(std.testing.allocator, o, o, 1.0));
    try std.testing.expect(try g.withinNetworkDistance(std.testing.allocator, o, .{ .x = 1, .y = 0, .z = 0 }, 1.0));
    try std.testing.expect(!try g.withinNetworkDistance(std.testing.allocator, o, .{ .x = 3, .y = 0, .z = 0 }, 1.0));
}
