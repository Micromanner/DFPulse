const std = @import("std");

var global_df_path: ?[]const u8 = null;

fn copyScript(step: *std.Build.Step, options: std.Build.Step.MakeOptions) anyerror!void {
    _ = options;
    const b = step.owner;

    if (global_df_path) |df_path| {
        const src = "streamPaths.lua";
        const dest_dir = b.fmt("{s}/dfhack-config/scripts", .{df_path});

        // 1. Open the destination directory
        var dir = try b.build_root.handle.openDir(b.graph.io, dest_dir, .{});
        defer dir.close(b.graph.io);

        // 2. Natively copy streamPaths.lua using the correct Zig 0.16 parameter order
        try b.build_root.handle.copyFile(src, dir, "streamPaths.lua", b.graph.io, .{});

        std.log.info("DFPulse: Successfully installed streamPaths.lua to {s}/streamPaths.lua", .{dest_dir});
    }
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // A plain `zig build` must produce the fast visualizer (Debug collapses at
    // fort scale), while tests keep Debug safety checks unless overridden.
    // (standardOptimizeOption's preferred mode only applies with -Drelease.)
    const optimize_override = b.option(std.builtin.OptimizeMode, "optimize", "Prioritize performance, safety, or binary size");
    const optimize = optimize_override orelse .ReleaseFast;
    const test_optimize = optimize_override orelse .Debug;

    const exe = b.addExecutable(.{
        .name = "DFPulse",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const target_os = target.result.os.tag;

    // Raylib is fetched and compiled from source via the Zig package manager
    // (see build.zig.zon). Linking the static artifact also propagates its
    // include path, so `@cImport(@cInclude("raylib.h"))` in src/ resolves,
    // and its Win32 system-library deps (gdi32/winmm/user32/shell32) come along.
    const raylib_dep = b.dependency("raylib", .{
        .target = target,
        .optimize = optimize,
    });
    exe.root_module.linkLibrary(raylib_dep.artifact("raylib"));
    exe.root_module.link_libc = true;

    if (target_os == .windows) {
        // Winsock, for the socket code in src/main.zig (not pulled by raylib).
        exe.root_module.linkSystemLibrary("ws2_32", .{});
        exe.root_module.linkSystemLibrary("opengl32", .{});
    }

    b.installArtifact(exe);

    // Run execution step
    const run_cmd = b.addRunArtifact(exe);
    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);

    // --- Install Script Step ---
    var env_df_path: ?[]const u8 = null;

    // 1. Try to read DF_PATH from a local .env file first
    if (b.build_root.handle.openFile(b.graph.io, ".env", .{})) |file| {
        defer file.close(b.graph.io);
        if (file.stat(b.graph.io)) |stat| {
            const size = @min(1024, stat.size);
            var buf: [1024]u8 = undefined;
            const slice = buf[0..size];
            if (file.readPositionalAll(b.graph.io, slice, 0)) |_| {
                var lines = std.mem.splitScalar(u8, slice, '\n');
                while (lines.next()) |line| {
                    const trimmed = std.mem.trim(u8, line, "\r\n ");
                    if (std.mem.startsWith(u8, trimmed, "DF_PATH=")) {
                        const val = trimmed["DF_PATH=".len..];
                        const clean_val = std.mem.trim(u8, val, "\"'");
                        env_df_path = b.allocator.dupe(u8, clean_val) catch @panic("OOM");
                        break;
                    }
                }
            } else |_| {}
        } else |_| {}
    } else |_| {}

    // 2. Fallback to system environment variables
    if (env_df_path == null) {
        if (b.graph.environ_map.get("DF_PATH")) |path| {
            env_df_path = path;
        }
    }

    const df_path_opt = b.option([]const u8, "df-path", "Path to Dwarf Fortress installation directory") orelse env_df_path;

    if (df_path_opt) |df_path| {
        global_df_path = df_path;

        const copy_step = b.allocator.create(std.Build.Step) catch @panic("OOM");
        copy_step.* = std.Build.Step.init(.{
            .id = .custom,
            .name = "install-df-script",
            .owner = b,
            .makeFn = copyScript,
        });

        // Run automatically as part of the default build process
        b.getInstallStep().dependOn(copy_step);

        // Also expose it as an independent command for convenience
        const install_script_step = b.step("install-script", "Copy streamPaths.lua to DFHack config folder");
        install_script_step.dependOn(copy_step);
    }

    // --- Analytics unit tests (pure Zig, no Raylib/sockets) ---
    const analytics_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/analytics/tests.zig"),
            .target = target,
            .optimize = test_optimize,
        }),
    });
    const run_analytics_tests = b.addRunArtifact(analytics_tests);
    const test_step = b.step("test", "Run analytics unit tests");
    test_step.dependOn(&run_analytics_tests.step);
}
