const std = @import("std");
const builtin = @import("builtin");

const is_windows = builtin.os.tag == .windows;

// Analytics Core (pure Zig)
const navgraph = @import("analytics/navgraph.zig");
const Voxel = navgraph.Voxel;
const NavGraph = navgraph.NavGraph;
const engine_mod = @import("analytics/engine.zig");
const Engine = engine_mod.Engine;
const attribution = @import("analytics/attribution.zig");
const Agent = attribution.Agent;
const density = @import("analytics/density.zig");
const DensityField = density.DensityField;

// Phase 4: Advanced Density Visualization & UI
const volume_mod = @import("volume_renderer.zig");
const VolumeRenderer = volume_mod.VolumeRenderer;
const ui_mod = @import("ui.zig");
const Slider = ui_mod.Slider;
const Stepper = ui_mod.Stepper;

// Cross-platform C Imports (Raylib + Sockets)
const c_pkg = @import("c.zig");
const rl = c_pkg.rl;
const c = c_pkg.net;

// Cross-platform Socket wrappers
const Socket = if (is_windows) c.SOCKET else c_int;
const invalid_socket = if (is_windows) c.INVALID_SOCKET else -1;
const socket_error = if (is_windows) c.SOCKET_ERROR else -1;

fn closeSocket(s: Socket) void {
    if (is_windows) {
        _ = c.closesocket(s);
    } else {
        _ = c.close(s);
    }
}

const PORT = 5005;
const MAX_TRAIL_LENGTH = 15;
const SMOOTH_FACTOR: f32 = 12.0; // Decay rate for frame-independent lerp

// Goal categories color mapping
fn getGoalColor(goal_id: u16) rl.Color {
    return switch (goal_id) {
        0 => rl.WHITE, // Idle
        1...10 => rl.ORANGE, // Working/Hauling/Mining
        11...20 => rl.SKYBLUE, // Socializing/Eating/Drinking
        21...30 => rl.LIME, // Sleeping/Resting
        31...40 => rl.RED, // Combat/Danger
        else => rl.VIOLET,
    };
}

const Dwarf = struct {
    id: u32,
    current_pos: rl.Vector3,
    target_pos: rl.Vector3,
    goal: u16,
    active: bool,
    trail: [MAX_TRAIL_LENGTH]rl.Vector3,
    trail_count: usize,
    trail_index: usize,

    pub fn update(self: *Dwarf, dt: f32) void {
        // Smoothly interpolate current position toward target position using frame delta time
        const blend = std.math.clamp(1.0 - std.math.exp(-SMOOTH_FACTOR * dt), 0.0, 1.0);
        self.current_pos.x += (self.target_pos.x - self.current_pos.x) * blend;
        self.current_pos.y += (self.target_pos.y - self.current_pos.y) * blend;
        self.current_pos.z += (self.target_pos.z - self.current_pos.z) * blend;

        // Periodically append trail
        const dist = std.math.hypot(self.target_pos.x - self.current_pos.x, self.target_pos.y - self.current_pos.y);
        if (dist > 0.05) {
            const last_trail_pos = if (self.trail_count > 0)
                self.trail[(self.trail_index + MAX_TRAIL_LENGTH - 1) % MAX_TRAIL_LENGTH]
            else
                self.current_pos;

            const trail_dist = std.math.hypot(self.current_pos.x - last_trail_pos.x, self.current_pos.y - last_trail_pos.y);
            if (trail_dist > 0.3) {
                self.trail[self.trail_index] = self.current_pos;
                self.trail_index = (self.trail_index + 1) % MAX_TRAIL_LENGTH;
                if (self.trail_count < MAX_TRAIL_LENGTH) {
                    self.trail_count += 1;
                }
            }
        }
    }
};

const HeatmapMode = enum {
    combined,
    transit,
    destination,
    off,

    pub fn next(self: HeatmapMode) HeatmapMode {
        return switch (self) {
            .combined => .transit,
            .transit => .destination,
            .destination => .off,
            .off => .combined,
        };
    }

    pub fn label(self: HeatmapMode) []const u8 {
        return switch (self) {
            .combined => "COMBINED (Transit + Dest)",
            .transit => "TRANSIT ONLY (Chokepoints)",
            .destination => "DESTINATION ONLY (Sinks)",
            .off => "OFF",
        };
    }
};

pub const RenderStyle = enum {
    quads,
    volumetric,

    pub fn next(self: RenderStyle) RenderStyle {
        return switch (self) {
            .quads => .volumetric,
            .volumetric => .quads,
        };
    }

    pub fn label(self: RenderStyle) []const u8 {
        return switch (self) {
            .quads => "Batched Quads (Surface)",
            .volumetric => "Volumetric Raymarch (DVR)",
        };
    }
};

pub const SliceMode = enum {
    all_levels,
    sliced,

    pub fn next(self: SliceMode) SliceMode {
        return switch (self) {
            .all_levels => .sliced,
            .sliced => .all_levels,
        };
    }

    pub fn label(self: SliceMode) []const u8 {
        return switch (self) {
            .all_levels => "ALL LEVELS (3D Stack)",
            .sliced => "SLICED (Z ± 1 Ghosting)",
        };
    }
};

pub const ProjectionMode = enum {
    perspective,
    orthographic,

    pub fn next(self: ProjectionMode) ProjectionMode {
        return switch (self) {
            .perspective => .orthographic,
            .orthographic => .perspective,
        };
    }

    pub fn label(self: ProjectionMode) []const u8 {
        return switch (self) {
            .perspective => "3D Perspective",
            .orthographic => "2D Orthographic (Top-Down)",
        };
    }
};

const BoundsInfo = struct {
    min_x: f32 = 99999.0,
    max_x: f32 = -99999.0,
    min_y: f32 = 99999.0,
    max_y: f32 = -99999.0,
    min_z: i32 = 99999,
    max_z: i32 = -99999,
    z_levels: [64]i32 = undefined,
    z_count: usize = 0,
    has_dwarfs: bool = false,
    has_nodes: bool = false,
};

const Mutex = if (is_windows) struct {
    srw: std.os.windows.SRWLOCK = std.os.windows.SRWLOCK_INIT,

    extern "kernel32" fn AcquireSRWLockExclusive(SRWLock: *std.os.windows.SRWLOCK) callconv(.winapi) void;
    extern "kernel32" fn ReleaseSRWLockExclusive(SRWLock: *std.os.windows.SRWLOCK) callconv(.winapi) void;

    pub fn lock(self: *Mutex) void {
        AcquireSRWLockExclusive(&self.srw);
    }
    pub fn unlock(self: *Mutex) void {
        ReleaseSRWLockExclusive(&self.srw);
    }
} else struct {
    handle: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,

    extern "c" fn pthread_mutex_lock(mutex: *std.c.pthread_mutex_t) c_int;
    extern "c" fn pthread_mutex_unlock(mutex: *std.c.pthread_mutex_t) c_int;

    pub fn lock(self: *Mutex) void {
        _ = pthread_mutex_lock(&self.handle);
    }
    pub fn unlock(self: *Mutex) void {
        _ = pthread_mutex_unlock(&self.handle);
    }
};

