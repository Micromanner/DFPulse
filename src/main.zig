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

// Cross-platform C Imports (Raylib + Sockets)
const rl = @cImport({
    @cInclude("raylib.h");
    @cInclude("rlgl.h");
});

const c = @cImport({
    if (is_windows) {
        // Disable MinGW _FORTIFY wrappers: their translated wcscat/wcscpy
        // inline overrides trip a Zig 0.16 translate-c "unused local constant"
        // bug in non-Debug builds.
        @cDefine("_FORTIFY_SOURCE", "0");
        @cInclude("winsock2.h");
        @cInclude("ws2tcpip.h");
    } else {
        @cInclude("sys/socket.h");
        @cInclude("netinet/in.h");
        @cInclude("arpa/inet.h");
        @cInclude("unistd.h");
        @cInclude("netdb.h");
    }
});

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

const BoundsInfo = struct {
    min_x: f32 = 99999.0,
    max_x: f32 = -99999.0,
    min_y: f32 = 99999.0,
    max_y: f32 = -99999.0,
    z_levels: [64]i32 = undefined,
    z_count: usize = 0,
    has_dwarfs: bool = false,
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

    while (!rl.WindowShouldClose()) {
        const dt = rl.GetFrameTime();

        // --- Update Dwarves ---
        {
            state.mutex.lock();
            var it = state.dwarfs.valueIterator();
            while (it.next()) |d| {
                d.update(dt);
            }
            state.mutex.unlock();
        }

        // Custom camera controls
        const mouse_delta = rl.GetMouseDelta();

        // 1. Rotate (Left Click + Drag)
        if (rl.IsMouseButtonDown(rl.MOUSE_BUTTON_LEFT)) {
            yaw -= mouse_delta.x * 0.005;
            pitch += mouse_delta.y * 0.005;
            pitch = std.math.clamp(pitch, 0.05, std.math.pi / 2.0 - 0.05);
        }

        // 2. Pan (Right Click + Drag)
        if (rl.IsMouseButtonDown(rl.MOUSE_BUTTON_RIGHT)) {
            state.camera_auto_center = false; // Disable auto-center when manually panning

            const forward = vec3Norm(vec3Sub(camera.target, camera.position));
            const right = vec3Norm(vec3Cross(forward, camera.up));
            const up = vec3Cross(right, forward);

            // Move target based on drag delta
            const pan_speed = distance * 0.001; // Scale panning speed by zoom distance
            camera.target = vec3Add(camera.target, vec3Scale(right, -mouse_delta.x * pan_speed));
            camera.target = vec3Add(camera.target, vec3Scale(up, mouse_delta.y * pan_speed));
        }

        // 3. Zoom (Mouse Wheel)
        const wheel = rl.GetMouseWheelMove();
        if (wheel != 0) {
            distance -= wheel * 5.0;
            distance = std.math.clamp(distance, 10.0, 500.0);
        }

        // 4. Update camera position from target, yaw, pitch, distance
        {
            const cos_pitch = @cos(pitch);
            const sin_pitch = @sin(pitch);
            const cos_yaw = @cos(yaw);
            const sin_yaw = @sin(yaw);

            camera.position.x = camera.target.x + distance * cos_pitch * sin_yaw;
            camera.position.y = camera.target.y + distance * sin_pitch;
            camera.position.z = camera.target.z + distance * cos_pitch * cos_yaw;
        }

        // Z-spacing controls
        if (rl.IsKeyDown(rl.KEY_KP_ADD) or rl.IsKeyDown(rl.KEY_RIGHT_BRACKET)) {
            state.z_spacing += 0.1;
        }
        if (rl.IsKeyDown(rl.KEY_KP_SUBTRACT) or rl.IsKeyDown(rl.KEY_LEFT_BRACKET)) {
            state.z_spacing = @max(1.0, state.z_spacing - 0.1);
        }

        // Toggles
        if (rl.IsKeyPressed(rl.KEY_H)) {
            state.mutex.lock();
            state.heatmap_mode = state.heatmap_mode.next();
            state.mutex.unlock();
        }
        if (rl.IsKeyPressed(rl.KEY_T)) state.show_trails = !state.show_trails;
        if (rl.IsKeyPressed(rl.KEY_C)) state.camera_auto_center = !state.camera_auto_center;

        // Compute bounds and Z-levels once per frame without heap allocations (AGENTS.md Rule 3)
        var bounds = BoundsInfo{};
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
            state.mutex.unlock();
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
                const avg_z = sum_z / count;

                // Target centers on the average dwarf position with smooth delta lerp
                const target_dest = rl.Vector3{ .x = avg_x, .y = avg_z * state.z_spacing, .z = avg_y };
                const blend = std.math.clamp(1.0 - std.math.exp(-3.0 * dt), 0.0, 1.0);
                camera.target.x += (target_dest.x - camera.target.x) * blend;
                camera.target.y += (target_dest.y - camera.target.y) * blend;
                camera.target.z += (target_dest.z - camera.target.z) * blend;
            }
        }

        // --- Render ---
        rl.BeginDrawing();
        defer rl.EndDrawing();

        rl.ClearBackground(rl.Color{ .r = 12, .g = 12, .b = 18, .a = 255 }); // Ultra-dark mode

        rl.BeginMode3D(camera);
        {
            // Draw faint reference grid per Z-level
            if (bounds.min_x < bounds.max_x and bounds.min_y < bounds.max_y) {
                const pad_min_x = bounds.min_x - 5.0;
                const pad_max_x = bounds.max_x + 5.0;
                const pad_min_y = bounds.min_y - 5.0;
                const pad_max_y = bounds.max_y + 5.0;

                const center_x = (pad_min_x + pad_max_x) / 2.0;
                const center_y = (pad_min_y + pad_max_y) / 2.0;
                const size_x = pad_max_x - pad_min_x;
                const size_y = pad_max_y - pad_min_y;

                for (bounds.z_levels[0..bounds.z_count]) |z| {
                    const zy = @as(f32, @floatFromInt(z)) * state.z_spacing;
                    rl.DrawCubeWires(.{ .x = center_x, .y = zy, .z = center_y }, size_x, 0.05, size_y, rl.Color{ .r = 40, .g = 40, .b = 60, .a = 100 });
                }
            }

            state.mutex.lock();

            // 1. Draw 3D-KDE Density Heatmaps (research.md §3)
            if (state.heatmap_mode != .off) {
                const snap = state.engine.snapshot();

                // Transit Hotspots (Orange / Amber)
                if (state.heatmap_mode == .combined or state.heatmap_mode == .transit) {
                    rl.rlBegin(rl.RL_QUADS);
                    var t_it = snap.transit.iterator();
                    while (t_it.next()) |entry| {
                        const d_val = entry.value_ptr.*;
                        if (d_val >= 0.05) {
                            const alpha_f = 1.0 - std.math.exp(-1.5 * d_val);
                            const alpha: u8 = @intFromFloat(std.math.clamp(alpha_f * 200.0 + 40.0, 40.0, 240.0));
                            const v = entry.key_ptr.*;
                            const px = @as(f32, @floatFromInt(v.x));
                            const py = @as(f32, @floatFromInt(v.z)) * state.z_spacing;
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
                        if (d_val >= 0.05) {
                            const alpha_f = 1.0 - std.math.exp(-1.5 * d_val);
                            const alpha: u8 = @intFromFloat(std.math.clamp(alpha_f * 200.0 + 40.0, 40.0, 240.0));
                            const v = entry.key_ptr.*;
                            const px = @as(f32, @floatFromInt(v.x));
                            const py = @as(f32, @floatFromInt(v.z)) * state.z_spacing + 0.02;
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

            // 2. Draw Trails (in 3D) - Batched line rendering
            if (state.show_trails) {
                rl.rlBegin(rl.RL_LINES);
                var it = state.dwarfs.valueIterator();
                while (it.next()) |d| {
                    if (d.trail_count > 1) {
                        const color = getGoalColor(d.goal);
                        const idx = d.trail_index;
                        for (0..d.trail_count - 1) |step| {
                            const t1_idx = (idx + MAX_TRAIL_LENGTH - d.trail_count + step) % MAX_TRAIL_LENGTH;
                            const t2_idx = (t1_idx + 1) % MAX_TRAIL_LENGTH;

                            const p1 = d.trail[t1_idx];
                            const p2 = d.trail[t2_idx];

                            const p1_3d = rl.Vector3{ .x = p1.x, .y = p1.z * state.z_spacing, .z = p1.y };
                            const p2_3d = rl.Vector3{ .x = p2.x, .y = p2.z * state.z_spacing, .z = p2.y };

                            const alpha = @as(u8, @intCast((step * 200) / d.trail_count));
                            rl.rlColor4ub(color.r, color.g, color.b, alpha);
                            rl.rlVertex3f(p1_3d.x, p1_3d.y, p1_3d.z);
                            rl.rlVertex3f(p2_3d.x, p2_3d.y, p2_3d.z);
                        }
                    }
                }
                rl.rlEnd();
            }

            // 3. Draw Dwarfs (in 3D) - Fast stylized voxel cubes
            var it = state.dwarfs.valueIterator();
            while (it.next()) |d| {
                const pos = rl.Vector3{
                    .x = d.current_pos.x,
                    .y = d.current_pos.z * state.z_spacing + 0.25,
                    .z = d.current_pos.y,
                };
                const color = getGoalColor(d.goal);
                rl.DrawCube(pos, 0.5, 0.5, 0.5, color);
                rl.DrawCubeWires(pos, 0.52, 0.52, 0.52, rl.Color{ .r = 0, .g = 0, .b = 0, .a = 180 });
            }

            state.mutex.unlock();
        }
        rl.EndMode3D();

        // Draw Z level labels in 2D projected space (zero heap allocations)
        if (bounds.min_x < bounds.max_x and bounds.min_y < bounds.max_y) {
            const pad_min_x = bounds.min_x - 5.0;
            const pad_min_y = bounds.min_y - 5.0;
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

        // --- Render UI Overlay ---
        rl.DrawRectangle(10, 10, 420, 250, rl.Color{ .r = 15, .g = 15, .b = 25, .a = 230 });
        rl.DrawRectangleLines(10, 10, 420, 250, rl.Color{ .r = 50, .g = 50, .b = 75, .a = 255 });

        rl.DrawText("DFPulse 3D Real-Time Visualizer", 20, 20, 16, rl.GOLD);

        state.mutex.lock();
        const total_dwarfs = state.dwarfs.count();
        const transit_nodes = state.engine.transit.count();
        const dest_nodes = state.engine.dest.count();
        const mode_str = state.heatmap_mode.label();
        state.mutex.unlock();

        var buffer: [128]u8 = undefined;
        const total_text = std.fmt.bufPrintZ(&buffer, "Tracked Dwarves: {} | 3D-KDE Nodes: T:{} D:{}", .{ total_dwarfs, transit_nodes, dest_nodes }) catch "Tracked: Error";
        rl.DrawText(total_text, 20, 45, 13, rl.WHITE);

        const hm_text = std.fmt.bufPrintZ(&buffer, "Heatmap Mode [H]: {s}", .{mode_str}) catch "Mode: Error";
        rl.DrawText(hm_text, 20, 68, 13, rl.LIME);

        const center_status = if (state.camera_auto_center) "ENABLED (Soft-Follow)" else "DISABLED (Free-look)";
        const center_text = std.fmt.bufPrintZ(&buffer, "Camera Auto-Center [C]: {s}", .{center_status}) catch "Auto-Center: Error";
        rl.DrawText(center_text, 20, 91, 13, rl.WHITE);

        const z_spacing_text = std.fmt.bufPrintZ(&buffer, "Z-Axis Spacing multiplier: {d:.1}", .{state.z_spacing}) catch "Spacing: Error";
        rl.DrawText(z_spacing_text, 20, 114, 13, rl.WHITE);

        // Control Legends
        rl.DrawText("CONTROLS:", 20, 140, 12, rl.GOLD);
        rl.DrawText("[Mouse Left Drag] Rotate view (Orbit)", 20, 160, 11, rl.LIGHTGRAY);
        rl.DrawText("[Mouse Right Drag] Pan Camera", 20, 175, 11, rl.LIGHTGRAY);
        rl.DrawText("[Mouse Wheel] Zoom In / Out", 20, 190, 11, rl.LIGHTGRAY);
        rl.DrawText("[ [ / ] ] Adjust vertical Z spacing", 20, 205, 11, rl.LIGHTGRAY);
        rl.DrawText("[H] Heatmap Mode  [T] Trails  [C] Auto-Center", 20, 220, 11, rl.LIGHTGRAY);

        // Heatmap + Activities legend at top right
        rl.DrawRectangle(screen_width - 270, 10, 260, 200, rl.Color{ .r = 15, .g = 15, .b = 25, .a = 230 });
        rl.DrawRectangleLines(screen_width - 270, 10, 260, 200, rl.Color{ .r = 50, .g = 50, .b = 75, .a = 255 });
        rl.DrawText("HEATMAP (3D-KDE):", screen_width - 260, 20, 12, rl.GOLD);
        rl.DrawText("#  Transit Hotspot (Orange)", screen_width - 260, 38, 11, rl.ORANGE);
        rl.DrawText("#  Destination Sink (Cyan)", screen_width - 260, 53, 11, rl.SKYBLUE);

        rl.DrawText("ACTIVITIES (Dwarves):", screen_width - 260, 75, 12, rl.GOLD);
        rl.DrawText("o  Idle / No Goal (White)", screen_width - 260, 95, 11, rl.WHITE);
        rl.DrawText("o  Work / Hauling (Orange)", screen_width - 260, 112, 11, rl.ORANGE);
        rl.DrawText("o  Social / Eating (Sky Blue)", screen_width - 260, 129, 11, rl.SKYBLUE);
        rl.DrawText("o  Sleeping / Resting (Lime)", screen_width - 260, 146, 11, rl.LIME);
        rl.DrawText("o  Combat / Danger (Red)", screen_width - 260, 163, 11, rl.RED);
        rl.DrawFPS(screen_width - 260, 182);
    }
}
