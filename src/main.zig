//! Argument dispatch. One binary, three modes:
//!   avell-leds                 open the GUI
//!   avell-leds daemon          run effects, restore saved state
//!   avell-leds set <colour>    one-shot colour
const std = @import("std");
const Io = std.Io;
const daemon = @import("daemon.zig");
const effects = @import("effects.zig");
const gui = @import("gui.zig");
const privileged = @import("privileged.zig");
const state = @import("state.zig");
const sysfs = @import("sysfs.zig");

const usage =
    \\avell-leds — LED control for the Avell A52r
    \\
    \\  avell-leds                      open the GUI
    \\  avell-leds restore              re-apply the saved state and exit
    \\  avell-leds daemon               run effects and restore saved state
    \\  avell-leds set <colour>         palette name or #rrggbb
    \\  avell-leds brightness <0-4>     keyboard brightness
    \\  avell-leds effect <name>        static | fade | cycle | rainbow
    \\  avell-leds speed <1-60>         seconds per fade or hue cycle
    \\  avell-leds status               show the saved state
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;

    var args = init.minimal.args.iterate();
    _ = args.next();
    const command = args.next() orelse "";

    // Running as root means polkit launched us, and polkit lets the caller
    // choose argv. Accept only the helper loop, so the action cannot be used
    // to run anything else with privilege.
    if (std.os.linux.geteuid() == 0) {
        if (!std.mem.eql(u8, command, privileged.helper_command)) {
            try printErr(io, "refusing to run '{s}' as root; the polkit action only permits '{s}'\n", .{
                command, privileged.helper_command,
            });
            return 2;
        }
        return runHelper(io, gpa, init.minimal.environ);
    }
    if (std.mem.eql(u8, command, privileged.helper_command)) {
        try printErr(io, "'{s}' is started by polkit, not directly\n", .{privileged.helper_command});
        return 2;
    }

    if (std.mem.eql(u8, command, "help") or std.mem.eql(u8, command, "--help") or std.mem.eql(u8, command, "-h")) {
        try printOut(io, usage, .{});
        return 0;
    }

    const file_path = state.path(gpa, init.minimal.environ) catch |err| {
        try printErr(io, "cannot locate the config directory: {t}\n", .{err});
        return 1;
    };
    defer gpa.free(file_path);

    var current = state.load(io, gpa, file_path);

    if (std.mem.eql(u8, command, "status")) {
        try printOut(io, "colour  #{x:0>2}{x:0>2}{x:0>2}\neffect  {t}\nbright  {d}/4\nperiod  {d}s\nfile    {s}\n", .{
            current.color[0], current.color[1],   current.color[2],
            current.effect,   current.brightness, current.period_s,
            file_path,
        });
        return 0;
    }

    const led = sysfs.Led.open(io) catch |err| {
        try printErr(io,
            \\cannot open the keyboard LED: {t}
            \\
            \\The uniwill_laptop module must be loaded with force=1 on this chassis:
            \\  sudo modprobe -r uniwill_laptop; sudo modprobe uniwill_laptop force=1
            \\See install/ for the files that make that permanent.
            \\
        , .{err});
        return 1;
    };
    defer led.close(io);

    if (command.len == 0) {
        gui.run(io, gpa, led, file_path, current) catch |err| {
            try printErr(io, "GUI failed: {t}\n", .{err});
            return 1;
        };
        return 0;
    }

    if (std.mem.eql(u8, command, "daemon")) {
        try daemon.run(io, gpa, led, file_path);
        return 0;
    }

    // Run at login to bring the saved colour back. Always exits 0: a login
    // service that fails because the session is not active yet should not be
    // reported as a broken unit.
    if (std.mem.eql(u8, command, "restore")) {
        var applied = daemon.applyOnce(io, led, current);
        if (applied.allOk()) return 0;
        if (applied.needsPrivilege()) {
            privileged.ensureHelper(io, gpa) catch |err| {
                std.log.warn("could not restore colour: {t} ({s})", .{ err, privileged.hint(err) });
                return 0;
            };
        }
        return 0;
    }

    const value = args.next() orelse {
        try printErr(io, "{s} needs an argument\n\n{s}", .{ command, usage });
        return 2;
    };

    if (std.mem.eql(u8, command, "set")) {
        const c = effects.parseColor(value) orelse {
            try printErr(io, "unknown colour '{s}'. Names: ", .{value});
            for (effects.palette, 0..) |entry, i|
                try printErr(io, "{s}{s}", .{ if (i == 0) "" else ", ", entry.name });
            try printErr(io, ". Or use #rrggbb.\n", .{});
            return 2;
        };
        current.setRgb(c);
        // A fixed colour is invisible while the firmware animation runs.
        if (current.effect == .rainbow) current.effect = .static;
    } else if (std.mem.eql(u8, command, "brightness")) {
        current.brightness = std.fmt.parseInt(u8, value, 10) catch {
            try printErr(io, "brightness must be 0-4, got '{s}'\n", .{value});
            return 2;
        };
        if (current.brightness > 4) {
            try printErr(io, "brightness must be 0-4, got '{s}'\n", .{value});
            return 2;
        }
    } else if (std.mem.eql(u8, command, "effect")) {
        current.effect = std.meta.stringToEnum(effects.Effect, value) orelse {
            try printErr(io, "effect must be static, fade, cycle or rainbow, got '{s}'\n", .{value});
            return 2;
        };
    } else if (std.mem.eql(u8, command, "speed")) {
        const secs = std.fmt.parseInt(u16, value, 10) catch 0;
        if (secs < 1 or secs > 60) {
            try printErr(io, "speed must be 1-60 seconds, got '{s}'\n", .{value});
            return 2;
        }
        current.period_s = secs;
    } else {
        try printErr(io, "unknown command '{s}'\n\n{s}", .{ command, usage });
        return 2;
    }

    // Save first: the state file is how the privileged helper and any running
    // daemon learn about the change, so the preference must be recorded even
    // when this process cannot write the hardware itself.
    try state.save(io, gpa, file_path, current);

    var applied = daemon.applyOnce(io, led, current);
    if (applied.allOk()) return 0;

    if (applied.needsPrivilege()) {
        privileged.ensureHelper(io, gpa) catch |err| {
            try printErr(io, "colour needs privilege: {t}\n  {s}\n", .{ err, privileged.hint(err) });
            if (applied.brightness == null)
                try printErr(io, "  brightness was applied through logind and did take effect.\n", .{});
            return 1;
        };
        // The helper now owns the writes and picks the change up from the
        // state file already saved above.
        return 0;
    }

    if (applied.color) |err| try printErr(io, "colour write failed: {t}\n", .{err});
    if (applied.rainbow) |err| try printErr(io, "rainbow write failed: {t}\n", .{err});
    if (applied.brightness) |err| try printErr(io, "brightness write failed: {t}\n", .{err});
    return 1;
}

