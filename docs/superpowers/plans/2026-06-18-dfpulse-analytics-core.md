# DFPulse Analytics Core (Sub-project A) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build a pure-Zig analytics core (topological 3D-KDE with exponential decay and transit/sink separation) that passes the four `research.md` §5 validation tests via `zig build test`.

**Architecture:** Five focused modules under `src/analytics/` behind three swappable interfaces (nav graph, density field, scenario source). A bounded Dijkstra over a voxel nav graph spreads an Epanechnikov kernel into one of two sparse density fields (transit vs sink) per agent per tick; a periodic global decay pass bounds growth. No Raylib, no sockets. `src/main.zig` is untouched.

**Tech Stack:** Zig 0.16.0, `std` only (AutoHashMap, PriorityQueue, testing). No third-party deps.

**Spec:** `docs/superpowers/specs/2026-06-18-dfpulse-analytics-core-design.md`

## Global Constraints

- **Zig 0.16.0.** `std.ArrayList(T)` is **unmanaged**: construct with `.empty` (or `= .{}`), and pass the allocator to every method — `list.append(allocator, x)`, `list.deinit(allocator)`, `list.toOwnedSlice(allocator)`. `std.AutoHashMap(K,V)` is **managed** (allocator at `init`, no allocator on `put`/`get`). If the compiler reports a std signature mismatch, adjust the call site — treat std API drift as expected TDD friction, not a plan defect.
- **Purity:** modules under `src/analytics/` must not import `raylib.h`, sockets, or `src/main.zig`. No file I/O.
- **Density values are `f32`** (matches the future GPU texture in Sub-project C).
- **Determinism:** agents are processed in ascending `id` order so floating-point sums are reproducible.
- **Voxel keys are `Voxel{ x:i32, y:i32, z:i32 }` structs** — never the `u16` bit-packing used in `src/main.zig` (it overflows for coords > 65535 / negative).
- **Density is relative** (no KDE normalization constant).
- **Every commit message ends with the trailer** `Co-Authored-By: Claude Opus 4.8 (1M context) <noreply@anthropic.com>`.
- **DF Z convention:** higher `z` = physically higher. "Floor above solid rock" means traffic at `z=1`, rock at `z=0`.

---

### Task 1: Test harness + core types (`Voxel`, `TileKind`)

**Files:**
- Create: `src/analytics/navgraph.zig`
- Create: `src/analytics/tests.zig`
- Modify: `build.zig` (add a `test` step)

**Interfaces:**
- Produces: `Voxel = struct { x:i32, y:i32, z:i32, pub fn eql(a,b) bool }`; `TileKind = enum { solid, floor, open, up_stair, down_stair, updown_stair, ramp }` with `pub fn isWalkable(k) bool`.

- [ ] **Step 1: Write the failing tests** — append to `src/analytics/navgraph.zig`:

```zig
const std = @import("std");

pub const Voxel = struct {
    x: i32,
    y: i32,
    z: i32,

    pub fn eql(a: Voxel, b: Voxel) bool {
        return a.x == b.x and a.y == b.y and a.z == b.z;
    }
};

pub const TileKind = enum {
    solid,
    floor,
    open,
    up_stair,
    down_stair,
    updown_stair,
    ramp,

    pub fn isWalkable(k: TileKind) bool {
        return k != .solid;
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
}
```

- [ ] **Step 2: Create the test aggregator** — `src/analytics/tests.zig`:

```zig
// Pulls every analytics module's tests into a single `zig build test` run.
test {
    _ = @import("navgraph.zig");
}
```

- [ ] **Step 3: Wire the `test` step into `build.zig`** — insert immediately before the final closing `}` of `pub fn build`:

```zig
    // --- Analytics unit tests (pure Zig, no Raylib/sockets) ---
    const analytics_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/analytics/tests.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_analytics_tests = b.addRunArtifact(analytics_tests);
    const test_step = b.step("test", "Run analytics unit tests");
    test_step.dependOn(&run_analytics_tests.step);
```

