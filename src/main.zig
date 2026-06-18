const std = @import("std");
const builtin = @import("builtin");

const is_windows = builtin.os.tag == .windows;

// Cross-platform C Imports (Raylib + Sockets)
const rl = @cImport({
    @cInclude("raylib.h");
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
const LERP_SPEED = 0.15; // Snappy interpolation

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

    pub fn update(self: *Dwarf) void {
        // Smoothly interpolate current position toward target position
        self.current_pos.x += (self.target_pos.x - self.current_pos.x) * LERP_SPEED;
        self.current_pos.y += (self.target_pos.y - self.current_pos.y) * LERP_SPEED;
        self.current_pos.z += (self.target_pos.z - self.current_pos.z) * LERP_SPEED;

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

const TrafficTile = struct {
    x: u16,
    y: u16,
    z: u16,
    count: u32,
};

const SpinLock = struct {
    state: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn lock(self: *SpinLock) void {
        while (self.state.swap(true, .acquire)) {
            std.Thread.yield() catch {};
        }
    }

    pub fn unlock(self: *SpinLock) void {
        self.state.store(false, .release);
    }
};

const AppState = struct {
    allocator: std.mem.Allocator,
    dwarfs: std.AutoHashMap(u32, Dwarf),
    traffic: std.AutoHashMap(u64, TrafficTile),
    mutex: SpinLock,
    show_heatmap: bool,
    show_trails: bool,
    z_spacing: f32, // Vertical scale factor
    camera_auto_center: bool,

    pub fn init(allocator: std.mem.Allocator) AppState {
        return .{
            .allocator = allocator,
            .dwarfs = std.AutoHashMap(u32, Dwarf).init(allocator),
            .traffic = std.AutoHashMap(u64, TrafficTile).init(allocator),
            .mutex = .{},
            .show_heatmap = true,
            .show_trails = true,
            .z_spacing = 6.0,
            .camera_auto_center = true,
        };
    }

    pub fn deinit(self: *AppState) void {
        self.dwarfs.deinit();
        self.traffic.deinit();
    }

    pub fn updateDwarf(self: *AppState, id: u32, x: f32, y: f32, z: f32, goal: u16) !void {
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

        // Increment traffic density
        const ux: u16 = @intFromFloat(x);
        const uy: u16 = @intFromFloat(y);
        const uz: u16 = @intFromFloat(z);
        const key = (@as(u64, ux) << 32) | (@as(u64, uy) << 16) | uz;

        const t_entry = try self.traffic.getOrPut(key);
        if (!t_entry.found_existing) {
            t_entry.value_ptr.* = TrafficTile{
                .x = ux,
                .y = uy,
                .z = uz,
                .count = 1,
            };
        } else {
            t_entry.value_ptr.count += 1;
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

        // Set receive timeout of 2 seconds to prevent thread hangs
        if (is_windows) {
            var tv: c.DWORD = 2000;
            _ = c.setsockopt(clientSocket, c.SOL_SOCKET, c.SO_RCVTIMEO, @ptrCast(&tv), @sizeOf(c.DWORD));
        } else {
            var tv = c.timeval{ .tv_sec = 2, .tv_usec = 0 };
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

    while (true) {
        // recv returns c_int on Windows (winsock) but isize (ssize_t) on POSIX;
        // isize holds both (the Windows c_int widens).
        var bytes_received: isize = 0;
        var total_received: usize = 0;
        while (total_received < 8) {
            const dest_ptr: [*]u8 = @ptrCast(&header);
            const remaining_dest = dest_ptr + total_received;
            bytes_received = c.recv(socket, remaining_dest, @intCast(8 - total_received), 0);
            if (bytes_received <= 0) {
                if (bytes_received == 0) return;
                return error.SocketError;
            }
            total_received += @intCast(bytes_received);
        }

        if (!std.mem.eql(u8, header[0..4], "DFPV")) {
            std.log.err("Invalid magic received: '{s}' (hex: {x} {x} {x} {x})", .{ header[0..4], header[0], header[1], header[2], header[3] });
            return error.InvalidMagic;
        }

        const count = std.mem.readInt(u16, header[4..6], .little);

        state.mutex.lock();
        defer state.mutex.unlock();

        var i: u16 = 0;
        while (i < count) : (i += 1) {
            var u_buf: [12]u8 = undefined;
            total_received = 0;
            while (total_received < 12) {
                const dest_ptr: [*]u8 = @ptrCast(&u_buf);
                const remaining_dest = dest_ptr + total_received;
                bytes_received = c.recv(socket, remaining_dest, @intCast(12 - total_received), 0);
                if (bytes_received <= 0) {
                    return error.SocketError;
                }
                total_received += @intCast(bytes_received);
            }

            const id = std.mem.readInt(u32, u_buf[0..4], .little);
            const x = std.mem.readInt(u16, u_buf[4..6], .little);
            const y = std.mem.readInt(u16, u_buf[6..8], .little);
            const z = std.mem.readInt(u16, u_buf[8..10], .little);
            const goal = std.mem.readInt(u16, u_buf[10..12], .little);

            try state.updateDwarf(id, @floatFromInt(x), @floatFromInt(y), @floatFromInt(z), goal);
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

pub fn main() !void {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var state = AppState.init(allocator);
    defer state.deinit();

    const thread = try std.Thread.spawn(.{}, networkThread, .{&state});
    thread.detach();

    const screen_width = 1280;
    const screen_height = 720;
    rl.InitWindow(screen_width, screen_height, "DFPulse 3D Real-Time Traffic Visualizer");
    defer rl.CloseWindow();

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
    var pitch: f32 = 0.6;  // angle from ground
    var distance: f32 = 120.0;

    while (!rl.WindowShouldClose()) {
        // --- Update ---
        {
            state.mutex.lock();
            defer state.mutex.unlock();

            var it = state.dwarfs.valueIterator();
            while (it.next()) |d| {
                d.update();
            }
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
        if (rl.IsKeyPressed(rl.KEY_H)) state.show_heatmap = !state.show_heatmap;
        if (rl.IsKeyPressed(rl.KEY_T)) state.show_trails = !state.show_trails;
        if (rl.IsKeyPressed(rl.KEY_C)) state.camera_auto_center = !state.camera_auto_center;

        // Auto-center camera logic
        if (state.camera_auto_center) {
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

                // Target centers on the average dwarf position
                const target_dest = rl.Vector3{ .x = avg_x, .y = avg_z * state.z_spacing, .z = avg_y };
                camera.target.x += (target_dest.x - camera.target.x) * 0.05;
                camera.target.y += (target_dest.y - camera.target.y) * 0.05;
                camera.target.z += (target_dest.z - camera.target.z) * 0.05;
            }
        }

        // --- Render ---
        rl.BeginDrawing();
        defer rl.EndDrawing();

        rl.ClearBackground(rl.Color{ .r = 12, .g = 12, .b = 18, .a = 255 }); // Ultra-dark mode

        rl.BeginMode3D(camera);
        {
            state.mutex.lock();

            // Compute bounds for Z-levels wireframe grids
            var min_x: f32 = 99999.0;
            var max_x: f32 = -99999.0;
            var min_y: f32 = 99999.0;
            var max_y: f32 = -99999.0;
            var z_levels = std.AutoHashMap(i32, void).init(allocator);
            defer z_levels.deinit();

            var it_bounds = state.dwarfs.valueIterator();
            while (it_bounds.next()) |d| {
                if (d.current_pos.x < min_x) min_x = d.current_pos.x;
                if (d.current_pos.x > max_x) max_x = d.current_pos.x;
                if (d.current_pos.y < min_y) min_y = d.current_pos.y;
                if (d.current_pos.y > max_y) max_y = d.current_pos.y;
                z_levels.put(@intFromFloat(d.current_pos.z), {}) catch {};
            }

            // Draw a faint reference grid per Z-level
            if (min_x < max_x and min_y < max_y) {
                // Pad bounds slightly
                min_x -= 5.0;
                max_x += 5.0;
                min_y -= 5.0;
                max_y += 5.0;

                const center_x = (min_x + max_x) / 2.0;
                const center_y = (min_y + max_y) / 2.0;
                const size_x = max_x - min_x;
                const size_y = max_y - min_y;

                var z_it = z_levels.keyIterator();
                while (z_it.next()) |z| {
                    const zy = @as(f32, @floatFromInt(z.*)) * state.z_spacing;
                    
                    // Draw bounding grid box
                    rl.DrawCubeWires(
                        .{ .x = center_x, .y = zy, .z = center_y },
                        size_x,
                        0.05,
                        size_y,
                        rl.Color{ .r = 40, .g = 40, .b = 60, .a = 100 }
                    );
                }
            }

            // 1. Draw Heatmap (in 3D)
            if (state.show_heatmap) {
                var it = state.traffic.valueIterator();
                while (it.next()) |tile| {
                    const alpha = @min(150, tile.count * 15);
                    const heat_color = rl.Color{ .r = 255, .g = 80, .b = 0, .a = @intCast(alpha) };
                    const pos = rl.Vector3{
                        .x = @as(f32, @floatFromInt(tile.x)),
                        .y = @as(f32, @floatFromInt(tile.z)) * state.z_spacing,
                        .z = @as(f32, @floatFromInt(tile.y)),
                    };
                    // Render traffic as standard 3D cubes
                    rl.DrawCube(pos, 0.95, 0.1, 0.95, heat_color);
                }
            }

            // 2. Draw Trails (in 3D)
            if (state.show_trails) {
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
                            var fade_color = color;
                            fade_color.a = alpha;

                            rl.DrawLine3D(p1_3d, p2_3d, fade_color);
                        }
                    }
                }
            }

            // 3. Draw Dwarfs (in 3D)
            var it = state.dwarfs.valueIterator();
            while (it.next()) |d| {
                const pos = rl.Vector3{
                    .x = d.current_pos.x,
                    .y = d.current_pos.z * state.z_spacing,
                    .z = d.current_pos.y,
                };
                const color = getGoalColor(d.goal);
                rl.DrawSphere(pos, 0.35, color);
                rl.DrawSphereWires(pos, 0.37, 8, 8, rl.Color{ .r = 0, .g = 0, .b = 0, .a = 150 });
            }

            state.mutex.unlock();
        }
        rl.EndMode3D();

        // Draw Z level labels in 2D projected space
        {
            state.mutex.lock();
            defer state.mutex.unlock();
            var min_x: f32 = 99999.0;
            var max_x: f32 = -99999.0;
            var min_y: f32 = 99999.0;
            var max_y: f32 = -99999.0;
            var z_levels = std.AutoHashMap(i32, void).init(allocator);
            defer z_levels.deinit();

            var it_bounds = state.dwarfs.valueIterator();
            while (it_bounds.next()) |d| {
                if (d.current_pos.x < min_x) min_x = d.current_pos.x;
                if (d.current_pos.x > max_x) max_x = d.current_pos.x;
                if (d.current_pos.y < min_y) min_y = d.current_pos.y;
                if (d.current_pos.y > max_y) max_y = d.current_pos.y;
                z_levels.put(@intFromFloat(d.current_pos.z), {}) catch {};
            }

            if (min_x < max_x and min_y < max_y) {
                min_x -= 5.0;
                min_y -= 5.0;
                var z_it = z_levels.keyIterator();
                while (z_it.next()) |z| {
                    const zy = @as(f32, @floatFromInt(z.*)) * state.z_spacing;
                    const screen_pos = rl.GetWorldToScreen(
                        .{ .x = min_x, .y = zy, .z = min_y - 2.0 },
                        camera
                    );
                    if (screen_pos.x >= 0 and screen_pos.y >= 0) {
                        var z_label_buf: [32]u8 = undefined;
                        const z_lbl = std.fmt.bufPrintZ(&z_label_buf, "Z: {}", .{z.*}) catch "Z";
                        rl.DrawText(z_lbl, @intFromFloat(screen_pos.x), @intFromFloat(screen_pos.y), 11, rl.SKYBLUE);
                    }
                }
            }
        }

        // --- Render UI Overlay ---
        rl.DrawRectangle(10, 10, 360, 240, rl.Color{ .r = 15, .g = 15, .b = 25, .a = 230 });
        rl.DrawRectangleLines(10, 10, 360, 240, rl.Color{ .r = 50, .g = 50, .b = 75, .a = 255 });

        rl.DrawText("DFPulse 3D Real-Time Visualizer", 20, 20, 16, rl.GOLD);

        state.mutex.lock();
        const total_dwarfs = state.dwarfs.count();
        state.mutex.unlock();

        var buffer: [128]u8 = undefined;
        const total_text = std.fmt.bufPrintZ(&buffer, "Total Tracked Dwarves: {}", .{total_dwarfs}) catch "Tracked: Error";
        rl.DrawText(total_text, 20, 50, 14, rl.WHITE);

        const center_status = if (state.camera_auto_center) "ENABLED (Soft-Follow)" else "DISABLED (Free-look)";
        const center_text = std.fmt.bufPrintZ(&buffer, "Camera Auto-Center: {s}", .{center_status}) catch "Auto-Center: Error";
        rl.DrawText(center_text, 20, 75, 14, rl.WHITE);

        const z_spacing_text = std.fmt.bufPrintZ(&buffer, "Z-Axis Spacing multiplier: {d:.1}", .{state.z_spacing}) catch "Spacing: Error";
        rl.DrawText(z_spacing_text, 20, 100, 14, rl.WHITE);

        // Control Legends
        rl.DrawText("CONTROLS:", 20, 130, 12, rl.GOLD);
        rl.DrawText("[Mouse Left Drag] Rotate view (Orbit)", 20, 150, 11, rl.LIGHTGRAY);
        rl.DrawText("[Mouse Right Drag] Pan Camera", 20, 165, 11, rl.LIGHTGRAY);
        rl.DrawText("[Mouse Wheel] Zoom In / Out", 20, 180, 11, rl.LIGHTGRAY);
        rl.DrawText("[ [ / ] ] Adjust vertical Z spacing", 20, 195, 11, rl.LIGHTGRAY);
        rl.DrawText("[H] Heatmap  [T] Trails  [C] Auto-Center", 20, 210, 11, rl.LIGHTGRAY);

        // Color coding legend at the bottom right
        rl.DrawRectangle(screen_width - 240, 10, 230, 130, rl.Color{ .r = 15, .g = 15, .b = 25, .a = 230 });
        rl.DrawRectangleLines(screen_width - 240, 10, 230, 130, rl.Color{ .r = 50, .g = 50, .b = 75, .a = 255 });
        rl.DrawText("ACTIVITIES:", screen_width - 230, 20, 12, rl.GOLD);
        rl.DrawText("o  Idle / No Goal (White)", screen_width - 230, 40, 11, rl.WHITE);
        rl.DrawText("o  Work / Hauling / Mining (Orange)", screen_width - 230, 55, 11, rl.ORANGE);
        rl.DrawText("o  Socializing / Eating (Sky Blue)", screen_width - 230, 70, 11, rl.SKYBLUE);
        rl.DrawText("o  Sleeping / Resting (Lime)", screen_width - 230, 85, 11, rl.LIME);
        rl.DrawText("o  Combat / Danger (Red)", screen_width - 230, 100, 11, rl.RED);
    }
}
