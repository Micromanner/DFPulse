const std = @import("std");
const c = @import("c.zig");
const rl = c.rl;

const navgraph = @import("analytics/navgraph.zig");
const Voxel = navgraph.Voxel;
const density_mod = @import("analytics/density.zig");
const DensityField = density_mod.DensityField;

// Khronos OpenGL 3.3 Constants
const GL_TEXTURE_3D: c_uint = 0x806F;
const GL_RGBA8: c_int = 0x8058;
const GL_RGBA: c_uint = 0x1908;
const GL_UNSIGNED_BYTE: c_uint = 0x1401;
const GL_LINEAR: c_int = 0x2601;
const GL_CLAMP_TO_EDGE: c_int = 0x812F;
const GL_TEXTURE_WRAP_R: c_uint = 0x8072;
const GL_TEXTURE_WRAP_S: c_uint = 0x2802;
const GL_TEXTURE_WRAP_T: c_uint = 0x2803;
const GL_TEXTURE_MIN_FILTER: c_uint = 0x2801;
const GL_TEXTURE_MAG_FILTER: c_uint = 0x2800;

// Function pointer types for OpenGL 3D texture functions
const PFNGLTEXIMAGE3D = *const fn (
    target: c_uint,
    level: c_int,
    internalformat: c_int,
    width: c_int,
    height: c_int,
    depth: c_int,
    border: c_int,
    format: c_uint,
    type: c_uint,
    pixels: ?*const anyopaque,
) callconv(.c) void;

const PFNGLTEXSUBIMAGE3D = *const fn (
    target: c_uint,
    level: c_int,
    xoffset: c_int,
    yoffset: c_int,
    zoffset: c_int,
    width: c_int,
    height: c_int,
    depth: c_int,
    format: c_uint,
    type: c_uint,
    pixels: ?*const anyopaque,
) callconv(.c) void;

const PFNGLGENTEXTURES = *const fn (n: c_int, textures: [*]c_uint) callconv(.c) void;
const PFNGLDELETETEXTURES = *const fn (n: c_int, textures: [*]const c_uint) callconv(.c) void;
const PFNGLBINDTEXTURE = *const fn (target: c_uint, texture: c_uint) callconv(.c) void;
const PFNGLTEXPARAMETERI = *const fn (target: c_uint, pname: c_uint, param: c_int) callconv(.c) void;

pub const GlProcs = struct {
    glTexImage3D: ?PFNGLTEXIMAGE3D = null,
    glTexSubImage3D: ?PFNGLTEXSUBIMAGE3D = null,
    glGenTextures: ?PFNGLGENTEXTURES = null,
    glDeleteTextures: ?PFNGLDELETETEXTURES = null,
    glBindTexture: ?PFNGLBINDTEXTURE = null,
    glTexParameteri: ?PFNGLTEXPARAMETERI = null,

    pub fn load() GlProcs {
        var p: GlProcs = .{};
        if (rl.rlGetProcAddress("glTexImage3D")) |ptr| p.glTexImage3D = @ptrCast(ptr);
        if (rl.rlGetProcAddress("glTexSubImage3D")) |ptr| p.glTexSubImage3D = @ptrCast(ptr);
        if (rl.rlGetProcAddress("glGenTextures")) |ptr| p.glGenTextures = @ptrCast(ptr);
        if (rl.rlGetProcAddress("glDeleteTextures")) |ptr| p.glDeleteTextures = @ptrCast(ptr);
        if (rl.rlGetProcAddress("glBindTexture")) |ptr| p.glBindTexture = @ptrCast(ptr);
        if (rl.rlGetProcAddress("glTexParameteri")) |ptr| p.glTexParameteri = @ptrCast(ptr);
        return p;
    }

    pub fn isSupported(self: GlProcs) bool {
        return self.glTexImage3D != null and
            self.glTexSubImage3D != null and
            self.glGenTextures != null and
            self.glDeleteTextures != null and
            self.glBindTexture != null and
            self.glTexParameteri != null;
    }
};