- [ ] **Step 4: Run the tests to verify they pass**

Run: `zig build test`
Expected: build succeeds, no test failures (both tests pass).

- [ ] **Step 5: Commit**

```bash
git add src/analytics/navgraph.zig src/analytics/tests.zig build.zig
git commit -m "feat(analytics): test harness + Voxel/TileKind core types

Co-Authored-By: Claude Opus 4.8 (1M context) <noreply@anthropic.com>"
```

---

### Task 2: `NavGraph` storage + `isWalkable`/`tileAt`

**Files:**
- Modify: `src/analytics/navgraph.zig`

**Interfaces:**
- Consumes: `Voxel`, `TileKind` (Task 1).
- Produces: `NavGraph = struct { tiles: AutoHashMap(Voxel,TileKind), stair_penalty: f32 = 2.0 }` with `init(allocator)`, `deinit()`, `setTile(v, k) !void`, `tileAt(v) TileKind` (absent ⇒ `.solid`), `isWalkable(v) bool`.

- [ ] **Step 1: Write the failing test** — append to `src/analytics/navgraph.zig`:

```zig
test "NavGraph: unset voxels are solid; set voxels report their kind" {
    var g = NavGraph.init(std.testing.allocator);
    defer g.deinit();
    try g.setTile(.{ .x = 5, .y = 5, .z = 0 }, .floor);

    try std.testing.expectEqual(TileKind.floor, g.tileAt(.{ .x = 5, .y = 5, .z = 0 }));
    try std.testing.expectEqual(TileKind.solid, g.tileAt(.{ .x = 0, .y = 0, .z = 0 }));
    try std.testing.expect(g.isWalkable(.{ .x = 5, .y = 5, .z = 0 }));
    try std.testing.expect(!g.isWalkable(.{ .x = 0, .y = 0, .z = 0 }));
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `zig build test`
Expected: FAIL — `NavGraph` is undefined.

- [ ] **Step 3: Write minimal implementation** — append to `src/analytics/navgraph.zig`:

```zig
pub const NavGraph = struct {
    tiles: std.AutoHashMap(Voxel, TileKind),
    stair_penalty: f32 = 2.0,

    pub fn init(allocator: std.mem.Allocator) NavGraph {
        return .{ .tiles = std.AutoHashMap(Voxel, TileKind).init(allocator) };
    }

    pub fn deinit(self: *NavGraph) void {
        self.tiles.deinit();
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
};
```

- [ ] **Step 4: Run test to verify it passes**

Run: `zig build test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/analytics/navgraph.zig
git commit -m "feat(analytics): NavGraph tile storage with solid-by-default

Co-Authored-By: Claude Opus 4.8 (1M context) <noreply@anthropic.com>"
```

---

### Task 3: `NavGraph.neighbors` (edge rule)

**Files:**
- Modify: `src/analytics/navgraph.zig`

**Interfaces:**
- Produces: `Neighbor = struct { voxel: Voxel, cost: f32 }`; `neighbors(self, v, buf: *[6]Neighbor) []Neighbor`. Horizontal = 4-connected (N/S/E/W) to walkable tiles, cost `1.0`. Vertical = `stair_penalty` when `allowsUp(here) and allowsDown(above)` (and symmetrically down). `up_stair`/`updown_stair`/`ramp` allow up; `down_stair`/`updown_stair`/`ramp` allow down.

- [ ] **Step 1: Write the failing tests** — append to `src/analytics/navgraph.zig`:

```zig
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
```

- [ ] **Step 2: Run test to verify it fails**

Run: `zig build test`
Expected: FAIL — `Neighbor`/`neighbors` undefined.

- [ ] **Step 3: Write minimal implementation** — add to `src/analytics/navgraph.zig` (the two free helpers at file scope, and `Neighbor` + `neighbors` inside the `NavGraph` struct):

```zig
pub const Neighbor = struct { voxel: Voxel, cost: f32 };

fn allowsUp(k: TileKind) bool {
    return switch (k) { .up_stair, .updown_stair, .ramp => true, else => false };
}
fn allowsDown(k: TileKind) bool {
    return switch (k) { .down_stair, .updown_stair, .ramp => true, else => false };
}
```

Inside `NavGraph`:

```zig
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
```

- [ ] **Step 4: Run test to verify it passes**

Run: `zig build test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/analytics/navgraph.zig
git commit -m "feat(analytics): NavGraph 4-connected + stair adjacency rule

Co-Authored-By: Claude Opus 4.8 (1M context) <noreply@anthropic.com>"
```

---

### Task 4: Bounded Dijkstra — `collectWithinRadius` + `withinNetworkDistance`

**Files:**
- Modify: `src/analytics/navgraph.zig`

**Interfaces:**
- Produces: `VoxelDist = struct { voxel: Voxel, dist: f32 }`; `collectWithinRadius(self, allocator, origin, r) ![]VoxelDist` (caller frees with `allocator.free`; includes `origin` at dist 0; excludes voxels with `d_N > r`); `withinNetworkDistance(self, allocator, a, b, max_dist) !bool`.

- [ ] **Step 1: Write the failing tests** — append to `src/analytics/navgraph.zig`:

```zig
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
```

- [ ] **Step 2: Run test to verify it fails**

Run: `zig build test`
Expected: FAIL — `collectWithinRadius`/`withinNetworkDistance` undefined.

- [ ] **Step 3: Write minimal implementation** — add `VoxelDist` + a queue item/comparator at file scope, and the two methods inside `NavGraph`:

```zig
pub const VoxelDist = struct { voxel: Voxel, dist: f32 };

const QItem = struct { v: Voxel, d: f32 };
fn cmpQItem(_: void, a: QItem, b: QItem) std.math.Order {
    return std.math.order(a.d, b.d);
}
```

Inside `NavGraph`:

```zig
    pub fn collectWithinRadius(
        self: *NavGraph,
        allocator: std.mem.Allocator,
        origin: Voxel,
        r: f32,
    ) ![]VoxelDist {
        var out: std.ArrayList(VoxelDist) = .empty;
        errdefer out.deinit(allocator);
        if (!self.isWalkable(origin)) return try out.toOwnedSlice(allocator);

        var best = std.AutoHashMap(Voxel, f32).init(allocator);
        defer best.deinit();
        var pq = std.PriorityQueue(QItem, void, cmpQItem).init(allocator, {});
        defer pq.deinit();

        try best.put(origin, 0);
        try pq.add(.{ .v = origin, .d = 0 });

        while (pq.removeOrNull()) |item| {
            if (best.get(item.v)) |bd| {
                if (item.d > bd) continue; // stale entry
            }
            try out.append(allocator, .{ .voxel = item.v, .dist = item.d });

            var nbuf: [6]Neighbor = undefined;
            const ns = self.neighbors(item.v, &nbuf);
            for (ns) |nb| {
                const nd = item.d + nb.cost;
                if (nd > r) continue;
                const prev = best.get(nb.voxel);
                if (prev == null or nd < prev.?) {
                    try best.put(nb.voxel, nd);
                    try pq.add(.{ .v = nb.voxel, .d = nd });
                }
            }
        }
        return try out.toOwnedSlice(allocator);
    }

    pub fn withinNetworkDistance(
        self: *NavGraph,
        allocator: std.mem.Allocator,
        a: Voxel,
        b: Voxel,
        max_dist: f32,
    ) !bool {
        if (Voxel.eql(a, b)) return true;
        const out = try self.collectWithinRadius(allocator, a, max_dist);
        defer allocator.free(out);
        for (out) |vd| {
            if (Voxel.eql(vd.voxel, b)) return true;
        }
        return false;
    }
```

- [ ] **Step 4: Run test to verify it passes**

Run: `zig build test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/analytics/navgraph.zig
git commit -m "feat(analytics): bounded Dijkstra over the nav graph

Co-Authored-By: Claude Opus 4.8 (1M context) <noreply@anthropic.com>"
```

---

### Task 5: Epanechnikov kernel + `DensityField` accumulate/get

**Files:**
- Create: `src/analytics/density.zig`
- Modify: `src/analytics/tests.zig` (register the module)

**Interfaces:**
- Consumes: `Voxel` (from `navgraph.zig`).
- Produces: `epanechnikov(u: f32) f32`; `DensityField = struct { map: AutoHashMap(Voxel,f32) }` with `init(allocator)`, `deinit()`, `accumulate(v, w) !void`, `get(v) f32`, `count() usize`.

- [ ] **Step 1: Register the new module** — `src/analytics/tests.zig` becomes:

```zig
test {
    _ = @import("navgraph.zig");
    _ = @import("density.zig");
}
```

- [ ] **Step 2: Write the failing tests** — create `src/analytics/density.zig`:

```zig
const std = @import("std");
const Voxel = @import("navgraph.zig").Voxel;

test "epanechnikov: peak at 0, zero at and beyond support" {
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), epanechnikov(0.0), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), epanechnikov(1.0), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), epanechnikov(1.5), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5625), epanechnikov(0.5), 1e-6); // 0.75*(1-0.25)
}

