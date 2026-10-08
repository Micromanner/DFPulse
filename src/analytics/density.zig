const std = @import("std");
const Voxel = @import("navgraph.zig").Voxel;

pub fn epanechnikov(u: f32) f32 {
    if (@abs(u) <= 1.0) return 0.75 * (1.0 - u * u);
    return 0.0;
}

pub const DensityField = struct {
    allocator: std.mem.Allocator,
    map: std.AutoHashMap(Voxel, f32),

    prune_buffer: std.ArrayList(Voxel) = .empty,

    pub fn init(allocator: std.mem.Allocator) DensityField {
        return .{
            .allocator = allocator,
            .map = std.AutoHashMap(Voxel, f32).init(allocator),
            .prune_buffer = .empty,
        };
    }
    pub fn deinit(self: *DensityField) void {
        self.map.deinit();
        self.prune_buffer.deinit(self.allocator);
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

    /// Bulk read: iterate every live (Voxel, density) entry. Used by the
    /// renderer (Sub-project C) to upload the field; A only point-reads.
    pub fn iterator(self: *DensityField) std.AutoHashMap(Voxel, f32).Iterator {
        return self.map.iterator();
    }

    pub fn decay(self: *DensityField, factor: f32) void {
        var it = self.map.valueIterator();
        while (it.next()) |val| val.* *= factor;
    }

    pub fn prune(self: *DensityField, eps: f32) !void {
        _ = try self.batchPrune(eps);
    }

    pub fn batchPrune(self: *DensityField, eps: f32) !usize {
        self.prune_buffer.clearRetainingCapacity();
        var it = self.map.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.* < eps) try self.prune_buffer.append(self.allocator, e.key_ptr.*);
        }
        for (self.prune_buffer.items) |k| _ = self.map.remove(k);
        return self.prune_buffer.items.len;
    }
};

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

test "DensityField.iterator yields all live voxels with their densities" {
    var f = DensityField.init(std.testing.allocator);
    defer f.deinit();
    try f.accumulate(.{ .x = 1, .y = 0, .z = 0 }, 0.5);
    try f.accumulate(.{ .x = 2, .y = 0, .z = 0 }, 0.25);
    var sum: f32 = 0;
    var n: usize = 0;
    var it = f.iterator();
    while (it.next()) |entry| {
        sum += entry.value_ptr.*;
        n += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), sum, 1e-6);
}
