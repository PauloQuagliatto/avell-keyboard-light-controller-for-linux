//! Colour writes through polkit.
//!
//! `multi_intensity` and `rainbow_animation` have no unprivileged interface:
//! sysfs rejects ACLs and logind only covers the `brightness` attribute. So
//! the writes happen in a root helper that polkit starts on demand.
//!
//! The helper is this same binary, installed root-owned at `helper_path` and
//! registered in a polkit action. It runs the normal daemon loop, watching the
//! calling user's state file. The GUI then needs no LED access at all: it
//! writes `state.json` and the helper applies it.
//!
//! Trust boundary: polkit hands the helper an argv the caller controls, so the
//! helper takes **no path argument**. It derives the state file from
//! `PKEXEC_UID`, which only pkexec can set, and refuses uid 0.
const std = @import("std");
const Io = std.Io;
const state = @import("state.zig");

/// Where install.sh puts the root-owned copy. The polkit action's
/// `exec.path` annotation must match this exactly, and the directory must not
/// be user-writable, or the action would grant root to arbitrary code.
pub const helper_path = "/usr/lib/avell-leds/avell-leds";
pub const helper_command = "helper-daemon";
pub const pid_path = "/run/avell-leds.pid";
pub const policy_path = "/usr/share/polkit-1/actions/dev.avell.leds.policy";

pub const Error = error{
    HelperNotInstalled,
    PolicyNotInstalled,
    PkexecUnavailable,
    PkexecRefused,
};

/// True when a privileged helper is already applying this project's state.
pub fn helperRunning(io: Io) bool {
    var buf: [32]u8 = undefined;
    const raw = Io.Dir.cwd().readFile(io, pid_path, &buf) catch return false;
    const pid = std.fmt.parseInt(u32, std.mem.trim(u8, raw, " \t\n"), 10) catch return false;
    return pidIsHelper(io, pid);
}

/// A stale pid file outlives a killed helper, and the kernel reuses pids, so
/// the process named by the file has to be confirmed as one of ours.
fn pidIsHelper(io: Io, pid: u32) bool {
    var path_buf: [64]u8 = undefined;
    const comm_path = std.fmt.bufPrint(&path_buf, "/proc/{d}/comm", .{pid}) catch return false;
    var comm_buf: [64]u8 = undefined;
    const comm = Io.Dir.cwd().readFile(io, comm_path, &comm_buf) catch return false;
    return std.mem.startsWith(u8, std.mem.trim(u8, comm, " \t\n"), "avell-leds");
}