test "DensityField: accumulate sums; get returns 0 for absent" {
    var f = DensityField.init(std.testing.allocator);
    defer f.deinit();
    const v = Voxel{ .x = 1, .y = 1, .z = 0 };
    try std.testing.expectEqual(@as(f32, 0.0), f.get(v));
    try f.accumulate(v, 0.5);
    try f.accumulate(v, 0.25);
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), f.get(v), 1e-6);
    try std.testing.expectEqual(@as(usize, 1), f.count());
}
```

- [ ] **Step 3: Run test to verify it fails**

Run: `zig build test`
Expected: FAIL — `epanechnikov`/`DensityField` undefined.

- [ ] **Step 4: Write minimal implementation** — append to `src/analytics/density.zig`:

```zig
pub fn epanechnikov(u: f32) f32 {
    if (@abs(u) <= 1.0) return 0.75 * (1.0 - u * u);
    return 0.0;
}

pub const DensityField = struct {
    allocator: std.mem.Allocator,
    map: std.AutoHashMap(Voxel, f32),

    pub fn init(allocator: std.mem.Allocator) DensityField {
        return .{ .allocator = allocator, .map = std.AutoHashMap(Voxel, f32).init(allocator) };
    }
    pub fn deinit(self: *DensityField) void {
        self.map.deinit();
    }
    pub fn accumulate(self: *DensityField, v: Voxel, w: f32) !void {
        const gop = try self.map.getOrPut(v);
        if (!gop.found_existing) gop.value_ptr.* = 0;
        gop.value_ptr.* += w;
    }
    pub fn get(self: *DensityField, v: Voxel) f32 {
        return self.map.get(v) orelse 0.0;
    }
    pub fn count(self: *DensityField) usize {
        return self.map.count();
    }
};
```

- [ ] **Step 5: Run test to verify it passes**

Run: `zig build test`
Expected: PASS.

- [ ] **Step 6: Commit**

```bash
git add src/analytics/density.zig src/analytics/tests.zig
git commit -m "feat(analytics): Epanechnikov kernel + sparse DensityField