const VS_RAYMARCH: [:0]const u8 =
    \\#version 330
    \\
    \\in vec3 vertexPosition;
    \\uniform mat4 mvp;
    \\out vec3 fragWorldPos;
    \\
    \\void main()
    \\{
    \\    fragWorldPos = vertexPosition;
    \\    gl_Position = mvp * vec4(vertexPosition, 1.0);
    \\}
;

const FS_RAYMARCH: [:0]const u8 =
    \\#version 330
    \\
    \\in vec3 fragWorldPos;
    \\out vec4 finalColor;
    \\
    \\uniform sampler3D volumeTex;
    \\uniform vec3 uCamPos;
    \\uniform vec3 uBoxMin;
    \\uniform vec3 uBoxMax;
    \\uniform float uKappa;
    \\uniform int uHeatmapMode;   // 0 = combined, 1 = transit, 2 = dest
    \\uniform float uMaxTransit;
    \\uniform float uMaxDest;
    \\uniform float uStepSize;
    \\uniform int uSliceMode;     // 0 = all levels, 1 = sliced view
    \\uniform float uActiveZ;
    \\uniform float uZSpacing;
    \\uniform float uGhostFactor; // opacity multiplier for Z +/- 1 ghosting (0.25)
    \\
    \\bool intersectBox(vec3 ro, vec3 rd, vec3 bMin, vec3 bMax, out float tNear, out float tFar)
    \\{
    \\    vec3 invD = 1.0 / rd;
    \\    vec3 t0 = (bMin - ro) * invD;
    \\    vec3 t1 = (bMax - ro) * invD;
    \\    vec3 tNearVec = min(t0, t1);
    \\    vec3 tFarVec = max(t0, t1);
    \\    tNear = max(max(tNearVec.x, tNearVec.y), tNearVec.z);
    \\    tFar = min(min(tFarVec.x, tFarVec.y), tFarVec.z);
    \\    return tNear <= tFar && tFar > 0.0;
    \\}
    \\
    \\void main()
    \\{
    \\    vec3 rayDir = normalize(fragWorldPos - uCamPos);
    \\    vec3 rayOrigin = uCamPos;
    \\
    \\    float tNear, tFar;
    \\    if (!intersectBox(rayOrigin, rayDir, uBoxMin, uBoxMax, tNear, tFar)) {
    \\        discard;
    \\    }
    \\
    \\    tNear = max(tNear, 0.0);
    \\    vec3 boxSize = uBoxMax - uBoxMin;
    \\    if (boxSize.x <= 0.001 || boxSize.y <= 0.001 || boxSize.z <= 0.001) {
    \\        discard;
    \\    }
    \\
    \\    vec4 accColor = vec4(0.0);
    \\    float t = tNear;
    \\    float dt = uStepSize > 0.01 ? uStepSize : 0.4;
    \\    float invStepRef = dt / 0.5;
    \\
    \\    for (int i = 0; i < 160; i++) {
    \\        if (t > tFar || accColor.a >= 0.95) break;
    \\
    \\        vec3 p = rayOrigin + rayDir * t;
    \\        vec3 uvw = (p - uBoxMin) / boxSize;
    \\
    \\        if (all(greaterThanEqual(uvw, vec3(0.0))) && all(lessThanEqual(uvw, vec3(1.0)))) {
    \\            // In Sliced mode, apply orthogonal slicing and depth-decayed vertical ghosting
    \\            float sliceWeight = 1.0;
    \\            if (uSliceMode == 1 && uZSpacing > 0.001) {
    \\                float zLvl = floor((p.y / uZSpacing) + 0.5);
    \\                float dz = abs(zLvl - uActiveZ);
    \\                if (dz < 0.3) {
    \\                    sliceWeight = 1.0;
    \\                } else if (dz < 1.3) {
    \\                    sliceWeight = uGhostFactor; // 25% ghosting for Z +/- 1
    \\                } else {
    \\                    sliceWeight = 0.0;
    \\                }
    \\            }
    \\
    \\            if (sliceWeight > 0.001) {
    \\                vec4 samp = texture(volumeTex, uvw);
    \\                float dTransit = samp.r * uMaxTransit;
    \\                float dDest = samp.g * uMaxDest;
    \\
    \\                float dEff = 0.0;
    \\                vec3 col = vec3(0.0);
    \\
    \\                if (uHeatmapMode == 1) {
    \\                    dEff = dTransit;
    \\                    col = vec3(1.0, 0.43, 0.08); // Orange
    \\                } else if (uHeatmapMode == 2) {
    \\                    dEff = dDest;
    \\                    col = vec3(0.08, 0.86, 1.0); // Cyan
    \\                } else {
    \\                    dEff = dTransit + dDest;
    \\                    float blend = dTransit / max(dEff, 0.001);
    \\                    col = mix(vec3(0.08, 0.86, 1.0), vec3(1.0, 0.43, 0.08), blend);
    \\                }
    \\
    \\                // Stair shaft highlight accent from blue channel
    \\                if (samp.b > 0.5) {
    \\                    col = mix(col, vec3(1.0, 0.9, 0.2), 0.35); // Golden accent
    \\                }
    \\
    \\                if (dEff > 0.02) {
    \\                    // Transfer Function: alpha(D) = 1.0 - exp(-kappa * D)
    \\                    float alphaSample = (1.0 - exp(-uKappa * dEff * invStepRef)) * sliceWeight;
    \\                    alphaSample = clamp(alphaSample, 0.0, 1.0);
    \\
    \\                    // Front-to-back compositing
    \\                    accColor.rgb += (1.0 - accColor.a) * col * alphaSample;
    \\                    accColor.a += (1.0 - accColor.a) * alphaSample;
    \\                }
    \\            }
    \\        }
    \\
    \\        t += dt;
    \\    }
    \\
    \\    if (accColor.a < 0.01) discard;
    \\    finalColor = accColor;
    \\}