const AppState = struct {
    allocator: std.mem.Allocator,
    dwarfs: std.AutoHashMap(u32, Dwarf),
    navgraph: *NavGraph,
    engine: Engine,
    mutex: Mutex,
    heatmap_mode: HeatmapMode,
    render_style: RenderStyle,
    slice_mode: SliceMode,
    projection_mode: ProjectionMode,
    active_z: i32,
    auto_track_z: bool,
    transfer_kappa: f32, // Sensitivity threshold for transfer function: alpha(D) = 1.0 - exp(-kappa * D)
    show_trails: bool,
    z_spacing: f32, // Vertical scale factor
    camera_auto_center: bool,
    current_tick: i64,
    // Reusable buffers to avoid allocations in network ingestion:
    agent_batch: std.ArrayList(Agent),
    last_voxels: std.AutoHashMap(u32, Voxel),

    pub fn init(allocator: std.mem.Allocator) !AppState {
        const graph = try allocator.create(NavGraph);
        errdefer allocator.destroy(graph);
        graph.* = NavGraph.init(allocator);

        return .{
            .allocator = allocator,
            .dwarfs = std.AutoHashMap(u32, Dwarf).init(allocator),
            .navgraph = graph,
            .engine = Engine.init(allocator, graph, .{
                .lambda = 0.04,
                .decay_interval = 1,
                .bandwidth = 3.0,
                .stair_penalty = 2.0,
                .arrival_threshold = 1.0,
                .prune_eps = 0.02,
            }),
            .mutex = .{},
            .heatmap_mode = .combined,
            .render_style = .quads,
            .slice_mode = .all_levels,
            .projection_mode = .perspective,
            .active_z = 0,
            .auto_track_z = true,
            .transfer_kappa = 1.5,
            .show_trails = true,
            .z_spacing = 6.0,
            .camera_auto_center = true,
            .current_tick = 0,
            .agent_batch = .empty,
            .last_voxels = std.AutoHashMap(u32, Voxel).init(allocator),
        };
    }

    pub fn deinit(self: *AppState) void {
        self.dwarfs.deinit();
        self.engine.deinit();
        self.navgraph.deinit();
        self.allocator.destroy(self.navgraph);
        self.agent_batch.deinit(self.allocator);
        self.last_voxels.deinit();
    }

    pub fn updateDwarf(self: *AppState, id: u32, x: f32, y: f32, z: f32, goal: u16) !Agent {
        const entry = try self.dwarfs.getOrPut(id);

        if (!entry.found_existing) {
            entry.value_ptr.* = Dwarf{
                .id = id,
                .current_pos = .{ .x = x, .y = y, .z = z },
                .target_pos = .{ .x = x, .y = y, .z = z },
                .goal = goal,
                .active = true,
                .trail = undefined,
                .trail_count = 0,
                .trail_index = 0,
            };
        } else {
            entry.value_ptr.target_pos = .{ .x = x, .y = y, .z = z };
            entry.value_ptr.goal = goal;
            entry.value_ptr.active = true;
        }

        const curr_v = Voxel{
            .x = @intFromFloat(x),
            .y = @intFromFloat(y),
            .z = @intFromFloat(z),
        };

        const prev_v = self.last_voxels.get(id);

        // Infer navigation topology
        if (prev_v) |pv| {
            if (pv.z != curr_v.z) {
                // Dwarf moved vertically between floors -> stairs or ramp
                try self.navgraph.setTile(pv, .updown_stair);
                try self.navgraph.setTile(curr_v, .updown_stair);
            } else if (!self.navgraph.isWalkable(curr_v)) {
                try self.navgraph.setTile(curr_v, .floor);
            }
        } else {
            if (!self.navgraph.isWalkable(curr_v)) {
                try self.navgraph.setTile(curr_v, .floor);
            }
        }

        try self.last_voxels.put(id, curr_v);

        // Determine agent transit vs destination motion
        const is_moving = if (prev_v) |pv| !Voxel.eql(pv, curr_v) else false;
        if (goal != 0 and is_moving) {
            // Predict forward target voxel along direction of motion
            const dx = if (prev_v) |pv| curr_v.x - pv.x else 0;
            const dy = if (prev_v) |pv| curr_v.y - pv.y else 0;
            const goal_v = Voxel{
                .x = curr_v.x + dx * 2,
                .y = curr_v.y + dy * 2,
                .z = curr_v.z,
            };
            if (!self.navgraph.isWalkable(goal_v)) {
                try self.navgraph.setTile(goal_v, .floor);
            }
            return Agent{
                .id = id,
                .pos = curr_v,
                .goal = goal_v,
                .path_resolved = true,
            };
        } else {
            return Agent{
                .id = id,
                .pos = curr_v,
                .goal = null,
                .path_resolved = false,
            };
        }
    }
};

fn networkThread(state: *AppState) void {
    if (is_windows) {
        var wsaData: c.WSADATA = undefined;
        if (c.WSAStartup(c.MAKEWORD(2, 2), &wsaData) != 0) {
            std.log.err("WSAStartup failed", .{});
            return;
        }
    }
    defer {
        if (is_windows) _ = c.WSACleanup();
    }

    var hints: c.addrinfo = std.mem.zeroes(c.addrinfo);
    hints.ai_family = c.AF_INET;
    hints.ai_socktype = c.SOCK_STREAM;
    hints.ai_protocol = c.IPPROTO_TCP;
    hints.ai_flags = c.AI_PASSIVE;

    var result: ?*c.addrinfo = null;
    if (c.getaddrinfo(null, "5005", &hints, &result) != 0) {
        std.log.err("getaddrinfo failed", .{});
        return;
    }
    defer c.freeaddrinfo(result);

    const listenSocket = c.socket(result.?.ai_family, result.?.ai_socktype, result.?.ai_protocol);
    if (listenSocket == invalid_socket) {
        std.log.err("socket failed", .{});
        return;
    }
    defer closeSocket(listenSocket);

    var optval: c_int = 1;
    _ = c.setsockopt(listenSocket, c.SOL_SOCKET, c.SO_REUSEADDR, @ptrCast(&optval), @sizeOf(c_int));

    if (c.bind(listenSocket, result.?.ai_addr, @intCast(result.?.ai_addrlen)) == socket_error) {
        std.log.err("bind failed", .{});
        return;
    }

    if (c.listen(listenSocket, c.SOMAXCONN) == socket_error) {
        std.log.err("listen failed", .{});
        return;
    }

    std.log.info("Server listening on 127.0.0.1:{}", .{PORT});

    while (true) {
        const clientSocket = c.accept(listenSocket, null, null);
        if (clientSocket == invalid_socket) {
            std.log.err("accept failed", .{});
            continue;
        }

        std.log.info("Client connected!", .{});

        // Set receive timeout of 5 seconds to prevent stale thread hangs while tolerating paused games
        if (is_windows) {
            var tv: c.DWORD = 5000;
            _ = c.setsockopt(clientSocket, c.SOL_SOCKET, c.SO_RCVTIMEO, @ptrCast(&tv), @sizeOf(c.DWORD));
        } else {
            var tv = c.timeval{ .tv_sec = 5, .tv_usec = 0 };
            _ = c.setsockopt(clientSocket, c.SOL_SOCKET, c.SO_RCVTIMEO, @ptrCast(&tv), @sizeOf(c.timeval));
        }

        handleClient(clientSocket, state) catch |err| {
            std.log.err("Error handling client stream: {}", .{err});
        };
        closeSocket(clientSocket);
        std.log.info("Client disconnected.", .{});
    }
}