/// Starts the privileged helper through pkexec, unless one is already running.
///
/// With the shipped policy (`allow_active=yes`) this is silent for the active
/// local session: no password, and no polkit agent required. Without the
/// policy installed, pkexec falls back to authenticating, finds no agent in a
/// bare Wayland session, and fails — hence the specific errors.
pub fn ensureHelper(io: Io, gpa: std.mem.Allocator) Error!void {
    if (helperRunning(io)) return;

    Io.Dir.cwd().access(io, helper_path, .{}) catch return error.HelperNotInstalled;
    Io.Dir.cwd().access(io, policy_path, .{}) catch return error.PolicyNotInstalled;

    _ = gpa;
    var child = std.process.spawn(io, .{
        .argv = &.{ "pkexec", helper_path, helper_command },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return error.PkexecUnavailable;

    // pkexec exits non-zero when authorisation is refused. A granted launch
    // keeps running and writes the pid file, so poll for that instead.
    for (0..20) |_| {
        io.sleep(.fromMilliseconds(100), .awake) catch break;
        if (helperRunning(io)) return;
    }
    child.kill(io);
    return error.PkexecRefused;
}

/// Runs in the helper, as root. Resolves the state file of the user who
/// invoked pkexec; never trusts a caller-supplied path.
pub fn callerStateFile(gpa: std.mem.Allocator, env: std.process.Environ) ![]u8 {
    const uid_text = env.getPosix("PKEXEC_UID") orelse return error.NotStartedByPkexec;
    const uid = std.fmt.parseInt(std.posix.uid_t, uid_text, 10) catch return error.NotStartedByPkexec;
    if (uid == 0) return error.RefusingRootCaller;

    const pw = std.c.getpwuid(uid) orelse return error.UnknownCaller;
    const home_ptr = pw.dir orelse return error.UnknownCaller;
    const home = std.mem.span(home_ptr);
    if (home.len == 0 or home[0] != '/') return error.UnknownCaller;

    return std.fs.path.join(gpa, &.{ home, ".config", state.dir_name, state.file_name });
}

pub fn writePidFile(io: Io) void {
    var buf: [16]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d}", .{std.os.linux.getpid()}) catch return;
    Io.Dir.cwd().writeFile(io, .{ .sub_path = pid_path, .data = text }) catch |err|
        std.log.warn("could not write {s}: {t}", .{ pid_path, err });
}

pub fn removePidFile(io: Io) void {
    Io.Dir.cwd().deleteFile(io, pid_path) catch {};
}

/// One line explaining what the user has to do, for each failure mode.
pub fn hint(err: anyerror) []const u8 {
    return switch (err) {
        error.HelperNotInstalled, error.PolicyNotInstalled => "colour needs a one-time setup: run `sudo ./install.sh` in the project directory",
        error.PkexecRefused => "polkit refused to start the helper; install a polkit agent (hyprpolkitagent) or re-run `sudo ./install.sh`",
        error.PkexecUnavailable => "pkexec is not available; install polkit",
        else => "colour could not be applied",
    };
}

fn testEnviron(comptime vars: []const [*:0]const u8) std.process.Environ {
    const holder = struct {
        const arr: [vars.len:null]?[*:0]const u8 = blk: {
            var s: [vars.len:null]?[*:0]const u8 = undefined;
            for (&s, vars) |*dst, src| dst.* = src;
            break :blk s;
        };
    };
    return .{ .block = .{ .slice = &holder.arr } };
}

test "the helper refuses any caller it cannot attribute to a real user" {
    const gpa = std.testing.allocator;

    // No PKEXEC_UID means it was not started by pkexec at all.
    try std.testing.expectError(
        error.NotStartedByPkexec,
        callerStateFile(gpa, testEnviron(&.{"HOME=/root"})),
    );
    try std.testing.expectError(
        error.NotStartedByPkexec,
        callerStateFile(gpa, testEnviron(&.{"PKEXEC_UID=not-a-number"})),
    );
    // uid 0 would point the helper at root's own home.
    try std.testing.expectError(
        error.RefusingRootCaller,
        callerStateFile(gpa, testEnviron(&.{"PKEXEC_UID=0"})),
    );
}

test "the helper resolves a real uid to that user's state file" {
    const gpa = std.testing.allocator;
    var uid_buf: [16]u8 = undefined;
    const uid_text = try std.mem.printSentinel(&uid_buf, "PKEXEC_UID={d}", .{std.os.linux.getuid()}, 0);

    // Built at runtime, so it cannot go through the comptime helper above.
    const vars = [_:null]?[*:0]const u8{uid_text.ptr};
    const env: std.process.Environ = .{ .block = .{ .slice = &vars } };

    const resolved = try callerStateFile(gpa, env);
    defer gpa.free(resolved);
    try std.testing.expect(std.mem.startsWith(u8, resolved, "/"));
    try std.testing.expect(std.mem.endsWith(u8, resolved, "/.config/avell-leds/state.json"));
}

test "a pid is only trusted when that process is still one of ours" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Deliberately not asserting on helperRunning(): whether a helper happens
    // to be running is machine state, not behaviour under test.
    //
    // pid 1 always exists and is never avell-leds, so a pid file naming it
    // must not count as a running helper.
    try std.testing.expect(!pidIsHelper(io, 1));
    // Pids that cannot exist must report false rather than erroring.
    try std.testing.expect(!pidIsHelper(io, 0));
    try std.testing.expect(!pidIsHelper(io, 4294967295));
    // Our own process is a test binary, not the helper.
    try std.testing.expect(!pidIsHelper(io, @intCast(std.os.linux.getpid())));
}