;

pub const VolumeRenderer = struct {
    // Dimensions of the 3D grid
    pub const VOL_W: usize = 128; // X axis
    pub const VOL_H: usize = 64; // Z floor axis
    pub const VOL_D: usize = 128; // Y depth axis
    pub const VOL_TOTAL_BYTES: usize = VOL_W * VOL_H * VOL_D * 4;

    allocator: std.mem.Allocator,
    procs: GlProcs,
    texture_id: c_uint = 0,
    shader: rl.Shader = undefined,
    shader_loaded: bool = false,
    tex_created: bool = false,

    // Uniform locations
    loc_cam_pos: c_int = -1,
    loc_box_min: c_int = -1,
    loc_box_max: c_int = -1,
    loc_kappa: c_int = -1,
    loc_heatmap_mode: c_int = -1,
    loc_max_transit: c_int = -1,
    loc_max_dest: c_int = -1,
    loc_step_size: c_int = -1,
    loc_slice_mode: c_int = -1,
    loc_active_z: c_int = -1,
    loc_z_spacing: c_int = -1,
    loc_ghost_factor: c_int = -1,
    loc_volume_tex: c_int = -1,

    staging_buf: []u8,

    // Current volume bounds in world space and fortress space
    origin_x: i32 = 0,
    origin_y: i32 = 0,
    origin_z: i32 = 0,
    box_world_min: rl.Vector3 = .{ .x = 0, .y = 0, .z = 0 },
    box_world_max: rl.Vector3 = .{ .x = 0, .y = 0, .z = 0 },
    max_transit: f32 = 1.0,
    max_dest: f32 = 1.0,

    pub fn init(allocator: std.mem.Allocator) !VolumeRenderer {
        const procs = GlProcs.load();
        const buf = try allocator.alloc(u8, VOL_TOTAL_BYTES);
        @memset(buf, 0);

        var self = VolumeRenderer{
            .allocator = allocator,
            .procs = procs,
            .staging_buf = buf,
        };

        if (procs.isSupported()) {
            self.initGlResources();
        } else {
            std.log.warn("Direct Volume Rendering: OpenGL 3D textures not supported on this platform.", .{});
        }

        return self;
    }

    fn initGlResources(self: *VolumeRenderer) void {
        // Compile custom raymarching shader
        self.shader = rl.LoadShaderFromMemory(VS_RAYMARCH.ptr, FS_RAYMARCH.ptr);
        self.shader_loaded = self.shader.id > 0;

        if (self.shader_loaded) {
            self.loc_cam_pos = rl.GetShaderLocation(self.shader, "uCamPos");
            self.loc_box_min = rl.GetShaderLocation(self.shader, "uBoxMin");
            self.loc_box_max = rl.GetShaderLocation(self.shader, "uBoxMax");
            self.loc_kappa = rl.GetShaderLocation(self.shader, "uKappa");
            self.loc_heatmap_mode = rl.GetShaderLocation(self.shader, "uHeatmapMode");
            self.loc_max_transit = rl.GetShaderLocation(self.shader, "uMaxTransit");
            self.loc_max_dest = rl.GetShaderLocation(self.shader, "uMaxDest");
            self.loc_step_size = rl.GetShaderLocation(self.shader, "uStepSize");
            self.loc_slice_mode = rl.GetShaderLocation(self.shader, "uSliceMode");
            self.loc_active_z = rl.GetShaderLocation(self.shader, "uActiveZ");
            self.loc_z_spacing = rl.GetShaderLocation(self.shader, "uZSpacing");
            self.loc_ghost_factor = rl.GetShaderLocation(self.shader, "uGhostFactor");
            self.loc_volume_tex = rl.GetShaderLocation(self.shader, "volumeTex");
        }

        // Generate OpenGL 3D Texture
        if (self.procs.glGenTextures) |genFn| {
            var tex: c_uint = 0;
            genFn(1, @ptrCast(&tex));
            self.texture_id = tex;

            if (self.procs.glBindTexture) |bindFn| {
                bindFn(GL_TEXTURE_3D, self.texture_id);

                if (self.procs.glTexParameteri) |paramFn| {
                    paramFn(GL_TEXTURE_3D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
                    paramFn(GL_TEXTURE_3D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
                    paramFn(GL_TEXTURE_3D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
                    paramFn(GL_TEXTURE_3D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
                    paramFn(GL_TEXTURE_3D, GL_TEXTURE_WRAP_R, GL_CLAMP_TO_EDGE);
                }

                if (self.procs.glTexImage3D) |texImgFn| {
                    texImgFn(
                        GL_TEXTURE_3D,
                        0,
                        GL_RGBA8,
                        @intCast(VOL_W),
                        @intCast(VOL_H),
                        @intCast(VOL_D),
                        0,
                        GL_RGBA,
                        GL_UNSIGNED_BYTE,
                        self.staging_buf.ptr,
                    );
                    self.tex_created = true;
                }

                bindFn(GL_TEXTURE_3D, 0);
            }
        }
    }

    pub fn deinit(self: *VolumeRenderer) void {
        if (self.tex_created and self.texture_id != 0) {
            if (self.procs.glDeleteTextures) |delFn| {
                const tex = self.texture_id;
                delFn(1, @ptrCast(&tex));
            }
        }
        if (self.shader_loaded) {
            rl.UnloadShader(self.shader);
        }
        self.allocator.free(self.staging_buf);
    }

    pub fn isAvailable(self: *const VolumeRenderer) bool {
        return self.procs.isSupported() and self.shader_loaded and self.tex_created;
    }

    /// Update 3D volume texture from density field snapshot and fortress bounds
    pub fn update(
        self: *VolumeRenderer,
        transit: *DensityField,
        dest: *DensityField,
        graph: *navgraph.NavGraph,
        min_x: f32,
        max_x: f32,
        min_y: f32,
        max_y: f32,
        min_z: i32,
        max_z: i32,
        z_spacing: f32,
    ) void {
        if (!self.isAvailable()) return;

        // Clear staging buffer in CPU memory (zero allocations)
        @memset(self.staging_buf, 0);

        // Compute volume grid origin (floor of min coords with 2-voxel margin)
        self.origin_x = @as(i32, @intFromFloat(@floor(min_x))) - 2;
        self.origin_y = @as(i32, @intFromFloat(@floor(min_y))) - 2;
        self.origin_z = min_z - 1;

        const extent_x = @as(i32, @intFromFloat(@ceil(max_x))) + 2 - self.origin_x;
        const extent_y = @as(i32, @intFromFloat(@ceil(max_y))) + 2 - self.origin_y;
        const extent_z = max_z + 1 - self.origin_z;

        const span_x = @min(@as(usize, @intCast(@max(1, extent_x))), VOL_W);
        const span_y = @min(@as(usize, @intCast(@max(1, extent_y))), VOL_D);
        const span_z = @min(@as(usize, @intCast(@max(1, extent_z))), VOL_H);

        // Calculate world bounding box for the raymarch AABB
        self.box_world_min = rl.Vector3{
            .x = @floatFromInt(self.origin_x),
            .y = @as(f32, @floatFromInt(self.origin_z)) * z_spacing - 0.5,
            .z = @floatFromInt(self.origin_y),
        };
        self.box_world_max = rl.Vector3{
            .x = @floatFromInt(self.origin_x + @as(i32, @intCast(span_x))),
            .y = @as(f32, @floatFromInt(self.origin_z + @as(i32, @intCast(span_z)))) * z_spacing + 0.5,
            .z = @floatFromInt(self.origin_y + @as(i32, @intCast(span_y))),
        };

        // Determine peak density values for normalization
        var peak_t: f32 = 0.01;
        var peak_d: f32 = 0.01;

        var t_it1 = transit.iterator();
        while (t_it1.next()) |entry| {
            if (entry.value_ptr.* > peak_t) peak_t = entry.value_ptr.*;
        }
        var d_it1 = dest.iterator();
        while (d_it1.next()) |entry| {
            if (entry.value_ptr.* > peak_d) peak_d = entry.value_ptr.*;
        }
        self.max_transit = peak_t;
        self.max_dest = peak_d;

        // Populate Transit density (Red channel)
        var t_it = transit.iterator();
        while (t_it.next()) |entry| {
            const v = entry.key_ptr.*;
            const val = entry.value_ptr.*;
            const gx = v.x - self.origin_x;
            const gy = v.y - self.origin_y;
            const gz = v.z - self.origin_z;

            if (gx >= 0 and gx < @as(i32, @intCast(span_x)) and
                gy >= 0 and gy < @as(i32, @intCast(span_y)) and
                gz >= 0 and gz < @as(i32, @intCast(span_z)))
            {
                const ugx: usize = @intCast(gx);
                const ugy: usize = @intCast(gy);
                const ugz: usize = @intCast(gz);
                const idx = ((ugy * VOL_H + ugz) * VOL_W + ugx) * 4;
                const norm: u8 = @intFromFloat(std.math.clamp((val / peak_t) * 255.0, 0.0, 255.0));
                self.staging_buf[idx] = norm;

                // Mark staircase flag in Blue channel if tile is vertical transition
                if (graph.isWalkable(v)) {
                    if (graph.tiles.get(v)) |t| {
                        if (t == .updown_stair or t == .ramp) {
                            self.staging_buf[idx + 2] = 255;
                        }
                    }
                }
            }
        }

        // Populate Destination density (Green channel)
        var d_it = dest.iterator();
        while (d_it.next()) |entry| {
            const v = entry.key_ptr.*;
            const val = entry.value_ptr.*;
            const gx = v.x - self.origin_x;
            const gy = v.y - self.origin_y;
            const gz = v.z - self.origin_z;

            if (gx >= 0 and gx < @as(i32, @intCast(span_x)) and
                gy >= 0 and gy < @as(i32, @intCast(span_y)) and
                gz >= 0 and gz < @as(i32, @intCast(span_z)))
            {
                const ugx: usize = @intCast(gx);
                const ugy: usize = @intCast(gy);
                const ugz: usize = @intCast(gz);
                const idx = ((ugy * VOL_H + ugz) * VOL_W + ugx) * 4;
                const norm: u8 = @intFromFloat(std.math.clamp((val / peak_d) * 255.0, 0.0, 255.0));
                self.staging_buf[idx + 1] = norm;

                if (graph.isWalkable(v)) {
                    if (graph.tiles.get(v)) |t| {
                        if (t == .updown_stair or t == .ramp) {
                            self.staging_buf[idx + 2] = 255;
                        }
                    }
                }
            }
        }

        // Upload to OpenGL 3D texture
        if (self.procs.glBindTexture) |bindFn| {
            bindFn(GL_TEXTURE_3D, self.texture_id);
            if (self.procs.glTexSubImage3D) |subFn| {
                subFn(
                    GL_TEXTURE_3D,
                    0,
                    0,
                    0,
                    0,
                    @intCast(VOL_W),
                    @intCast(VOL_H),
                    @intCast(VOL_D),
                    GL_RGBA,
                    GL_UNSIGNED_BYTE,
                    self.staging_buf.ptr,
                );
            }
            bindFn(GL_TEXTURE_3D, 0);
        }
    }

    /// Render 3D volume via Direct Volume Rendering (DVR) raymarching fragment shader
    pub fn draw(
        self: *VolumeRenderer,
        camera: rl.Camera3D,
        kappa: f32,
        heatmap_mode: c_int,
        slice_mode: c_int,
        active_z: f32,
        z_spacing: f32,
    ) void {
        if (!self.isAvailable()) return;

        const b_min = self.box_world_min;
        const b_max = self.box_world_max;

        if (b_max.x <= b_min.x or b_max.y <= b_min.y or b_max.z <= b_min.z) return;

        rl.BeginShaderMode(self.shader);

        // Bind uniform parameters
        const cam_pos = [3]f32{ camera.position.x, camera.position.y, camera.position.z };
        rl.SetShaderValue(self.shader, self.loc_cam_pos, &cam_pos, rl.SHADER_UNIFORM_VEC3);

        const u_bmin = [3]f32{ b_min.x, b_min.y, b_min.z };
        rl.SetShaderValue(self.shader, self.loc_box_min, &u_bmin, rl.SHADER_UNIFORM_VEC3);

        const u_bmax = [3]f32{ b_max.x, b_max.y, b_max.z };
        rl.SetShaderValue(self.shader, self.loc_box_max, &u_bmax, rl.SHADER_UNIFORM_VEC3);

        var k = kappa;
        rl.SetShaderValue(self.shader, self.loc_kappa, &k, rl.SHADER_UNIFORM_FLOAT);

        var mode = heatmap_mode;
        rl.SetShaderValue(self.shader, self.loc_heatmap_mode, &mode, rl.SHADER_UNIFORM_INT);

        var mt = self.max_transit;
        rl.SetShaderValue(self.shader, self.loc_max_transit, &mt, rl.SHADER_UNIFORM_FLOAT);

        var md = self.max_dest;
        rl.SetShaderValue(self.shader, self.loc_max_dest, &md, rl.SHADER_UNIFORM_FLOAT);

        var step_sz: f32 = 0.4;
        rl.SetShaderValue(self.shader, self.loc_step_size, &step_sz, rl.SHADER_UNIFORM_FLOAT);

        var sm = slice_mode;
        rl.SetShaderValue(self.shader, self.loc_slice_mode, &sm, rl.SHADER_UNIFORM_INT);

        var az = active_z;
        rl.SetShaderValue(self.shader, self.loc_active_z, &az, rl.SHADER_UNIFORM_FLOAT);

        var zs = z_spacing;
        rl.SetShaderValue(self.shader, self.loc_z_spacing, &zs, rl.SHADER_UNIFORM_FLOAT);

        var ghost_factor: f32 = 0.25; // 25% depth-decayed projection for Z +/- 1
        rl.SetShaderValue(self.shader, self.loc_ghost_factor, &ghost_factor, rl.SHADER_UNIFORM_FLOAT);

        // Bind 3D texture to texture slot 1
        rl.rlActiveTextureSlot(1);
        if (self.procs.glBindTexture) |bindFn| {
            bindFn(GL_TEXTURE_3D, self.texture_id);
        }
        var slot: c_int = 1;
        rl.SetShaderValue(self.shader, self.loc_volume_tex, &slot, rl.SHADER_UNIFORM_INT);

        // Render bounding box with alpha blending and backface culling disabled
        rl.rlEnableColorBlend();
        rl.rlSetBlendMode(rl.RL_BLEND_ALPHA);
        rl.rlDisableDepthMask();
        rl.rlDisableBackfaceCulling();

        // Draw the 12 triangles of the bounding cube
        rl.rlBegin(rl.RL_TRIANGLES);
        drawBoxTriangles(b_min, b_max);
        rl.rlEnd();

        rl.rlEnableBackfaceCulling();
        rl.rlEnableDepthMask();

        // Unbind texture slot 1
        if (self.procs.glBindTexture) |bindFn| {
            bindFn(GL_TEXTURE_3D, 0);
        }
        rl.rlActiveTextureSlot(0);

        rl.EndShaderMode();
    }

    fn drawBoxTriangles(min: rl.Vector3, max: rl.Vector3) void {
        // Front face (+Z)
        rl.rlVertex3f(min.x, min.y, max.z);
        rl.rlVertex3f(max.x, min.y, max.z);
        rl.rlVertex3f(max.x, max.y, max.z);
        rl.rlVertex3f(min.x, min.y, max.z);
        rl.rlVertex3f(max.x, max.y, max.z);
        rl.rlVertex3f(min.x, max.y, max.z);

        // Back face (-Z)
        rl.rlVertex3f(max.x, min.y, min.z);
        rl.rlVertex3f(min.x, min.y, min.z);
        rl.rlVertex3f(min.x, max.y, min.z);
        rl.rlVertex3f(max.x, min.y, min.z);
        rl.rlVertex3f(min.x, max.y, min.z);
        rl.rlVertex3f(max.x, max.y, min.z);

        // Top face (+Y)
        rl.rlVertex3f(min.x, max.y, min.z);
        rl.rlVertex3f(min.x, max.y, max.z);
        rl.rlVertex3f(max.x, max.y, max.z);
        rl.rlVertex3f(min.x, max.y, min.z);
        rl.rlVertex3f(max.x, max.y, max.z);
        rl.rlVertex3f(max.x, max.y, min.z);

        // Bottom face (-Y)
        rl.rlVertex3f(min.x, min.y, max.z);
        rl.rlVertex3f(min.x, min.y, min.z);
        rl.rlVertex3f(max.x, min.y, min.z);
        rl.rlVertex3f(min.x, min.y, max.z);
        rl.rlVertex3f(max.x, min.y, min.z);
        rl.rlVertex3f(max.x, min.y, max.z);

        // Right face (+X)
        rl.rlVertex3f(max.x, min.y, min.z);
        rl.rlVertex3f(max.x, min.y, max.z);
        rl.rlVertex3f(max.x, max.y, max.z);
        rl.rlVertex3f(max.x, min.y, min.z);
        rl.rlVertex3f(max.x, max.y, max.z);
        rl.rlVertex3f(max.x, max.y, min.z);

        // Left face (-X)
        rl.rlVertex3f(min.x, min.y, max.z);
        rl.rlVertex3f(min.x, min.y, min.z);
        rl.rlVertex3f(min.x, max.y, min.z);
        rl.rlVertex3f(min.x, min.y, max.z);
        rl.rlVertex3f(min.x, max.y, min.z);
        rl.rlVertex3f(min.x, max.y, max.z);
    }
};