/// The privileged half, run as root by polkit. Applies the calling user's
/// state file and keeps animating it.
fn runHelper(io: Io, gpa: std.mem.Allocator, env: std.process.Environ) !u8 {
    const file_path = privileged.callerStateFile(gpa, env) catch |err| {
        try printErr(io, "helper refused to start: {t}\n", .{err});
        return 2;
    };
    defer gpa.free(file_path);

    const led = sysfs.Led.open(io) catch |err| {
        try printErr(io, "helper cannot open the keyboard LED: {t}\n", .{err});
        return 1;
    };
    defer led.close(io);

    privileged.writePidFile(io);
    defer privileged.removePidFile(io);

    try daemon.run(io, gpa, led, file_path);
    return 0;
}

fn printOut(io: Io, comptime fmt: []const u8, args: anytype) !void {
    var buf: [512]u8 = undefined;
    var w = Io.File.stdout().writerStreaming(io, &buf);
    try w.interface.print(fmt, args);
    try w.interface.flush();
}

fn printErr(io: Io, comptime fmt: []const u8, args: anytype) !void {
    var buf: [1024]u8 = undefined;
    var w = Io.File.stderr().writerStreaming(io, &buf);
    try w.interface.print(fmt, args);
    try w.interface.flush();
}

test {
    _ = effects;
    _ = state;
    _ = sysfs;
    _ = daemon;
    _ = gui;
    _ = privileged;
}
