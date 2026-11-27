//! Tick loop: applies the saved state, animates the software effects, and
//! reloads when the state file's mtime changes.
const std = @import("std");
const Io = std.Io;
const effects = @import("effects.zig");
const logind = @import("logind.zig");
const state = @import("state.zig");
const sysfs = @import("sysfs.zig");

/// logind first: it needs no privilege at all and works while the sysfs
/// attribute is still root-owned. Direct sysfs is the fallback for the cases
/// logind refuses, such as a non-active session or a seatless device.
pub fn setBrightness(io: Io, led: *const sysfs.Led, level: u8) !void {
    const clamped = @min(level, led.max_brightness);
    if (logind.setKeyboardBrightness(led.name().ptr, clamped)) |_| return else |_| {}
    return led.setBrightness(io, clamped);
}

/// Floor on the tick period. Every colour write goes WMI -> ACPI -> EC, and
/// that EC also drives the fans and charging, so the write rate stays capped.
pub const min_tick_ms: u64 = 100;

/// Animations get ~60 steps per period; a static colour just polls the file.
const steps_per_period: u64 = 60;
const idle_tick_ms: u64 = 500;

pub fn tickMs(effect: effects.Effect, period_ms: u64) u64 {
    return switch (effect) {
        .static, .rainbow => idle_tick_ms,
        .fade, .cycle => @max(min_tick_ms, period_ms / steps_per_period),
    };
}

/// What a single apply managed to do. Brightness goes through logind and
/// succeeds with no privilege; colour and the rainbow flag need the helper.
/// Reporting them separately is what lets the GUI say "brightness worked,
/// colour needs setup" instead of one misleading error.
pub const Applied = struct {
    brightness: ?anyerror = null,
    color: ?anyerror = null,
    rainbow: ?anyerror = null,

    pub fn allOk(a: Applied) bool {
        return a.brightness == null and a.color == null and a.rainbow == null;
    }

    /// True when the only thing standing in the way is write permission.
    pub fn needsPrivilege(a: Applied) bool {
        for ([_]?anyerror{ a.color, a.rainbow, a.brightness }) |maybe| {
            if (maybe) |err| if (err == error.AccessDenied or err == error.PermissionDenied) return true;
        }
        return false;
    }
};

/// Applies a state once, without animating. Shared by the CLI and the GUI.
/// Attempts every write regardless of earlier failures.
pub fn applyOnce(io: Io, led: sysfs.Led, s: state.State) Applied {
    var result: Applied = .{};
    // The firmware animation overrides multi_intensity, so it has to be off
    // for any software effect to be visible.
    sysfs.setRainbow(io, s.effect == .rainbow) catch |err| {
        result.rainbow = err;
    };
    setBrightness(io, &led, s.brightness) catch |err| {
        result.brightness = err;
    };
    if (s.effect != .rainbow) led.setColor(io, s.rgb()) catch |err| {
        result.color = err;
    };
    return result;
}

test "Applied reports per-channel outcomes" {
    const all_good: Applied = .{};
    try std.testing.expect(all_good.allOk());
    try std.testing.expect(!all_good.needsPrivilege());

    // The realistic unprivileged case: logind took brightness, sysfs refused
    // the rest. That must not read as a total failure.
    const partial: Applied = .{ .color = error.AccessDenied, .rainbow = error.AccessDenied };
    try std.testing.expect(!partial.allOk());
    try std.testing.expect(partial.needsPrivilege());

    const other: Applied = .{ .color = error.KeyboardLedNotFound };
    try std.testing.expect(!other.allOk());
    try std.testing.expect(!other.needsPrivilege());
}

pub fn run(io: Io, gpa: std.mem.Allocator, led: sysfs.Led, file_path: []const u8) !void {
    var current = state.load(io, gpa, file_path);
    var seen_mtime = state.mtimeNs(io, file_path);
    var started = Io.Timestamp.now(io, .awake);
    var last_written: ?sysfs.Rgb = null;
    var last_effect: ?effects.Effect = null;

    while (true) {
        const mtime = state.mtimeNs(io, file_path);
        if (mtime != seen_mtime) {
            seen_mtime = mtime;
            current = state.load(io, gpa, file_path);
            started = Io.Timestamp.now(io, .awake);
            last_written = null;
            last_effect = null;
        }

        if (last_effect != current.effect) {
            last_effect = current.effect;
            // The firmware animation overrides multi_intensity, so it has to be
            // off for any software effect to be visible.
            sysfs.setRainbow(io, current.effect == .rainbow) catch |err|
                std.log.warn("rainbow_animation write failed: {t}", .{err});
            setBrightness(io, &led, current.brightness) catch |err|
                std.log.warn("brightness write failed: {t}", .{err});
        }

        if (current.effect != .rainbow) {
            const elapsed = started.durationTo(Io.Timestamp.now(io, .awake)).nanoseconds;
            const elapsed_ms: u64 = @intCast(@divTrunc(@max(elapsed, 0), std.time.ns_per_ms));
            const want = effects.colorAt(current.effect, current.rgb(), elapsed_ms, current.periodMs());
            if (last_written == null or !last_written.?.eql(want)) {
                led.setColor(io, want) catch |err|
                    std.log.warn("colour write failed: {t}", .{err});
                last_written = want;
            }
        }

        try io.sleep(.fromMilliseconds(@intCast(tickMs(current.effect, current.periodMs()))), .awake);
    }
}

test "tick rate respects the EC floor and the step budget" {
    try std.testing.expectEqual(idle_tick_ms, tickMs(.static, 10_000));
    try std.testing.expectEqual(idle_tick_ms, tickMs(.rainbow, 10_000));
    // 60 s / 60 steps = 1 s per step.
    try std.testing.expectEqual(@as(u64, 1000), tickMs(.cycle, 60_000));
    // 1 s / 60 steps would be 16 ms, clamped up to the floor.
    try std.testing.expectEqual(min_tick_ms, tickMs(.fade, 1000));
}
