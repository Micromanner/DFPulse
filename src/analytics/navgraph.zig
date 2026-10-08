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

fn allowsUp(k: TileKind) bool {
    return switch (k) {
        .up_stair, .updown_stair, .ramp => true,
        else => false,
    };
}
fn allowsDown(k: TileKind) bool {
    return switch (k) {
        .down_stair, .updown_stair, .ramp => true,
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

    pub fn neighbors(self: *NavGraph, v: Voxel, buf: *[6]Neighbor) []Neighbor {
        if (!self.isWalkable(v)) return buf[0..0];
        var n: usize = 0;

        const dirs = [_][2]i32{ .{ 1, 0 }, .{ -1, 0 }, .{ 0, 1 }, .{ 0, -1 } };
        for (dirs) |d| {
            const nv = Voxel{ .x = v.x + d[0], .y = v.y + d[1], .z = v.z };
            if (self.isWalkable(nv)) {
                buf[n] = .{ .voxel = nv, .cost = 1.0 };
                n += 1;
            }
        }

        const here = self.tileAt(v);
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

            var nbuf: [6]Neighbor = undefined;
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

test "neighbors: 4-connected horizontal to walkable tiles only" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    try g.setTile(.{ .x = 0, .y = 0, .z = 0 }, .floor);
    try g.setTile(.{ .x = 1, .y = 0, .z = 0 }, .floor); // walkable east
    // west/north/south left solid

    var buf: [6]Neighbor = undefined;
    const ns = g.neighbors(.{ .x = 0, .y = 0, .z = 0 }, &buf);
    try std.testing.expectEqual(@as(usize, 1), ns.len);
    try std.testing.expect(Voxel.eql(ns[0].voxel, .{ .x = 1, .y = 0, .z = 0 }));
    try std.testing.expectEqual(@as(f32, 1.0), ns[0].cost);
}

test "neighbors: stacked updown_stairs connect vertically at stair_penalty" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    g.stair_penalty = 2.0;
    try g.setTile(.{ .x = 0, .y = 0, .z = 0 }, .updown_stair);
    try g.setTile(.{ .x = 0, .y = 0, .z = 1 }, .updown_stair);

    var buf: [6]Neighbor = undefined;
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
    var buf: [6]Neighbor = undefined;
    const ns = g.neighbors(.{ .x = 0, .y = 0, .z = 1 }, &buf);
    try std.testing.expectEqual(@as(usize, 0), ns.len);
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
