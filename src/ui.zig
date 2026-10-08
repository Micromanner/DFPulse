const std = @import("std");
const c = @import("c.zig");
const rl = c.rl;

pub const Slider = struct {
    bounds: rl.Rectangle,
    min_val: f32,
    max_val: f32,
    val_ptr: *f32,
    label: []const u8,
    is_dragging: bool = false,

    pub fn updateAndDraw(self: *Slider, mouse_pos: rl.Vector2, mouse_down: bool) bool {
        const hovered = rl.CheckCollisionPointRec(mouse_pos, self.bounds);
        if (mouse_down and (hovered or self.is_dragging)) {
            self.is_dragging = true;
            const t = std.math.clamp((mouse_pos.x - self.bounds.x) / self.bounds.width, 0.0, 1.0);
            self.val_ptr.* = self.min_val + t * (self.max_val - self.min_val);
        } else if (!mouse_down) {
            self.is_dragging = false;
        }

        // Draw background track
        rl.DrawRectangleRec(self.bounds, rl.Color{ .r = 25, .g = 25, .b = 38, .a = 255 });
        rl.DrawRectangleLinesEx(self.bounds, 1.0, rl.Color{ .r = 55, .g = 55, .b = 85, .a = 255 });

        // Draw filled progress
        const t = std.math.clamp((self.val_ptr.* - self.min_val) / (self.max_val - self.min_val), 0.0, 1.0);
        const fill_w = t * self.bounds.width;
        const fill_col = if (self.is_dragging)
            rl.Color{ .r = 255, .g = 175, .b = 40, .a = 240 }
        else if (hovered)
            rl.Color{ .r = 230, .g = 145, .b = 30, .a = 220 }
        else
            rl.Color{ .r = 190, .g = 120, .b = 25, .a = 200 };

        rl.DrawRectangleRec(
            .{ .x = self.bounds.x, .y = self.bounds.y, .width = fill_w, .height = self.bounds.height },
            fill_col,
        );

        // Draw handle knob
        const handle_x = self.bounds.x + fill_w;
        const handle_y = self.bounds.y + self.bounds.height / 2.0;
        const handle_r: f32 = if (self.is_dragging or hovered) 6.0 else 4.5;
        rl.DrawCircle(@intFromFloat(handle_x), @intFromFloat(handle_y), handle_r, if (self.is_dragging) rl.GOLD else rl.WHITE);
        rl.DrawCircleLines(@intFromFloat(handle_x), @intFromFloat(handle_y), handle_r, rl.Color{ .r = 20, .g = 20, .b = 30, .a = 255 });

        return self.is_dragging or hovered;
    }
};