Co-Authored-By: Claude Opus 4.8 (1M context) <noreply@anthropic.com>"
```

---

### Task 6: `DensityField` decay + prune (+ convergence behavior)

**Files:**
- Modify: `src/analytics/density.zig`

**Interfaces:**
- Produces: `decay(self, factor: f32) void`; `prune(self, eps: f32) !void` (removes voxels with value `< eps`).

- [ ] **Step 1: Write the failing tests** — append to `src/analytics/density.zig`:

```zig
test "decay multiplies all voxels; prune removes sub-epsilon" {
    var f = DensityField.init(std.testing.allocator);
    defer f.deinit();
    const v = Voxel{ .x = 0, .y = 0, .z = 0 };
    try f.accumulate(v, 1.0);
    f.decay(0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), f.get(v), 1e-6);
    f.decay(0.0001);
    try f.prune(1e-3);
    try std.testing.expectEqual(@as(usize, 0), f.count());
}

test "accumulate-then-decay converges to a finite fixed point" {
    var f = DensityField.init(std.testing.allocator);
    defer f.deinit();
    const v = Voxel{ .x = 0, .y = 0, .z = 0 };
    const lambda: f32 = 0.05;
    const factor = std.math.exp(-lambda);
    const input: f32 = 0.75;
    // Per tick: decay then accumulate. Steady state D* = input/(1 - e^-lambda).
    var i: usize = 0;
    while (i < 500) : (i += 1) {
        f.decay(factor);
        try f.accumulate(v, input);
    }
    const expected = input / (1.0 - factor);
    try std.testing.expectApproxEqAbs(expected, f.get(v), 1e-2);
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `zig build test`
Expected: FAIL — `decay`/`prune` undefined.

- [ ] **Step 3: Write minimal implementation** — add inside `DensityField`:

```zig
    pub fn decay(self: *DensityField, factor: f32) void {
        var it = self.map.valueIterator();
        while (it.next()) |val| val.* *= factor;
    }

    pub fn prune(self: *DensityField, eps: f32) !void {
        var to_remove: std.ArrayList(Voxel) = .empty;
        defer to_remove.deinit(self.allocator);
        var it = self.map.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.* < eps) try to_remove.append(self.allocator, e.key_ptr.*);
        }
        for (to_remove.items) |k| _ = self.map.remove(k);
    }
```

- [ ] **Step 4: Run test to verify it passes**

Run: `zig build test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/analytics/density.zig
git commit -m "feat(analytics): DensityField exponential decay + prune

Co-Authored-By: Claude Opus 4.8 (1M context) <noreply@anthropic.com>"
```

---

### Task 7: `attribution.route` — transit/sink/blocked classifier

**Files:**
- Create: `src/analytics/attribution.zig`
- Modify: `src/analytics/tests.zig`

**Interfaces:**
- Consumes: `Voxel`, `NavGraph` (`navgraph.zig`).
- Produces: `Agent = struct { id:u32, pos:Voxel, goal:?Voxel, path_resolved:bool }`; `Motion = enum { transit, sink, blocked }`; `route(graph: *NavGraph, allocator, agent: Agent, arrival_threshold: f32) !Motion`.

- [ ] **Step 1: Register the module** — `src/analytics/tests.zig`:

```zig
test {
    _ = @import("navgraph.zig");
    _ = @import("density.zig");
    _ = @import("attribution.zig");
}
```

- [ ] **Step 2: Write the failing tests** — create `src/analytics/attribution.zig`:

```zig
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
```

- [ ] **Step 3: Run test to verify it fails**

Run: `zig build test`
Expected: FAIL — `Agent`/`Motion`/`route` undefined.

- [ ] **Step 4: Write minimal implementation** — append to `src/analytics/attribution.zig`:

```zig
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
    if (!graph.isWalkable(goal)) return .blocked;
    if (!agent.path_resolved) return .blocked;
    if (try graph.withinNetworkDistance(allocator, agent.pos, goal, arrival_threshold)) return .sink;
    return .transit;
}
```

- [ ] **Step 5: Run test to verify it passes**

Run: `zig build test`
Expected: PASS.

- [ ] **Step 6: Commit**

```bash
git add src/analytics/attribution.zig src/analytics/tests.zig
git commit -m "feat(analytics): transit/sink/blocked attribution rule

Co-Authored-By: Claude Opus 4.8 (1M context) <noreply@anthropic.com>"
```

---

### Task 8: `Engine` — config, `tick`, decay timing, determinism

**Files:**
- Create: `src/analytics/engine.zig`
- Modify: `src/analytics/tests.zig`

**Interfaces:**
- Consumes: `NavGraph`, `Voxel` (`navgraph.zig`), `DensityField`, `epanechnikov` (`density.zig`), `Agent`, `Motion`, `route` (`attribution.zig`).
- Produces: `Config = struct { lambda:f32=0.05, decay_interval:i64=1, bandwidth:f32=4, stair_penalty:f32=2.0, arrival_threshold:f32=1, prune_eps:f32=1e-3 }`; `Engine = struct { graph:*NavGraph, transit:DensityField, dest:DensityField, cfg:Config, last_decay_tick:i64, has_decayed:bool, dropped_observations:u64 }` with `init(allocator, graph:*NavGraph, cfg)`, `deinit()`, `tick(obs: []const Agent, now: i64) !void`, `transitAt(v) f32`, `destAt(v) f32`.

- [ ] **Step 1: Register the module** — `src/analytics/tests.zig`:

```zig
test {
    _ = @import("navgraph.zig");
    _ = @import("density.zig");
    _ = @import("attribution.zig");
    _ = @import("engine.zig");
}
```

- [ ] **Step 2: Write the failing tests** — create `src/analytics/engine.zig`:

```zig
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
    try std.testing.expectApproxEqAbs(d100, d200, 0.05); // converged, finite
}
```

- [ ] **Step 3: Run test to verify it fails**

Run: `zig build test`
Expected: FAIL — `Engine`/`Config` undefined.

- [ ] **Step 4: Write minimal implementation** — append to `src/analytics/engine.zig`:

```zig
pub const Config = struct {
    lambda: f32 = 0.05,
    decay_interval: i64 = 1,
    bandwidth: f32 = 4,
    stair_penalty: f32 = 2.0,
    arrival_threshold: f32 = 1,
    prune_eps: f32 = 1e-3,
};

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
    has_decayed: bool = false,
    dropped_observations: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, graph: *NavGraph, cfg: Config) Engine {
        graph.stair_penalty = cfg.stair_penalty;
        return .{
            .allocator = allocator,
            .graph = graph,
            .transit = dn.DensityField.init(allocator),
            .dest = dn.DensityField.init(allocator),
            .cfg = cfg,
        };
    }

    pub fn deinit(self: *Engine) void {
        self.transit.deinit();
        self.dest.deinit();
    }

    pub fn transitAt(self: *Engine, v: Voxel) f32 {
        return self.transit.get(v);
    }
    pub fn destAt(self: *Engine, v: Voxel) f32 {
        return self.dest.get(v);
    }

    pub fn tick(self: *Engine, obs: []const Agent, now: i64) !void {
        // --- Decay phase (research §2.2) ---
        if (!self.has_decayed) {
            self.last_decay_tick = now;
            self.has_decayed = true;
        } else if (now - self.last_decay_tick >= self.cfg.decay_interval) {
            var elapsed = now - self.last_decay_tick;
            if (elapsed < 0) elapsed = 0; // non-monotonic guard
            const factor = std.math.exp(-self.cfg.lambda * @as(f32, @floatFromInt(elapsed)));
            self.transit.decay(factor);
            self.dest.decay(factor);
            try self.transit.prune(self.cfg.prune_eps);
            try self.dest.prune(self.cfg.prune_eps);
            self.last_decay_tick = now;
        }

        // --- Dedupe by id (last wins), then stable sort by id ---
        var dedup = std.AutoHashMap(u32, Agent).init(self.allocator);
        defer dedup.deinit();
        for (obs) |a| try dedup.put(a.id, a);

        var list: std.ArrayList(Agent) = .empty;
        defer list.deinit(self.allocator);
        var it = dedup.valueIterator();
        while (it.next()) |a| try list.append(self.allocator, a.*);
        std.mem.sort(Agent, list.items, {}, cmpAgentId);

        // --- Accumulation phase ---
        for (list.items) |a| {
            if (!self.graph.isWalkable(a.pos)) {
                self.dropped_observations += 1;
                continue;
            }
            const motion = try at.route(self.graph, self.allocator, a, self.cfg.arrival_threshold);
            const field = switch (motion) {
                .transit => &self.transit,
                .sink, .blocked => &self.dest,
            };
            const vds = try self.graph.collectWithinRadius(self.allocator, a.pos, self.cfg.bandwidth);
            defer self.allocator.free(vds);
            for (vds) |vd| {
                const w = dn.epanechnikov(vd.dist / self.cfg.bandwidth);
                if (w > 0) try field.accumulate(vd.voxel, w);
            }
        }
    }
};
```

- [ ] **Step 5: Run test to verify it passes**

Run: `zig build test`
Expected: PASS.

- [ ] **Step 6: Commit**

```bash
git add src/analytics/engine.zig src/analytics/tests.zig
git commit -m "feat(analytics): Engine tick orchestration (decay + KDE + attribution)

Co-Authored-By: Claude Opus 4.8 (1M context) <noreply@anthropic.com>"
```

---

### Task 9: Scenario builders (`fillRect`, `stairColumn`, `runTicks`)

**Files:**
- Create: `src/analytics/scenario.zig`
- Modify: `src/analytics/tests.zig`

**Interfaces:**
- Consumes: `NavGraph`, `Voxel` (`navgraph.zig`), `Engine` (`engine.zig`), `Agent` (`attribution.zig`).
- Produces: `fillRect(g: *NavGraph, z, x0, y0, x1, y1, kind) !void`; `stairColumn(g: *NavGraph, x, y, z0, z1) !void` (fills `updown_stair`); `runTicks(e: *Engine, agents: []const Agent, ticks: usize, start: i64) !void`.

- [ ] **Step 1: Register the module** — `src/analytics/tests.zig`:

```zig
test {
    _ = @import("navgraph.zig");
    _ = @import("density.zig");
    _ = @import("attribution.zig");
    _ = @import("engine.zig");
    _ = @import("scenario.zig");
}
```

- [ ] **Step 2: Write the failing tests** — create `src/analytics/scenario.zig`:

```zig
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
```

- [ ] **Step 3: Run test to verify it fails**

Run: `zig build test`
Expected: FAIL — `fillRect`/`stairColumn` undefined.

- [ ] **Step 4: Write minimal implementation** — append to `src/analytics/scenario.zig`:

```zig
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
```

- [ ] **Step 5: Run test to verify it passes**

Run: `zig build test`
Expected: PASS.

- [ ] **Step 6: Commit**

```bash
git add src/analytics/scenario.zig src/analytics/tests.zig
git commit -m "feat(analytics): synthetic scenario builders

Co-Authored-By: Claude Opus 4.8 (1M context) <noreply@anthropic.com>"
```

---

### Task 10: Validation Test 1 — Stationary Idle (Infinite Accumulation)

**Files:**
- Create: `src/analytics/validation.zig`
- Modify: `src/analytics/tests.zig`

**Interfaces:**
- Consumes: all prior modules.

- [ ] **Step 1: Register the module** — `src/analytics/tests.zig` adds the line `_ = @import("validation.zig");` inside the `test { ... }` block.

- [ ] **Step 2: Write the test** — create `src/analytics/validation.zig`:

```zig
const std = @import("std");
const ng = @import("navgraph.zig");
const Voxel = ng.Voxel;
const NavGraph = ng.NavGraph;
const Engine = @import("engine.zig").Engine;
const Agent = @import("attribution.zig").Agent;
const scn = @import("scenario.zig");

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
```

- [ ] **Step 3: Run the test**

Run: `zig build test`
Expected: PASS. (If it fails because `d_b > d_a` keeps climbing, decay is not wired — revisit Task 8's decay phase.)

- [ ] **Step 4: Commit**

```bash
git add src/analytics/validation.zig src/analytics/tests.zig
git commit -m "test(analytics): VALIDATION 1 Stationary Idle (decay bounds density)

Co-Authored-By: Claude Opus 4.8 (1M context) <noreply@anthropic.com>"
```

---

### Task 11: Validation Test 2 — Parallel Floor (Topographic Leakage)

**Files:**
- Modify: `src/analytics/validation.zig`

- [ ] **Step 1: Write the test** — append to `src/analytics/validation.zig`:

```zig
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
```

- [ ] **Step 2: Run the test**

Run: `zig build test`
Expected: PASS. (Failure here means the kernel reached `z=0` — the nav graph wrongly created a vertical edge; revisit Task 3's `allowsUp`/`allowsDown`.)

- [ ] **Step 3: Commit**

```bash
git add src/analytics/validation.zig
git commit -m "test(analytics): VALIDATION 2 Parallel Floor (no vertical bleed)

Co-Authored-By: Claude Opus 4.8 (1M context) <noreply@anthropic.com>"
```

---

### Task 12: Validation Test 3 — Unreachable Starvation (Intent Polluting)

**Files:**
- Modify: `src/analytics/validation.zig`

- [ ] **Step 1: Write the test** — append to `src/analytics/validation.zig`:

```zig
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
```

- [ ] **Step 2: Run the test**

Run: `zig build test`
Expected: PASS. (Failure — non-zero at the seed — means density was written to the goal speculatively; revisit Task 8 accumulation, which must only write at `a.pos`.)

- [ ] **Step 3: Commit**

```bash
git add src/analytics/validation.zig
git commit -m "test(analytics): VALIDATION 3 Unreachable Starvation (no speculative dest)

Co-Authored-By: Claude Opus 4.8 (1M context) <noreply@anthropic.com>"
```

---

### Task 13: Validation Test 4 — Spiral Staircase (Vertical column coherence)

**Files:**
- Modify: `src/analytics/validation.zig`

- [ ] **Step 1: Write the test** — append to `src/analytics/validation.zig`:

```zig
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
    //     above bedroom noise": a bare shaft>noise_max comparison is meaningless
    //     here because idle (sink) noise contributes exactly 0 transit.
    z = 0;
    while (z <= 4) : (z += 1) {
        try std.testing.expect(e.transitAt(.{ .x = 0, .y = 0, .z = z }) > 0); // column unbroken
        try std.testing.expectEqual(@as(f32, 0.0), e.transitAt(.{ .x = 2, .y = 0, .z = z })); // idle floor: no transit
        try std.testing.expect(e.destAt(.{ .x = 2, .y = 0, .z = z }) > 0); // but the floor IS active (sink)
    }
}
```

- [ ] **Step 2: Run the test**

Run: `zig build test`
Expected: PASS. (Failure — a shaft level reads 0, breaking the column — means vertical spread along stacked `updown_stair` isn't connected; revisit Task 3/Task 4.)

- [ ] **Step 3: Commit**

```bash
git add src/analytics/validation.zig
git commit -m "test(analytics): VALIDATION 4 Spiral Staircase (coherent vertical column)

Co-Authored-By: Claude Opus 4.8 (1M context) <noreply@anthropic.com>"
```

---

## Definition of Done

- `zig build test` is green, including all four `VALIDATION` tests.
- No module under `src/analytics/` imports Raylib or sockets.
- `src/main.zig` is unchanged.
- The three interfaces (`NavGraph`, `DensityField`, scenario builders) are concrete and ready for Sub-projects B (live data) and C (rendering) to bind against.

## Spec Coverage Check

- §1 topology → Tasks 2–4 (nav graph, edge rule, bounded Dijkstra); proven by VALIDATION 2 + 4.
- §2 decayed KDE → Tasks 5–6 (kernel, accumulate, decay/prune); proven by VALIDATION 1.
- §3 transit/sink → Task 7 (route) + Task 8 (engine routing); proven by VALIDATION 1, 3, 4.
- §4 parameters → Task 8 `Config`.
- §5 validation tests → Tasks 10–13.
- Edge cases (§9 of spec): off-graph drop (Task 8 test), non-monotonic `now` (Task 8 decay guard), goal-not-in-graph ⇒ blocked (Task 7 test), determinism via id-sort (Task 8), `Voxel` i32 keys (Task 1), prune/underflow (Task 6).