fn handleClient(socket: Socket, state: *AppState) !void {
    var header: [8]u8 = undefined;
    var payload_buf: [65536]u8 = undefined; // Up to 5,461 units (12B each)

    while (true) {
        // 1. Read header (outside of mutex lock)
        var total_received: usize = 0;
        while (total_received < 8) {
            const dest_ptr: [*]u8 = @ptrCast(&header);
            const remaining_dest = dest_ptr + total_received;
            const bytes_received = c.recv(socket, remaining_dest, @intCast(8 - total_received), 0);
            if (bytes_received <= 0) {
                if (bytes_received == 0) return;
                if (is_windows) {
                    const wsa_err = c.WSAGetLastError();
                    if (wsa_err == c.WSAETIMEDOUT) {
                        // Game may be paused; wait for next frame
                        continue;
                    }
                    if (wsa_err == c.WSAECONNRESET or wsa_err == c.WSAECONNABORTED or wsa_err == c.WSAESHUTDOWN) {
                        return;
                    }
                }
                return error.SocketError;
            }
            total_received += @intCast(bytes_received);
        }

        if (!std.mem.eql(u8, header[0..4], "DFPV")) {
            std.log.err("Invalid magic received: '{s}' (hex: {x} {x} {x} {x})", .{ header[0..4], header[0], header[1], header[2], header[3] });
            return error.InvalidMagic;
        }

        const count = std.mem.readInt(u16, header[4..6], .little);
        const total_body_bytes: usize = @as(usize, count) * 12;

        if (total_body_bytes > payload_buf.len) {
            std.log.err("Unit count {} exceeds payload buffer size", .{count});
            return error.BufferOverflow;
        }

        // 2. Read full unit payload from socket (outside of mutex lock)
        total_received = 0;
        while (total_received < total_body_bytes) {
            const dest_ptr: [*]u8 = @ptrCast(&payload_buf);
            const remaining_dest = dest_ptr + total_received;
            const bytes_received = c.recv(socket, remaining_dest, @intCast(total_body_bytes - total_received), 0);
            if (bytes_received <= 0) {
                if (bytes_received == 0) return;
                if (is_windows) {
                    const wsa_err = c.WSAGetLastError();
                    if (wsa_err == c.WSAETIMEDOUT) {
                        continue;
                    }
                    if (wsa_err == c.WSAECONNRESET or wsa_err == c.WSAECONNABORTED or wsa_err == c.WSAESHUTDOWN) {
                        return;
                    }
                }
                return error.SocketError;
            }
            total_received += @intCast(bytes_received);
        }

        // 3. Process units and update analytics engine (under mutex lock, no network I/O!)
        {
            state.mutex.lock();
            defer state.mutex.unlock();

            state.agent_batch.clearRetainingCapacity();

            var offset: usize = 0;
            var i: u16 = 0;
            while (i < count) : (i += 1) {
                const u_slice = payload_buf[offset .. offset + 12];
                const id = std.mem.readInt(u32, u_slice[0..4], .little);
                const x = std.mem.readInt(u16, u_slice[4..6], .little);
                const y = std.mem.readInt(u16, u_slice[6..8], .little);
                const z = std.mem.readInt(i16, u_slice[8..10], .little);
                const goal = std.mem.readInt(u16, u_slice[10..12], .little);
                offset += 12;

                const agent = try state.updateDwarf(id, @floatFromInt(x), @floatFromInt(y), @floatFromInt(z), goal);
                try state.agent_batch.append(state.allocator, agent);
            }

            state.current_tick += 1;
            try state.engine.tick(state.agent_batch.items, state.current_tick);
        }
    }
}

fn vec3Add(a: rl.Vector3, b: rl.Vector3) rl.Vector3 {
    return .{ .x = a.x + b.x, .y = a.y + b.y, .z = a.z + b.z };
}
fn vec3Sub(a: rl.Vector3, b: rl.Vector3) rl.Vector3 {
    return .{ .x = a.x - b.x, .y = a.y - b.y, .z = a.z - b.z };
}
fn vec3Scale(v: rl.Vector3, s: f32) rl.Vector3 {
    return .{ .x = v.x * s, .y = v.y * s, .z = v.z * s };
}
fn vec3Cross(a: rl.Vector3, b: rl.Vector3) rl.Vector3 {
    return .{
        .x = a.y * b.z - a.z * b.y,
        .y = a.z * b.x - a.x * b.z,
        .z = a.x * b.y - a.y * b.x,
    };
}
fn vec3Len(v: rl.Vector3) f32 {
    return @sqrt(v.x * v.x + v.y * v.y + v.z * v.z);
}
fn vec3Norm(v: rl.Vector3) rl.Vector3 {
    const len = vec3Len(v);
    if (len == 0.0) return .{ .x = 0, .y = 0, .z = 0 };
    return .{ .x = v.x / len, .y = v.y / len, .z = v.z / len };
}

const win32 = if (is_windows) struct {
    extern "user32" fn ShowWindow(hWnd: ?*anyopaque, nCmdShow: i32) callconv(.winapi) i32;
    extern "user32" fn BringWindowToTop(hWnd: ?*anyopaque) callconv(.winapi) i32;
    extern "user32" fn SetForegroundWindow(hWnd: ?*anyopaque) callconv(.winapi) i32;
} else struct {};

