//! `~/.config/avell-leds/state.json`. The GUI and the CLI write it, the daemon
//! watches its mtime. That is the whole IPC layer.
const std = @import("std");
const Io = std.Io;
const effects = @import("effects.zig");
const sysfs = @import("sysfs.zig");

pub const dir_name = "avell-leds";
pub const file_name = "state.json";

pub const State = struct {
    color: [3]u8 = .{ 255, 0, 0 },
    brightness: u8 = 4,
    effect: effects.Effect = .static,
    /// Duration of one full fade or hue cycle.
    period_s: u16 = 10,

    pub fn rgb(s: State) sysfs.Rgb {
        return .{ .r = s.color[0], .g = s.color[1], .b = s.color[2] };
    }

    pub fn setRgb(s: *State, c: sysfs.Rgb) void {
        s.color = .{ c.r, c.g, c.b };
    }

    pub fn periodMs(s: State) u64 {
        return @as(u64, @max(s.period_s, 1)) * 1000;
    }
};

/// Caller owns the result. `$XDG_CONFIG_HOME` then `$HOME/.config`.
pub fn path(gpa: std.mem.Allocator, env: std.process.Environ) ![]u8 {
    if (env.getPosix("XDG_CONFIG_HOME")) |base| {
        if (base.len > 0)
            return std.fs.path.join(gpa, &.{ base, dir_name, file_name });
    }
    const home = env.getPosix("HOME") orelse return error.NoHomeDirectory;
    return std.fs.path.join(gpa, &.{ home, ".config", dir_name, file_name });
}

/// Falls back to defaults for a missing or corrupt file: a bad state file must
/// not stop the daemon from lighting the keyboard.
pub fn load(io: Io, gpa: std.mem.Allocator, file_path: []const u8) State {
    const text = Io.Dir.cwd().readFileAlloc(io, file_path, gpa, .limited(64 * 1024)) catch return .{};
    defer gpa.free(text);
    const parsed = std.json.parseFromSlice(State, gpa, text, .{
        .ignore_unknown_fields = true,
    }) catch return .{};
    defer parsed.deinit();
    return clamp(parsed.value);
}

pub fn save(io: Io, gpa: std.mem.Allocator, file_path: []const u8, s: State) !void {
    const text = try std.json.Stringify.valueAlloc(gpa, clamp(s), .{ .whitespace = .indent_2 });
    defer gpa.free(text);

    if (std.fs.path.dirname(file_path)) |parent|
        Io.Dir.cwd().createDirPath(io, parent) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = file_path, .data = text });
}

pub fn mtimeNs(io: Io, file_path: []const u8) ?i96 {
    const st = Io.Dir.cwd().statFile(io, file_path, .{}) catch return null;
    return st.mtime.nanoseconds;
}

fn clamp(s: State) State {
    var out = s;
    out.brightness = @min(out.brightness, 4);
    out.period_s = std.math.clamp(out.period_s, 1, 60);
    return out;
}

test "defaults survive a corrupt file and clamping holds" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const s = load(io, gpa, "/nonexistent/avell-leds/state.json");
    try std.testing.expectEqual(effects.Effect.static, s.effect);
    try std.testing.expectEqual(@as(u8, 4), s.brightness);

    const wild: State = .{ .brightness = 99, .period_s = 9999 };
    try std.testing.expectEqual(@as(u8, 4), clamp(wild).brightness);
    try std.testing.expectEqual(@as(u16, 60), clamp(wild).period_s);
}

fn testEnviron(comptime vars: []const [*:0]const u8) std.process.Environ {
    // The array has to live in a const decl, not a comptime var, or the
    // resulting slice points at comptime-only memory.
    const holder = struct {
        const arr: [vars.len:null]?[*:0]const u8 = blk: {
            var s: [vars.len:null]?[*:0]const u8 = undefined;
            for (&s, vars) |*dst, src| dst.* = src;
            break :blk s;
        };
    };
    return .{ .block = .{ .slice = &holder.arr } };
}

test "path prefers XDG_CONFIG_HOME, falls back to HOME" {
    const gpa = std.testing.allocator;

    const xdg = try path(gpa, testEnviron(&.{ "HOME=/home/t", "XDG_CONFIG_HOME=/xdg" }));
    defer gpa.free(xdg);
    try std.testing.expectEqualStrings("/xdg/avell-leds/state.json", xdg);

    // An empty XDG_CONFIG_HOME must not produce a relative path.
    const empty = try path(gpa, testEnviron(&.{ "HOME=/home/t", "XDG_CONFIG_HOME=" }));
    defer gpa.free(empty);
    try std.testing.expectEqualStrings("/home/t/.config/avell-leds/state.json", empty);

    const home = try path(gpa, testEnviron(&.{"HOME=/home/t"}));
    defer gpa.free(home);
    try std.testing.expectEqualStrings("/home/t/.config/avell-leds/state.json", home);

    try std.testing.expectError(error.NoHomeDirectory, path(gpa, testEnviron(&.{"PATH=/usr/bin"})));
}

test "save creates the parent directory and load reads it back" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file_path = try std.fs.path.join(gpa, &.{
        ".zig-cache", "tmp", &tmp.sub_path, "nested", file_name,
    });
    defer gpa.free(file_path);

    // Nothing there yet: defaults, no error.
    try std.testing.expectEqual(effects.Effect.static, load(io, gpa, file_path).effect);

    const written: State = .{ .color = .{ 255, 0, 0 }, .brightness = 3, .effect = .fade, .period_s = 12 };
    try save(io, gpa, file_path, written);

    const read_back = load(io, gpa, file_path);
    try std.testing.expect(read_back.rgb().eql(.{ .r = 255, .g = 0, .b = 0 }));
    try std.testing.expectEqual(effects.Effect.fade, read_back.effect);
    try std.testing.expectEqual(@as(u8, 3), read_back.brightness);
    try std.testing.expectEqual(@as(u64, 12_000), read_back.periodMs());
    try std.testing.expect(mtimeNs(io, file_path) != null);

    // Saving twice must overwrite, not append.
    try save(io, gpa, file_path, .{ .effect = .cycle });
    try std.testing.expectEqual(effects.Effect.cycle, load(io, gpa, file_path).effect);
}

test "out-of-range values in the file are clamped, not trusted" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file_path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, file_name });
    defer gpa.free(file_path);

    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = file_path,
        .data =
        \\{"color":[9,9,9],"brightness":200,"effect":"cycle","period_s":5000}
        ,
    });
    const s = load(io, gpa, file_path);
    try std.testing.expectEqual(@as(u8, 4), s.brightness);
    try std.testing.expectEqual(@as(u16, 60), s.period_s);
}

test "round trips through json" {
    const gpa = std.testing.allocator;
    const original: State = .{ .color = .{ 1, 2, 3 }, .brightness = 2, .effect = .cycle, .period_s = 7 };
    const text = try std.json.Stringify.valueAlloc(gpa, original, .{});
    defer gpa.free(text);
    const parsed = try std.json.parseFromSlice(State, gpa, text, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(effects.Effect.cycle, parsed.value.effect);
    try std.testing.expectEqual(@as(u16, 7), parsed.value.period_s);
    try std.testing.expectEqual(@as(u8, 3), parsed.value.color[2]);
}
