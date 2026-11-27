//! The only module that touches the filesystem. Talks to the `uniwill_laptop`
//! kernel driver through sysfs; never to the EC directly.
const std = @import("std");
const Io = std.Io;

pub const Rgb = struct {
    r: u8,
    g: u8,
    b: u8,

    pub fn eql(a: Rgb, b: Rgb) bool {
        return a.r == b.r and a.g == b.g and a.b == b.b;
    }
};

const leds_root = "/sys/class/leds";
const kbd_suffix = ":kbd_backlight";
const rainbow_path = "/sys/devices/platform/INOU0000:00/rainbow_animation";

pub const OpenError = error{KeyboardLedNotFound} || Io.Dir.OpenError;

pub const Led = struct {
    dir: Io.Dir,
    /// The sysfs device name, kept because logind addresses the LED by name
    /// rather than by path. Null-terminated for the C call.
    name_buf: [Io.Dir.max_name_bytes:0]u8,
    name_len: usize,
    /// Per-channel ceiling from `multi_max_intensity` (50 on the A52r).
    max_intensity: u16,
    /// From `max_brightness` (4 on the A52r).
    max_brightness: u8,

    pub fn name(led: *const Led) [:0]const u8 {
        return led.name_buf[0..led.name_len :0];
    }

    /// Finds the multicolor keyboard LED by name suffix, so a driver rename of
    /// the `uniwill:multicolor:` prefix does not break discovery.
    pub fn open(io: Io) OpenError!Led {
        var root = try Io.Dir.openDirAbsolute(io, leds_root, .{ .iterate = true });
        defer root.close(io);

        var name_buf: [Io.Dir.max_name_bytes:0]u8 = @splat(0);
        var name_len: usize = 0;
        var it = root.iterate();
        while (it.next(io) catch null) |entry| {
            if (std.mem.endsWith(u8, entry.name, kbd_suffix) and entry.name.len <= Io.Dir.max_name_bytes) {
                @memcpy(name_buf[0..entry.name.len], entry.name);
                name_len = entry.name.len;
                break;
            }
        }
        if (name_len == 0) return error.KeyboardLedNotFound;

        const dir = try root.openDir(io, name_buf[0..name_len], .{});
        return .{
            .dir = dir,
            .name_buf = name_buf,
            .name_len = name_len,
            .max_intensity = readFirstInt(dir, io, "multi_max_intensity", u16) orelse 50,
            .max_brightness = readFirstInt(dir, io, "max_brightness", u8) orelse 4,
        };
    }

    pub fn close(led: Led, io: Io) void {
        led.dir.close(io);
    }

    pub fn setBrightness(led: Led, io: Io, level: u8) !void {
        var buf: [8]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "{d}", .{@min(level, led.max_brightness)}) catch unreachable;
        try writeAttr(led.dir, io, "brightness", s);
    }

    pub fn getBrightness(led: Led, io: Io) ?u8 {
        return readFirstInt(led.dir, io, "brightness", u8);
    }

    /// Takes 8-bit sRGB and rescales to the driver's 0..max_intensity range.
    pub fn setColor(led: Led, io: Io, c: Rgb) !void {
        var buf: [32]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "{d} {d} {d}", .{
            scaleDown(c.r, led.max_intensity),
            scaleDown(c.g, led.max_intensity),
            scaleDown(c.b, led.max_intensity),
        }) catch unreachable;
        try writeAttr(led.dir, io, "multi_intensity", s);
    }

    pub fn getColor(led: Led, io: Io) ?Rgb {
        var buf: [64]u8 = undefined;
        const raw = led.dir.readFile(io, "multi_intensity", &buf) catch return null;
        var it = std.mem.tokenizeAny(u8, raw, " \t\n");
        var ch: [3]u8 = undefined;
        for (&ch) |*v| {
            const tok = it.next() orelse return null;
            const n = std.fmt.parseInt(u16, tok, 10) catch return null;
            v.* = scaleUp(n, led.max_intensity);
        }
        return .{ .r = ch[0], .g = ch[1], .b = ch[2] };
    }
};

/// Firmware rainbow animation. On/off only; the firmware exposes no speed.
/// While it runs it overrides `multi_intensity`, so a fixed colour is invisible.
pub fn setRainbow(io: Io, on: bool) !void {
    var file = try Io.Dir.openFileAbsolute(io, rainbow_path, .{ .mode = .write_only });
    defer file.close(io);
    try file.writeStreamingAll(io, if (on) "1" else "0");
}

pub fn getRainbow(io: Io) ?bool {
    var buf: [16]u8 = undefined;
    // An absolute sub_path makes `openat` ignore the cwd handle.
    const raw = Io.Dir.cwd().readFile(io, rainbow_path, &buf) catch return null;
    const trimmed = std.mem.trim(u8, raw, " \t\n");
    return !std.mem.eql(u8, trimmed, "0");
}

fn writeAttr(dir: Io.Dir, io: Io, name: []const u8, data: []const u8) !void {
    // No O_CREAT/O_TRUNC: sysfs attributes already exist and truncation is meaningless.
    var file = try dir.openFile(io, name, .{ .mode = .write_only });
    defer file.close(io);
    try file.writeStreamingAll(io, data);
}

fn readFirstInt(dir: Io.Dir, io: Io, name: []const u8, comptime T: type) ?T {
    var buf: [64]u8 = undefined;
    const raw = dir.readFile(io, name, &buf) catch return null;
    var it = std.mem.tokenizeAny(u8, raw, " \t\n");
    return std.fmt.parseInt(T, it.next() orelse return null, 10) catch null;
}

pub fn scaleDown(v: u8, max: u16) u16 {
    return @intCast((@as(u32, v) * max + 127) / 255);
}

pub fn scaleUp(v: u16, max: u16) u8 {
    if (max == 0) return 0;
    return @intCast(@min(255, (@as(u32, v) * 255 + max / 2) / max));
}

test "every palette colour stays distinct after the 0-50 rescale" {
    const palette = @import("effects.zig").palette;
    var seen: [palette.len][3]u16 = undefined;
    for (palette, 0..) |entry, i| {
        seen[i] = .{
            scaleDown(entry.rgb.r, 50),
            scaleDown(entry.rgb.g, 50),
            scaleDown(entry.rgb.b, 50),
        };
    }
    for (seen, 0..) |a, i| {
        for (seen[i + 1 ..]) |b| try std.testing.expect(!std.mem.eql(u16, &a, &b));
    }
}

test "scale endpoints survive the round trip" {
    try std.testing.expectEqual(@as(u16, 0), scaleDown(0, 50));
    try std.testing.expectEqual(@as(u16, 50), scaleDown(255, 50));
    try std.testing.expectEqual(@as(u16, 25), scaleDown(128, 50));
    try std.testing.expectEqual(@as(u8, 0), scaleUp(0, 50));
    try std.testing.expectEqual(@as(u8, 255), scaleUp(50, 50));
    try std.testing.expectEqual(@as(u8, 0), scaleUp(7, 0));
}