pub const Stepper = struct {
    bounds: rl.Rectangle,
    val_ptr: *i32,
    min_val: i32,
    max_val: i32,
    label: []const u8,

    pub fn updateAndDraw(self: *Stepper, mouse_pos: rl.Vector2, mouse_clicked: bool) bool {
        const btn_w: f32 = 28.0;
        const h = self.bounds.height;
        const minus_rec = rl.Rectangle{ .x = self.bounds.x, .y = self.bounds.y, .width = btn_w, .height = h };
        const plus_rec = rl.Rectangle{ .x = self.bounds.x + self.bounds.width - btn_w, .y = self.bounds.y, .width = btn_w, .height = h };

        const hover_minus = rl.CheckCollisionPointRec(mouse_pos, minus_rec);
        const hover_plus = rl.CheckCollisionPointRec(mouse_pos, plus_rec);

        if (mouse_clicked) {
            if (hover_minus and self.val_ptr.* > self.min_val) {
                self.val_ptr.* -= 1;
            }
            if (hover_plus and self.val_ptr.* < self.max_val) {
                self.val_ptr.* += 1;
            }
        }

        // Draw minus button
        rl.DrawRectangleRec(minus_rec, if (hover_minus) rl.Color{ .r = 50, .g = 50, .b = 80, .a = 255 } else rl.Color{ .r = 30, .g = 30, .b = 48, .a = 255 });
        rl.DrawRectangleLinesEx(minus_rec, 1.0, rl.Color{ .r = 70, .g = 70, .b = 100, .a = 255 });
        rl.DrawText("-", @intFromFloat(minus_rec.x + 10), @intFromFloat(minus_rec.y + 3), 16, rl.WHITE);

        // Draw center value display
        const center_rec = rl.Rectangle{ .x = self.bounds.x + btn_w + 4, .y = self.bounds.y, .width = self.bounds.width - (btn_w * 2 + 8), .height = h };
        rl.DrawRectangleRec(center_rec, rl.Color{ .r = 20, .g = 20, .b = 32, .a = 255 });
        rl.DrawRectangleLinesEx(center_rec, 1.0, rl.Color{ .r = 50, .g = 50, .b = 75, .a = 255 });

        var buf: [32]u8 = undefined;
        const val_str = std.fmt.bufPrintZ(&buf, "{}", .{self.val_ptr.*}) catch "0";
        const txt_w = rl.MeasureText(val_str, 13);
        const txt_x = center_rec.x + (center_rec.width - @as(f32, @floatFromInt(txt_w))) / 2.0;
        rl.DrawText(val_str, @intFromFloat(txt_x), @intFromFloat(center_rec.y + 4), 13, rl.GOLD);

        // Draw plus button
        rl.DrawRectangleRec(plus_rec, if (hover_plus) rl.Color{ .r = 50, .g = 50, .b = 80, .a = 255 } else rl.Color{ .r = 30, .g = 30, .b = 48, .a = 255 });
        rl.DrawRectangleLinesEx(plus_rec, 1.0, rl.Color{ .r = 70, .g = 70, .b = 100, .a = 255 });
        rl.DrawText("+", @intFromFloat(plus_rec.x + 8), @intFromFloat(plus_rec.y + 3), 16, rl.WHITE);

        return hover_minus or hover_plus or rl.CheckCollisionPointRec(mouse_pos, self.bounds);
    }
};

pub fn drawTransferCurvePreview(rec: rl.Rectangle, kappa: f32) void {
    // Background frame
    rl.DrawRectangleRec(rec, rl.Color{ .r = 18, .g = 18, .b = 28, .a = 255 });
    rl.DrawRectangleLinesEx(rec, 1.0, rl.Color{ .r = 45, .g = 45, .b = 70, .a = 255 });

    // Grid lines
    const mid_y = rec.y + rec.height * 0.5;
    rl.DrawLine(@intFromFloat(rec.x), @intFromFloat(mid_y), @intFromFloat(rec.x + rec.width), @intFromFloat(mid_y), rl.Color{ .r = 35, .g = 35, .b = 55, .a = 200 });

    const quarter_x = rec.x + rec.width * 0.5;
    rl.DrawLine(@intFromFloat(quarter_x), @intFromFloat(rec.y), @intFromFloat(quarter_x), @intFromFloat(rec.y + rec.height), rl.Color{ .r = 35, .g = 35, .b = 55, .a = 200 });

    // Plot mathematical transfer curve: alpha(D) = 1.0 - exp(-kappa * D)
    const steps: usize = 32;
    var prev_pt: ?rl.Vector2 = null;
    const max_d: f32 = 4.0;

    for (0..steps + 1) |i| {
        const u = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(steps));
        const d_val = u * max_d;
        const alpha = 1.0 - std.math.exp(-kappa * d_val);
        const pt = rl.Vector2{
            .x = rec.x + u * rec.width,
            .y = rec.y + rec.height - (alpha * (rec.height - 4.0)) - 2.0,
        };
        if (prev_pt) |p| {
            rl.DrawLineEx(p, pt, 2.0, rl.Color{ .r = 255, .g = 190, .b = 40, .a = 255 });
        }
        prev_pt = pt;
    }

    rl.DrawText("α(D)=1-e^(-κD)", @intFromFloat(rec.x + 4), @intFromFloat(rec.y + 3), 9, rl.SKYBLUE);
}
