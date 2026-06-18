// Pulls every analytics module's tests into a single `zig build test` run.
test {
    _ = @import("navgraph.zig");
    _ = @import("density.zig");
    _ = @import("attribution.zig");
    _ = @import("engine.zig");
    _ = @import("scenario.zig");
    _ = @import("validation.zig");
}