pub fn main() !void {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var state = try AppState.init(allocator);
    defer state.deinit();

    const thread = try std.Thread.spawn(.{}, networkThread, .{&state});
    thread.detach();

    const screen_width = 1280;
    const screen_height = 720;
    rl.SetConfigFlags(rl.FLAG_WINDOW_ALWAYS_RUN | rl.FLAG_WINDOW_RESIZABLE);
    rl.InitWindow(screen_width, screen_height, "DFPulse 3D Real-Time Traffic Visualizer");
    defer rl.CloseWindow();

    if (is_windows) {
        if (rl.GetWindowHandle()) |handle| {
            _ = win32.ShowWindow(handle, 1);
            _ = win32.BringWindowToTop(handle);
            _ = win32.SetForegroundWindow(handle);
        }
    }

    rl.SetTargetFPS(60);

    // Initialize Direct Volume Rendering (DVR) 3D Texture & Raymarching subsystem
    var volume_renderer = try VolumeRenderer.init(allocator);
    defer volume_renderer.deinit();

    // Initialize 3D Camera
    var camera = rl.Camera3D{
        .position = .{ .x = 100.0, .y = 80.0, .z = 100.0 },
        .target = .{ .x = 50.0, .y = 0.0, .z = 50.0 },
        .up = .{ .x = 0.0, .y = 1.0, .z = 0.0 },
        .fovy = 45.0,
        .projection = rl.CAMERA_PERSPECTIVE,
    };

    var yaw: f32 = 0.785; // ~45 degrees
    var pitch: f32 = 0.6; // angle from ground
    var distance: f32 = 120.0;

    // Temporary variables for UI sliders bound to state
    var lambda_val: f32 = state.engine.cfg.lambda;
    var bandwidth_val: f32 = state.engine.cfg.bandwidth;

    while (!rl.WindowShouldClose()) {
        const dt = rl.GetFrameTime();
        const cur_w = rl.GetScreenWidth();

        // --- Update Dwarves ---
        {
            state.mutex.lock();
            var it = state.dwarfs.valueIterator();
            while (it.next()) |d| {
                d.update(dt);
            }
            state.mutex.unlock();
        }

        // Determine if mouse is hovering over interactive UI panels
        const mouse_pos = rl.GetMousePosition();
        const is_mouse_down = rl.IsMouseButtonDown(rl.MOUSE_BUTTON_LEFT);
        const is_mouse_clicked = rl.IsMouseButtonPressed(rl.MOUSE_BUTTON_LEFT);

        const ui_rec_main = rl.Rectangle{ .x = 10, .y = 10, .width = 410, .height = 185 };
        const ui_rec_tuning = rl.Rectangle{ .x = 10, .y = 205, .width = 410, .height = 250 };
        const ui_rec_controls = rl.Rectangle{ .x = 10, .y = 465, .width = 410, .height = 190 };
        const ui_rec_legend = rl.Rectangle{ .x = @as(f32, @floatFromInt(cur_w)) - 270, .y = 10, .width = 260, .height = 230 };

        const is_mouse_over_ui = rl.CheckCollisionPointRec(mouse_pos, ui_rec_main) or
            rl.CheckCollisionPointRec(mouse_pos, ui_rec_tuning) or
            rl.CheckCollisionPointRec(mouse_pos, ui_rec_controls) or
            rl.CheckCollisionPointRec(mouse_pos, ui_rec_legend);

        // Custom camera controls (only active when not interacting with UI)
        const mouse_delta = rl.GetMouseDelta();

        if (!is_mouse_over_ui) {
            // 1. Rotate (Left Click + Drag) — only in 3D Perspective mode
            if (rl.IsMouseButtonDown(rl.MOUSE_BUTTON_LEFT) and state.projection_mode == .perspective) {
                yaw -= mouse_delta.x * 0.005;
                pitch += mouse_delta.y * 0.005;
                pitch = std.math.clamp(pitch, 0.05, std.math.pi / 2.0 - 0.05);
            }

            // 2. Pan (Right Click + Drag)
            if (rl.IsMouseButtonDown(rl.MOUSE_BUTTON_RIGHT)) {
                state.camera_auto_center = false; // Disable auto-center when manually panning

                if (state.projection_mode == .orthographic) {
                    const pan_speed = camera.fovy * 0.0015;
                    camera.target.x += -mouse_delta.x * pan_speed;
                    camera.target.z += -mouse_delta.y * pan_speed;
                } else {
                    const forward = vec3Norm(vec3Sub(camera.target, camera.position));
                    const right = vec3Norm(vec3Cross(forward, camera.up));
                    const up = vec3Cross(right, forward);

                    const pan_speed = distance * 0.001;
                    camera.target = vec3Add(camera.target, vec3Scale(right, -mouse_delta.x * pan_speed));
                    camera.target = vec3Add(camera.target, vec3Scale(up, mouse_delta.y * pan_speed));
                }
            }

            // 3. Zoom (Mouse Wheel)
            const wheel = rl.GetMouseWheelMove();
            if (wheel != 0) {
                if (state.projection_mode == .orthographic) {
                    camera.fovy = std.math.clamp(camera.fovy - wheel * 4.0, 5.0, 300.0);
                } else {
                    distance -= wheel * 5.0;
                    distance = std.math.clamp(distance, 10.0, 500.0);
                }
            }
        }

        // 4. Update camera position and projection
        if (state.projection_mode == .orthographic) {
            camera.projection = rl.CAMERA_ORTHOGRAPHIC;
            camera.up = .{ .x = 0.0, .y = 0.0, .z = -1.0 }; // Looking down: -Z is up on screen
            camera.position.x = camera.target.x;
            camera.position.y = camera.target.y + 150.0;
            camera.position.z = camera.target.z;
        } else {
            camera.projection = rl.CAMERA_PERSPECTIVE;
            camera.up = .{ .x = 0.0, .y = 1.0, .z = 0.0 };

            const cos_pitch = @cos(pitch);
            const sin_pitch = @sin(pitch);
            const cos_yaw = @cos(yaw);
            const sin_yaw = @sin(yaw);

            camera.position.x = camera.target.x + distance * cos_pitch * sin_yaw;
            camera.position.y = camera.target.y + distance * sin_pitch;
            camera.position.z = camera.target.z + distance * cos_pitch * cos_yaw;
        }

        // Keyboard hotkeys for toggles and adjustments
        if (rl.IsKeyPressed(rl.KEY_H)) {
            state.mutex.lock();
            state.heatmap_mode = state.heatmap_mode.next();
            state.mutex.unlock();
        }
        if (rl.IsKeyPressed(rl.KEY_R)) state.render_style = state.render_style.next();
        if (rl.IsKeyPressed(rl.KEY_V)) state.slice_mode = state.slice_mode.next();
        if (rl.IsKeyPressed(rl.KEY_P)) state.projection_mode = state.projection_mode.next();
        if (rl.IsKeyPressed(rl.KEY_T)) state.show_trails = !state.show_trails;
        if (rl.IsKeyPressed(rl.KEY_C)) state.camera_auto_center = !state.camera_auto_center;

        // Active Z-slice stepping
        if (rl.IsKeyPressed(rl.KEY_PAGE_UP) or rl.IsKeyPressed(rl.KEY_UP)) {
            state.active_z += 1;
            state.auto_track_z = false;
        }
        if (rl.IsKeyPressed(rl.KEY_PAGE_DOWN) or rl.IsKeyPressed(rl.KEY_DOWN)) {
            state.active_z -= 1;
            state.auto_track_z = false;
        }
        if (rl.IsKeyPressed(rl.KEY_F)) {
            state.auto_track_z = true;
        }

        // Sensitivity tuning
        if (rl.IsKeyPressed(rl.KEY_ONE)) state.transfer_kappa = @max(0.1, state.transfer_kappa - 0.2);
        if (rl.IsKeyPressed(rl.KEY_TWO)) state.transfer_kappa = @min(5.0, state.transfer_kappa + 0.2);

        // Decay tuning
        if (rl.IsKeyPressed(rl.KEY_THREE)) {
            lambda_val = @max(0.005, lambda_val - 0.005);
            state.mutex.lock();
            state.engine.setLambda(lambda_val);
            state.mutex.unlock();
        }
        if (rl.IsKeyPressed(rl.KEY_FOUR)) {
            lambda_val = @min(0.20, lambda_val + 0.005);
            state.mutex.lock();
            state.engine.setLambda(lambda_val);
            state.mutex.unlock();
        }

        // Bandwidth tuning
        if (rl.IsKeyPressed(rl.KEY_FIVE)) {
            bandwidth_val = @max(1.0, bandwidth_val - 0.5);
            state.mutex.lock();
            state.engine.setBandwidth(bandwidth_val);
            state.mutex.unlock();
        }
        if (rl.IsKeyPressed(rl.KEY_SIX)) {
            bandwidth_val = @min(8.0, bandwidth_val + 0.5);
            state.mutex.lock();
            state.engine.setBandwidth(bandwidth_val);
            state.mutex.unlock();
        }

        // Z-spacing controls
        if (rl.IsKeyDown(rl.KEY_KP_ADD) or rl.IsKeyDown(rl.KEY_RIGHT_BRACKET)) {
            state.z_spacing = @min(15.0, state.z_spacing + 0.1);
        }
        if (rl.IsKeyDown(rl.KEY_KP_SUBTRACT) or rl.IsKeyDown(rl.KEY_LEFT_BRACKET)) {
            state.z_spacing = @max(1.0, state.z_spacing - 0.1);
        }

        // Compute bounds and Z-levels once per frame without heap allocations (AGENTS.md Rule 3)
        var bounds = BoundsInfo{};
        var sum_dwarf_z: f32 = 0;
        var dwarf_count: f32 = 0;
        {
            state.mutex.lock();
            var it_bounds = state.dwarfs.valueIterator();
            while (it_bounds.next()) |d| {
                bounds.has_dwarfs = true;
                if (d.current_pos.x < bounds.min_x) bounds.min_x = d.current_pos.x;
                if (d.current_pos.x > bounds.max_x) bounds.max_x = d.current_pos.x;
                if (d.current_pos.y < bounds.min_y) bounds.min_y = d.current_pos.y;
                if (d.current_pos.y > bounds.max_y) bounds.max_y = d.current_pos.y;

                const dz: i32 = @intFromFloat(d.current_pos.z);
                if (dz < bounds.min_z) bounds.min_z = dz;
                if (dz > bounds.max_z) bounds.max_z = dz;
                sum_dwarf_z += d.current_pos.z;
                dwarf_count += 1.0;

                var exists = false;
                for (bounds.z_levels[0..bounds.z_count]) |lvl| {
                    if (lvl == dz) {
                        exists = true;
                        break;
                    }
                }
                if (!exists and bounds.z_count < bounds.z_levels.len) {
                    bounds.z_levels[bounds.z_count] = dz;
                    bounds.z_count += 1;
                }
            }

            // Also sample density nodes to ensure valid bounds even before dwarves move
            const snap = state.engine.snapshot();
            var t_it_b = snap.transit.iterator();
            while (t_it_b.next()) |entry| {
                bounds.has_nodes = true;
                const v = entry.key_ptr.*;
                const fx: f32 = @floatFromInt(v.x);
                const fy: f32 = @floatFromInt(v.y);
                if (fx < bounds.min_x) bounds.min_x = fx;
                if (fx > bounds.max_x) bounds.max_x = fx;
                if (fy < bounds.min_y) bounds.min_y = fy;
                if (fy > bounds.max_y) bounds.max_y = fy;
                if (v.z < bounds.min_z) bounds.min_z = v.z;
                if (v.z > bounds.max_z) bounds.max_z = v.z;
            }
            var d_it_b = snap.dest.iterator();
            while (d_it_b.next()) |entry| {
                bounds.has_nodes = true;
                const v = entry.key_ptr.*;
                const fx: f32 = @floatFromInt(v.x);
                const fy: f32 = @floatFromInt(v.y);
                if (fx < bounds.min_x) bounds.min_x = fx;
                if (fx > bounds.max_x) bounds.max_x = fx;
                if (fy < bounds.min_y) bounds.min_y = fy;
                if (fy > bounds.max_y) bounds.max_y = fy;
                if (v.z < bounds.min_z) bounds.min_z = v.z;
                if (v.z > bounds.max_z) bounds.max_z = v.z;
            }

            state.mutex.unlock();
        }

        // Clamp fallback bounds if no data received yet
        if (bounds.min_x > bounds.max_x) {
            bounds.min_x = 0;
            bounds.max_x = 40;
            bounds.min_y = 0;
            bounds.max_y = 40;
            bounds.min_z = 0;
            bounds.max_z = 0;
        }

        // Auto-track active Z to dominant dwarf floor if enabled
        if (state.auto_track_z and dwarf_count > 0.0) {
            state.active_z = @intFromFloat(@round(sum_dwarf_z / dwarf_count));
        }

        // Auto-center camera logic
        if (state.camera_auto_center and bounds.has_dwarfs) {
            state.mutex.lock();
            var sum_x: f32 = 0;
            var sum_y: f32 = 0;
            var sum_z: f32 = 0;
            var count: f32 = 0;

            var it = state.dwarfs.valueIterator();
            while (it.next()) |d| {
                sum_x += d.current_pos.x;
                sum_y += d.current_pos.y;
                sum_z += d.current_pos.z;
                count += 1.0;
            }
            state.mutex.unlock();

            if (count > 0.0) {
                const avg_x = sum_x / count;
                const avg_y = sum_y / count;
                const target_z_floor: f32 = if (state.slice_mode == .sliced)
                    @as(f32, @floatFromInt(state.active_z))
                else
                    sum_z / count;

                const target_dest = rl.Vector3{
                    .x = avg_x,
                    .y = target_z_floor * state.z_spacing,
                    .z = avg_y,
                };
                const blend = std.math.clamp(1.0 - std.math.exp(-3.0 * dt), 0.0, 1.0);
                camera.target.x += (target_dest.x - camera.target.x) * blend;
                camera.target.y += (target_dest.y - camera.target.y) * blend;
                camera.target.z += (target_dest.z - camera.target.z) * blend;
            }
        }

        // --- Render Frame ---
        rl.BeginDrawing();
        defer rl.EndDrawing();

        rl.ClearBackground(rl.Color{ .r = 10, .g = 10, .b = 16, .a = 255 }); // Ultra-dark mode

        rl.BeginMode3D(camera);
        {
            // Draw reference grids
            if (bounds.min_x < bounds.max_x and bounds.min_y < bounds.max_y) {
                const pad_min_x = bounds.min_x - 4.0;
                const pad_max_x = bounds.max_x + 4.0;
                const pad_min_y = bounds.min_y - 4.0;
                const pad_max_y = bounds.max_y + 4.0;

                const center_x = (pad_min_x + pad_max_x) / 2.0;
                const center_y = (pad_min_y + pad_max_y) / 2.0;
                const size_x = pad_max_x - pad_min_x;
                const size_y = pad_max_y - pad_min_y;

                if (state.slice_mode == .all_levels) {
                    for (bounds.z_levels[0..bounds.z_count]) |z| {
                        const zy = @as(f32, @floatFromInt(z)) * state.z_spacing;
                        rl.DrawCubeWires(.{ .x = center_x, .y = zy, .z = center_y }, size_x, 0.05, size_y, rl.Color{ .r = 35, .g = 35, .b = 55, .a = 80 });
                    }
                } else {
                    // Sliced mode: draw highlighted active Z grid and ghosted Z +/- 1 grids
                    const zy_act = @as(f32, @floatFromInt(state.active_z)) * state.z_spacing;
                    rl.DrawCubeWires(.{ .x = center_x, .y = zy_act, .z = center_y }, size_x, 0.05, size_y, rl.Color{ .r = 60, .g = 90, .b = 140, .a = 160 });

                    const zy_below = @as(f32, @floatFromInt(state.active_z - 1)) * state.z_spacing;
                    rl.DrawCubeWires(.{ .x = center_x, .y = zy_below, .z = center_y }, size_x, 0.05, size_y, rl.Color{ .r = 30, .g = 30, .b = 50, .a = 40 });

                    const zy_above = @as(f32, @floatFromInt(state.active_z + 1)) * state.z_spacing;
                    rl.DrawCubeWires(.{ .x = center_x, .y = zy_above, .z = center_y }, size_x, 0.05, size_y, rl.Color{ .r = 30, .g = 30, .b = 50, .a = 40 });
                }
            }

            state.mutex.lock();

            // 1. Draw 3D-KDE Density Heatmaps
            if (state.heatmap_mode != .off) {
                const snap = state.engine.snapshot();

                if (state.render_style == .volumetric and volume_renderer.isAvailable()) {
                    // --- DIRECT VOLUME RENDERING (DVR Raymarching Shader) ---
                    volume_renderer.update(
                        snap.transit,
                        snap.dest,
                        state.navgraph,
                        bounds.min_x,
                        bounds.max_x,
                        bounds.min_y,
                        bounds.max_y,
                        bounds.min_z,
                        bounds.max_z,
                        state.z_spacing,
                    );

                    volume_renderer.draw(
                        camera,
                        state.transfer_kappa,
                        @intFromEnum(state.heatmap_mode),
                        if (state.slice_mode == .sliced) 1 else 0,
                        @floatFromInt(state.active_z),
                        state.z_spacing,
                    );
                } else {
                    // --- BATCHED QUADS WITH CUSTOM TRANSFER CURVE & VERTICAL GHOSTING ---
                    // Transit Hotspots (Orange / Amber)
                    if (state.heatmap_mode == .combined or state.heatmap_mode == .transit) {
                        rl.rlBegin(rl.RL_QUADS);
                        var t_it = snap.transit.iterator();
                        while (t_it.next()) |entry| {
                            const d_val = entry.value_ptr.*;
                            if (d_val >= 0.02) {
                                const v = entry.key_ptr.*;
                                var slice_factor: f32 = 1.0;
                                var py = @as(f32, @floatFromInt(v.z)) * state.z_spacing;

                                if (state.slice_mode == .sliced) {
                                    const dz = @abs(v.z - state.active_z);
                                    if (dz == 0) {
                                        slice_factor = 1.0;
                                    } else if (dz == 1) {
                                        slice_factor = 0.25; // 25% depth-decayed vertical ghosting (research.md §4.2)
                                        if (state.projection_mode == .orthographic) {
                                            const z_off: f32 = if (v.z < state.active_z) -0.04 else 0.04;
                                            py = @as(f32, @floatFromInt(state.active_z)) * state.z_spacing + z_off;
                                        }
                                    } else {
                                        continue;
                                    }
                                }

                                const alpha_f = (1.0 - std.math.exp(-state.transfer_kappa * d_val)) * slice_factor;
                                const alpha: u8 = @intFromFloat(std.math.clamp(alpha_f * 210.0 + 30.0 * slice_factor, 10.0, 240.0));
                                const px = @as(f32, @floatFromInt(v.x));
                                const pz = @as(f32, @floatFromInt(v.y));

                                rl.rlColor4ub(255, 110, 20, alpha);
                                rl.rlVertex3f(px - 0.475, py, pz - 0.475);
                                rl.rlVertex3f(px - 0.475, py, pz + 0.475);
                                rl.rlVertex3f(px + 0.475, py, pz + 0.475);
                                rl.rlVertex3f(px + 0.475, py, pz - 0.475);
                            }
                        }
                        rl.rlEnd();
                    }

                    // Destination Sinks (Cyan / Electric Blue)
                    if (state.heatmap_mode == .combined or state.heatmap_mode == .destination) {
                        rl.rlBegin(rl.RL_QUADS);
                        var d_it = snap.dest.iterator();
                        while (d_it.next()) |entry| {
                            const d_val = entry.value_ptr.*;
                            if (d_val >= 0.02) {
                                const v = entry.key_ptr.*;
                                var slice_factor: f32 = 1.0;
                                var py = @as(f32, @floatFromInt(v.z)) * state.z_spacing + 0.02;

                                if (state.slice_mode == .sliced) {
                                    const dz = @abs(v.z - state.active_z);
                                    if (dz == 0) {
                                        slice_factor = 1.0;
                                    } else if (dz == 1) {
                                        slice_factor = 0.25; // 25% depth-decayed vertical ghosting
                                        if (state.projection_mode == .orthographic) {
                                            const z_off: f32 = if (v.z < state.active_z) -0.03 else 0.05;
                                            py = @as(f32, @floatFromInt(state.active_z)) * state.z_spacing + z_off;
                                        }
                                    } else {
                                        continue;
                                    }
                                }

                                const alpha_f = (1.0 - std.math.exp(-state.transfer_kappa * d_val)) * slice_factor;
                                const alpha: u8 = @intFromFloat(std.math.clamp(alpha_f * 210.0 + 30.0 * slice_factor, 10.0, 240.0));
                                const px = @as(f32, @floatFromInt(v.x));
                                const pz = @as(f32, @floatFromInt(v.y));

                                rl.rlColor4ub(20, 220, 255, alpha);
                                rl.rlVertex3f(px - 0.475, py, pz - 0.475);
                                rl.rlVertex3f(px - 0.475, py, pz + 0.475);
                                rl.rlVertex3f(px + 0.475, py, pz + 0.475);
                                rl.rlVertex3f(px + 0.475, py, pz - 0.475);
                            }
                        }
                        rl.rlEnd();
                    }
                }
            }

            // Highlight Staircase Shafts in Sliced mode (research.md §4.2)
            if (state.slice_mode == .sliced) {
                var it_tiles = state.navgraph.tiles.iterator();
                while (it_tiles.next()) |entry| {
                    const v = entry.key_ptr.*;
                    const t = entry.value_ptr.*;
                    if ((t == .updown_stair or t == .ramp) and v.z == state.active_z) {
                        const px = @as(f32, @floatFromInt(v.x));
                        const pz = @as(f32, @floatFromInt(v.y));
                        const y_mid = @as(f32, @floatFromInt(state.active_z)) * state.z_spacing;

                        if (state.projection_mode == .perspective) {
                            const y_low = @as(f32, @floatFromInt(state.active_z - 1)) * state.z_spacing;
                            const y_high = @as(f32, @floatFromInt(state.active_z + 1)) * state.z_spacing;
                            // Vertical luminous shaft column
                            rl.DrawLine3D(
                                .{ .x = px, .y = y_low, .z = pz },
                                .{ .x = px, .y = y_high, .z = pz },
                                rl.Color{ .r = 255, .g = 215, .b = 0, .a = 180 },
                            );
                            rl.DrawCubeWires(.{ .x = px, .y = y_mid, .z = pz }, 0.6, 0.1, 0.6, rl.GOLD);
                        } else {
                            // Top-down Ortho view: draw distinctive stair concentric ring
                            rl.DrawCubeWires(.{ .x = px, .y = y_mid, .z = pz }, 0.8, 0.05, 0.8, rl.GOLD);
                            rl.DrawCubeWires(.{ .x = px, .y = y_mid, .z = pz }, 0.4, 0.05, 0.4, rl.YELLOW);
                        }
                    }
                }
            }

            // 2. Draw Trails (in 3D) - Batched line rendering
            if (state.show_trails) {
                rl.rlBegin(rl.RL_LINES);
                var it = state.dwarfs.valueIterator();
                while (it.next()) |d| {
                    if (state.slice_mode == .sliced) {
                        const dz = @abs(@as(i32, @intFromFloat(d.current_pos.z)) - state.active_z);
                        if (dz > 1) continue;
                    }

                    if (d.trail_count > 1) {
                        const color = getGoalColor(d.goal);
                        const idx = d.trail_index;
                        for (0..d.trail_count - 1) |step| {
                            const t1_idx = (idx + MAX_TRAIL_LENGTH - d.trail_count + step) % MAX_TRAIL_LENGTH;
                            const t2_idx = (t1_idx + 1) % MAX_TRAIL_LENGTH;

                            const p1 = d.trail[t1_idx];
                            const p2 = d.trail[t2_idx];

                            var y1 = p1.z * state.z_spacing;
                            var y2 = p2.z * state.z_spacing;
                            var ghost_scale: f32 = 1.0;

                            if (state.slice_mode == .sliced) {
                                const dz1 = @abs(@as(i32, @intFromFloat(p1.z)) - state.active_z);
                                if (dz1 == 1) ghost_scale = 0.25;
                                if (state.projection_mode == .orthographic) {
                                    y1 = @as(f32, @floatFromInt(state.active_z)) * state.z_spacing;
                                    y2 = @as(f32, @floatFromInt(state.active_z)) * state.z_spacing;
                                }
                            }

                            const p1_3d = rl.Vector3{ .x = p1.x, .y = y1, .z = p1.y };
                            const p2_3d = rl.Vector3{ .x = p2.x, .y = y2, .z = p2.y };

                            const raw_alpha = @as(f32, @floatFromInt((step * 200) / d.trail_count)) * ghost_scale;
                            const alpha: u8 = @intFromFloat(std.math.clamp(raw_alpha, 0.0, 255.0));

                            rl.rlColor4ub(color.r, color.g, color.b, alpha);
                            rl.rlVertex3f(p1_3d.x, p1_3d.y, p1_3d.z);
                            rl.rlVertex3f(p2_3d.x, p2_3d.y, p2_3d.z);
                        }
                    }
                }
                rl.rlEnd();
            }

            // 3. Draw Dwarfs (in 3D) - Fast stylized voxel cubes with vertical ghosting support
            var it = state.dwarfs.valueIterator();
            while (it.next()) |d| {
                const dz: i32 = @intFromFloat(d.current_pos.z);
                var is_ghost = false;

                if (state.slice_mode == .sliced) {
                    const diff = @abs(dz - state.active_z);
                    if (diff == 0) {
                        is_ghost = false;
                    } else if (diff == 1) {
                        is_ghost = true; // Ghosted dwarf on adjacent floor
                    } else {
                        continue; // Culled outside slice window
                    }
                }

                var dy = d.current_pos.z * state.z_spacing + 0.25;
                if (state.slice_mode == .sliced and state.projection_mode == .orthographic and is_ghost) {
                    dy = @as(f32, @floatFromInt(state.active_z)) * state.z_spacing + 0.15;
                }

                const pos = rl.Vector3{
                    .x = d.current_pos.x,
                    .y = dy,
                    .z = d.current_pos.y,
                };
                const color = getGoalColor(d.goal);

                if (is_ghost) {
                    // Translucent ghost silhouette for dwarfs on Z +/- 1
                    rl.DrawCubeWires(pos, 0.45, 0.45, 0.45, rl.Color{ .r = color.r, .g = color.g, .b = color.b, .a = 70 });
                } else {
                    rl.DrawCube(pos, 0.5, 0.5, 0.5, color);
                    rl.DrawCubeWires(pos, 0.52, 0.52, 0.52, rl.Color{ .r = 0, .g = 0, .b = 0, .a = 180 });
                }
            }

            state.mutex.unlock();
        }
        rl.EndMode3D();

        // Draw Z level labels in 2D projected space (zero heap allocations)
        if (state.slice_mode == .all_levels and bounds.min_x < bounds.max_x and bounds.min_y < bounds.max_y) {
            const pad_min_x = bounds.min_x - 4.0;
            const pad_min_y = bounds.min_y - 4.0;
            for (bounds.z_levels[0..bounds.z_count]) |z| {
                const zy = @as(f32, @floatFromInt(z)) * state.z_spacing;
                const screen_pos = rl.GetWorldToScreen(.{ .x = pad_min_x, .y = zy, .z = pad_min_y - 2.0 }, camera);
                if (screen_pos.x >= 0 and screen_pos.y >= 0) {
                    var z_label_buf: [32]u8 = undefined;
                    const z_lbl = std.fmt.bufPrintZ(&z_label_buf, "Z: {}", .{z}) catch "Z";
                    rl.DrawText(z_lbl, @intFromFloat(screen_pos.x), @intFromFloat(screen_pos.y), 11, rl.SKYBLUE);
                }
            }
        }

        // ====================================================================
        // --- INTERACTIVE UI OVERLAY (Phase 4 Dashboard & Sliders) ---
        // ====================================================================

        // Panel 1: Main Status & Visualization Modes (Top-Left)
        rl.DrawRectangleRec(ui_rec_main, rl.Color{ .r = 15, .g = 15, .b = 25, .a = 235 });
        rl.DrawRectangleLinesEx(ui_rec_main, 1.0, rl.Color{ .r = 50, .g = 50, .b = 80, .a = 255 });

        rl.DrawText("DFPulse — Topological 3D Traffic Visualizer", 20, 20, 15, rl.GOLD);

        state.mutex.lock();
        const total_dwarfs = state.dwarfs.count();
        const transit_nodes = state.engine.transit.count();
        const dest_nodes = state.engine.dest.count();
        const mode_str = state.heatmap_mode.label();
        state.mutex.unlock();

        var buffer: [128]u8 = undefined;
        const total_text = std.fmt.bufPrintZ(&buffer, "Tracked Dwarves: {} | 3D-KDE Nodes: T:{} D:{}", .{ total_dwarfs, transit_nodes, dest_nodes }) catch "Tracked: Error";
        rl.DrawText(total_text, 20, 42, 12, rl.WHITE);

        const hm_text = std.fmt.bufPrintZ(&buffer, "Heatmap Field [H]: {s}", .{mode_str}) catch "Mode: Error";
        rl.DrawText(hm_text, 20, 62, 12, rl.LIME);

        // Clickable Button: Render Style [R]
        const btn_style_rec = rl.Rectangle{ .x = 20, .y = 85, .width = 185, .height = 24 };
        const hover_style = rl.CheckCollisionPointRec(mouse_pos, btn_style_rec);
        if (hover_style and is_mouse_clicked) state.render_style = state.render_style.next();
        rl.DrawRectangleRec(btn_style_rec, if (hover_style) rl.Color{ .r = 45, .g = 45, .b = 75, .a = 255 } else rl.Color{ .r = 25, .g = 25, .b = 45, .a = 255 });
        rl.DrawRectangleLinesEx(btn_style_rec, 1.0, rl.Color{ .r = 70, .g = 70, .b = 110, .a = 255 });
        const style_btn_str = std.fmt.bufPrintZ(&buffer, "[R] Style: {s}", .{if (state.render_style == .volumetric) "DVR Raymarch" else "Batched Quads"}) catch "Style";
        rl.DrawText(style_btn_str, 26, 91, 11, if (state.render_style == .volumetric) rl.GOLD else rl.SKYBLUE);

        // Clickable Button: Slice Mode [V]
        const btn_slice_rec = rl.Rectangle{ .x = 215, .y = 85, .width = 190, .height = 24 };
        const hover_slice = rl.CheckCollisionPointRec(mouse_pos, btn_slice_rec);
        if (hover_slice and is_mouse_clicked) state.slice_mode = state.slice_mode.next();
        rl.DrawRectangleRec(btn_slice_rec, if (hover_slice) rl.Color{ .r = 45, .g = 45, .b = 75, .a = 255 } else rl.Color{ .r = 25, .g = 25, .b = 45, .a = 255 });
        rl.DrawRectangleLinesEx(btn_slice_rec, 1.0, rl.Color{ .r = 70, .g = 70, .b = 110, .a = 255 });
        const slice_btn_str = std.fmt.bufPrintZ(&buffer, "[V] View: {s}", .{if (state.slice_mode == .sliced) "Sliced (Z±1)" else "All Z-Levels"}) catch "Slice";
        rl.DrawText(slice_btn_str, 221, 91, 11, if (state.slice_mode == .sliced) rl.GOLD else rl.SKYBLUE);

        // Clickable Button: Projection [P]
        const btn_proj_rec = rl.Rectangle{ .x = 20, .y = 115, .width = 185, .height = 24 };
        const hover_proj = rl.CheckCollisionPointRec(mouse_pos, btn_proj_rec);
        if (hover_proj and is_mouse_clicked) state.projection_mode = state.projection_mode.next();
        rl.DrawRectangleRec(btn_proj_rec, if (hover_proj) rl.Color{ .r = 45, .g = 45, .b = 75, .a = 255 } else rl.Color{ .r = 25, .g = 25, .b = 45, .a = 255 });
        rl.DrawRectangleLinesEx(btn_proj_rec, 1.0, rl.Color{ .r = 70, .g = 70, .b = 110, .a = 255 });
        const proj_btn_str = std.fmt.bufPrintZ(&buffer, "[P] Proj: {s}", .{if (state.projection_mode == .orthographic) "2D Ortho" else "3D Perspective"}) catch "Proj";
        rl.DrawText(proj_btn_str, 26, 121, 11, rl.WHITE);

        // Active Z Slice Stepper and Auto-Focus button
        const btn_focus_rec = rl.Rectangle{ .x = 215, .y = 115, .width = 190, .height = 24 };
        const hover_focus = rl.CheckCollisionPointRec(mouse_pos, btn_focus_rec);
        if (hover_focus and is_mouse_clicked) state.auto_track_z = true;
        rl.DrawRectangleRec(btn_focus_rec, if (hover_focus) rl.Color{ .r = 45, .g = 45, .b = 75, .a = 255 } else rl.Color{ .r = 25, .g = 25, .b = 45, .a = 255 });
        rl.DrawRectangleLinesEx(btn_focus_rec, 1.0, rl.Color{ .r = 70, .g = 70, .b = 110, .a = 255 });
        const focus_status_str = if (state.auto_track_z) "[F] Z: Swarm-Follow" else "[F] Z: Manual Focus";
        rl.DrawText(focus_status_str, 221, 121, 11, if (state.auto_track_z) rl.LIME else rl.WHITE);

        // Stepper for Active Z: [ - ] <Z> [ + ]
        var stepper_z = Stepper{
            .bounds = .{ .x = 20, .y = 148, .width = 185, .height = 24 },
            .val_ptr = &state.active_z,
            .min_val = bounds.min_z,
            .max_val = bounds.max_z,
            .label = "Slice Z",
        };
        _ = stepper_z.updateAndDraw(mouse_pos, is_mouse_clicked);

        const z_info_str = std.fmt.bufPrintZ(&buffer, "Active Slice: Floor {}", .{state.active_z}) catch "Floor";
        rl.DrawText(z_info_str, 221, 153, 12, rl.GOLD);

        // --------------------------------------------------------------------
        // Panel 2: Transfer Function & Hyperparameter Sliders (Mid-Left)
        rl.DrawRectangleRec(ui_rec_tuning, rl.Color{ .r = 15, .g = 15, .b = 25, .a = 235 });
        rl.DrawRectangleLinesEx(ui_rec_tuning, 1.0, rl.Color{ .r = 50, .g = 50, .b = 80, .a = 255 });

        rl.DrawText("TRANSFER FUNCTION & TUNING (Phase 4)", 20, 215, 13, rl.GOLD);

        // Slider 1: Sensitivity kappa
        const kappa_lbl = std.fmt.bufPrintZ(&buffer, "Sensitivity (κ): {d:.2}", .{state.transfer_kappa}) catch "κ";
        rl.DrawText(kappa_lbl, 20, 237, 11, rl.WHITE);
        var slider_kappa = Slider{
            .bounds = .{ .x = 20, .y = 253, .width = 240, .height = 14 },
            .min_val = 0.1,
            .max_val = 5.0,
            .val_ptr = &state.transfer_kappa,
            .label = "Sensitivity",
        };
        _ = slider_kappa.updateAndDraw(mouse_pos, is_mouse_down);

        // Live Mini Transfer Curve Preview Box: alpha(D) = 1 - exp(-kappa * D)
        const curve_rec = rl.Rectangle{ .x = 275, .y = 237, .width = 130, .height = 55 };
        ui_mod.drawTransferCurvePreview(curve_rec, state.transfer_kappa);

        // Slider 2: Decay Lambda
        const lambda_lbl = std.fmt.bufPrintZ(&buffer, "Decay Rate (λ): {d:.3}", .{lambda_val}) catch "λ";
        rl.DrawText(lambda_lbl, 20, 277, 11, rl.WHITE);
        var slider_lambda = Slider{
            .bounds = .{ .x = 20, .y = 293, .width = 240, .height = 14 },
            .min_val = 0.005,
            .max_val = 0.20,
            .val_ptr = &lambda_val,
            .label = "Decay Rate",
        };
        if (slider_lambda.updateAndDraw(mouse_pos, is_mouse_down)) {
            state.mutex.lock();
            state.engine.setLambda(lambda_val);
            state.mutex.unlock();
        }

        // Slider 3: Kernel Bandwidth r
        const bw_lbl = std.fmt.bufPrintZ(&buffer, "Kernel Bandwidth (r): {d:.1} voxels", .{bandwidth_val}) catch "r";
        rl.DrawText(bw_lbl, 20, 317, 11, rl.WHITE);
        var slider_bw = Slider{
            .bounds = .{ .x = 20, .y = 333, .width = 385, .height = 14 },
            .min_val = 1.0,
            .max_val = 8.0,
            .val_ptr = &bandwidth_val,
            .label = "Bandwidth",
        };
        if (slider_bw.updateAndDraw(mouse_pos, is_mouse_down)) {
            state.mutex.lock();
            state.engine.setBandwidth(bandwidth_val);
            state.mutex.unlock();
        }

        // Slider 4: Z-Axis Spacing Multiplier
        const zs_lbl = std.fmt.bufPrintZ(&buffer, "Z-Axis Spacing: {d:.1}x", .{state.z_spacing}) catch "Z-Spacing";
        rl.DrawText(zs_lbl, 20, 357, 11, rl.WHITE);
        var slider_zs = Slider{
            .bounds = .{ .x = 20, .y = 373, .width = 385, .height = 14 },
            .min_val = 1.0,
            .max_val = 15.0,
            .val_ptr = &state.z_spacing,
            .label = "Z-Spacing",
        };
        _ = slider_zs.updateAndDraw(mouse_pos, is_mouse_down);

        // Active Z Slice Range Slider
        var active_z_f32: f32 = @floatFromInt(state.active_z);
        const z_range_min: f32 = @floatFromInt(bounds.min_z);
        const z_range_max: f32 = @floatFromInt(@max(bounds.min_z + 1, bounds.max_z));
        const z_slider_lbl = std.fmt.bufPrintZ(&buffer, "Floor Navigation: Z={}", .{state.active_z}) catch "Z Nav";
        rl.DrawText(z_slider_lbl, 20, 397, 11, rl.WHITE);
        var slider_active_z = Slider{
            .bounds = .{ .x = 20, .y = 413, .width = 385, .height = 14 },
            .min_val = z_range_min,
            .max_val = z_range_max,
            .val_ptr = &active_z_f32,
            .label = "Floor Slice",
        };
        if (slider_active_z.updateAndDraw(mouse_pos, is_mouse_down)) {
            state.active_z = @intFromFloat(@round(active_z_f32));
            state.auto_track_z = false;
        }

        const ghost_text = "Vertical Ghosting: 25% opacity on Z-1 and Z+1 exposes stair shafts.";
        rl.DrawText(ghost_text, 20, 435, 10, rl.SKYBLUE);

        // --------------------------------------------------------------------
        // Panel 3: Keyboard Controls & Shortcuts Legend (Bottom-Left)
        rl.DrawRectangleRec(ui_rec_controls, rl.Color{ .r = 15, .g = 15, .b = 25, .a = 235 });
        rl.DrawRectangleLinesEx(ui_rec_controls, 1.0, rl.Color{ .r = 50, .g = 50, .b = 80, .a = 255 });

        rl.DrawText("CONTROLS & SHORTCUTS:", 20, 475, 12, rl.GOLD);
        rl.DrawText("[Left Drag] Orbit 3D  |  [Right Drag] Pan  |  [Wheel] Zoom", 20, 495, 11, rl.LIGHTGRAY);
        rl.DrawText("[R] Render Style (Batched Quads / Volumetric DVR)", 20, 513, 11, rl.LIGHTGRAY);
        rl.DrawText("[V] Sliced View (All Z-Levels / Z±1 Vertical Ghosting)", 20, 531, 11, rl.LIGHTGRAY);
        rl.DrawText("[P] Camera Projection (3D Perspective / 2D Orthographic)", 20, 549, 11, rl.LIGHTGRAY);
        rl.DrawText("[PgUp / PgDn] Step Active Z  |  [F] Focus Dwarf Floor", 20, 567, 11, rl.LIGHTGRAY);
        rl.DrawText("[1 / 2] Tune Sensitivity (κ)  |  [3 / 4] Tune Decay (λ)", 20, 585, 11, rl.LIGHTGRAY);
        rl.DrawText("[5 / 6] Tune Bandwidth (r)    |  [ [ / ] ] Adjust Z Spacing", 20, 603, 11, rl.LIGHTGRAY);
        rl.DrawText("[H] Heatmap Mode  |  [T] Trails  |  [C] Auto-Center Camera", 20, 621, 11, rl.LIGHTGRAY);

        // --------------------------------------------------------------------
        // Panel 4: Heatmap & Activities Legend (Top-Right)
        rl.DrawRectangleRec(ui_rec_legend, rl.Color{ .r = 15, .g = 15, .b = 25, .a = 235 });
        rl.DrawRectangleLinesEx(ui_rec_legend, 1.0, rl.Color{ .r = 50, .g = 50, .b = 80, .a = 255 });

        rl.DrawText("HEATMAP (3D-KDE):", @intFromFloat(ui_rec_legend.x + 10), 20, 12, rl.GOLD);
        rl.DrawText("#  Transit Hotspot (Orange)", @intFromFloat(ui_rec_legend.x + 10), 38, 11, rl.ORANGE);
        rl.DrawText("#  Destination Sink (Cyan)", @intFromFloat(ui_rec_legend.x + 10), 54, 11, rl.SKYBLUE);
        rl.DrawText("|  Stair Shaft Guide (Gold)", @intFromFloat(ui_rec_legend.x + 10), 70, 11, rl.YELLOW);

        rl.DrawText("ACTIVITIES (Dwarves):", @intFromFloat(ui_rec_legend.x + 10), 92, 12, rl.GOLD);
        rl.DrawText("o  Idle / No Goal (White)", @intFromFloat(ui_rec_legend.x + 10), 110, 11, rl.WHITE);
        rl.DrawText("o  Work / Hauling (Orange)", @intFromFloat(ui_rec_legend.x + 10), 126, 11, rl.ORANGE);
        rl.DrawText("o  Social / Eating (Sky Blue)", @intFromFloat(ui_rec_legend.x + 10), 142, 11, rl.SKYBLUE);
        rl.DrawText("o  Sleeping / Resting (Lime)", @intFromFloat(ui_rec_legend.x + 10), 158, 11, rl.LIME);
        rl.DrawText("o  Combat / Danger (Red)", @intFromFloat(ui_rec_legend.x + 10), 174, 11, rl.RED);

        rl.DrawFPS(@intFromFloat(ui_rec_legend.x + 10), 200);
    }
}
