//! Pure colour maths. No I/O, so it is fully unit-testable.
const std = @import("std");
const Rgb = @import("sysfs.zig").Rgb;

pub const Effect = enum {
    /// One fixed colour.
    static,
    /// Breathing fade on the chosen colour.
    fade,
    /// Software cycle through the hue wheel.
    cycle,
    /// Firmware `rainbow_animation`. Colour is handled by the EC, not by us.
    rainbow,
};

/// Dimmest point of the breathing fade, as a fraction of the base colour.
const fade_floor = 0.08;

/// Colour for `effect` at `elapsed_ms` into a cycle of `period_ms`.
pub fn colorAt(effect: Effect, base: Rgb, elapsed_ms: u64, period_ms: u64) Rgb {
    return switch (effect) {
        .static, .rainbow => base,
        .fade => scale(base, fade_floor + (1.0 - fade_floor) * triangle(phase(elapsed_ms, period_ms))),
        .cycle => hsvToRgb(phase(elapsed_ms, period_ms) * 360.0, 1.0, 1.0),
    };
}

/// Position within the current period, in [0,1).
pub fn phase(elapsed_ms: u64, period_ms: u64) f32 {
    const p = @max(period_ms, 1);
    return @as(f32, @floatFromInt(elapsed_ms % p)) / @as(f32, @floatFromInt(p));
}

/// 0 at the edges of the period, 1 at the middle, so a fade is symmetric.
fn triangle(p: f32) f32 {
    return 1.0 - 2.0 * @abs(p - 0.5);
}

fn scale(c: Rgb, f: f32) Rgb {
    return .{ .r = mul(c.r, f), .g = mul(c.g, f), .b = mul(c.b, f) };
}

fn mul(v: u8, f: f32) u8 {
    const x = @round(@as(f32, @floatFromInt(v)) * f);
    return @intFromFloat(std.math.clamp(x, 0, 255));
}

pub fn hsvToRgb(h_deg: f32, s: f32, v: f32) Rgb {
    const h = @mod(h_deg, 360.0) / 60.0;
    const c = v * s;
    const x = c * (1.0 - @abs(@mod(h, 2.0) - 1.0));
    const m = v - c;
    const t: [3]f32 = switch (@as(u32, @intFromFloat(h))) {
        0 => .{ c, x, 0 },
        1 => .{ x, c, 0 },
        2 => .{ 0, c, x },
        3 => .{ 0, x, c },
        4 => .{ x, 0, c },
        else => .{ c, 0, x },
    };
    return .{ .r = mul(255, t[0] + m), .g = mul(255, t[1] + m), .b = mul(255, t[2] + m) };
}

/// Colours the GUI offers and `set` accepts by name. The hardware has 51
/// levels per channel, so these are spaced to stay distinguishable.
pub const palette = [_]struct { name: []const u8, rgb: Rgb }{
    .{ .name = "red", .rgb = .{ .r = 255, .g = 0, .b = 0 } },
    .{ .name = "orange", .rgb = .{ .r = 255, .g = 96, .b = 0 } },
    .{ .name = "amber", .rgb = .{ .r = 255, .g = 168, .b = 0 } },
    .{ .name = "yellow", .rgb = .{ .r = 255, .g = 255, .b = 0 } },
    .{ .name = "lime", .rgb = .{ .r = 168, .g = 255, .b = 0 } },
    .{ .name = "green", .rgb = .{ .r = 0, .g = 255, .b = 0 } },
    .{ .name = "spring", .rgb = .{ .r = 0, .g = 255, .b = 128 } },
    .{ .name = "cyan", .rgb = .{ .r = 0, .g = 255, .b = 255 } },
    .{ .name = "azure", .rgb = .{ .r = 0, .g = 128, .b = 255 } },
    .{ .name = "blue", .rgb = .{ .r = 0, .g = 0, .b = 255 } },
    .{ .name = "indigo", .rgb = .{ .r = 96, .g = 0, .b = 255 } },
    .{ .name = "violet", .rgb = .{ .r = 168, .g = 0, .b = 255 } },
    .{ .name = "magenta", .rgb = .{ .r = 255, .g = 0, .b = 255 } },
    .{ .name = "pink", .rgb = .{ .r = 255, .g = 0, .b = 128 } },
    .{ .name = "warm", .rgb = .{ .r = 255, .g = 168, .b = 112 } },
    .{ .name = "white", .rgb = .{ .r = 255, .g = 255, .b = 255 } },
    .{ .name = "off", .rgb = .{ .r = 0, .g = 0, .b = 0 } },
};

/// Accepts a palette name or `#rrggbb` / `rrggbb`.
pub fn parseColor(text: []const u8) ?Rgb {
    for (palette) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.name, text)) return entry.rgb;
    }
    const hex = if (text.len > 0 and text[0] == '#') text[1..] else text;
    if (hex.len != 6) return null;
    var out: [3]u8 = undefined;
    for (&out, 0..) |*v, i| {
        v.* = std.fmt.parseInt(u8, hex[i * 2 ..][0..2], 16) catch return null;
    }
    return .{ .r = out[0], .g = out[1], .b = out[2] };
}

const red: Rgb = .{ .r = 255, .g = 0, .b = 0 };

test "static and rainbow pass the base colour through" {
    try std.testing.expect(colorAt(.static, red, 1234, 5000).eql(red));
    try std.testing.expect(colorAt(.rainbow, red, 1234, 5000).eql(red));
}

test "fade peaks mid-period and dips at the edges" {
    try std.testing.expect(colorAt(.fade, red, 500, 1000).eql(red));
    const dim = colorAt(.fade, red, 0, 1000);
    try std.testing.expectEqual(@as(u8, 20), dim.r);
    try std.testing.expectEqual(@as(u8, 0), dim.g);
    // Symmetric: a quarter in matches a quarter from the end.
    try std.testing.expect(colorAt(.fade, red, 250, 1000).eql(colorAt(.fade, red, 750, 1000)));
}

test "cycle walks the hue wheel and wraps" {
    try std.testing.expect(colorAt(.cycle, red, 0, 900).eql(.{ .r = 255, .g = 0, .b = 0 }));
    try std.testing.expect(colorAt(.cycle, red, 300, 900).eql(.{ .r = 0, .g = 255, .b = 0 }));
    try std.testing.expect(colorAt(.cycle, red, 600, 900).eql(.{ .r = 0, .g = 0, .b = 255 }));
    try std.testing.expect(colorAt(.cycle, red, 900, 900).eql(colorAt(.cycle, red, 0, 900)));
}

test "zero period does not divide by zero" {
    try std.testing.expectEqual(@as(f32, 0), phase(42, 0));
}

test "parseColor takes names and hex, rejects junk" {
    try std.testing.expect(parseColor("CYAN").?.eql(.{ .r = 0, .g = 255, .b = 255 }));
    try std.testing.expect(parseColor("#1a2b3c").?.eql(.{ .r = 0x1a, .g = 0x2b, .b = 0x3c }));
    try std.testing.expect(parseColor("ff8800").?.eql(.{ .r = 255, .g = 136, .b = 0 }));
    try std.testing.expectEqual(@as(?Rgb, null), parseColor("mauve"));
    try std.testing.expectEqual(@as(?Rgb, null), parseColor("#12345"));
}
