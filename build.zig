const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    // Hand-written externs in src/gui.zig, so no include paths and no
    // pkg-config (`pkg-config --cflags gtk4` emits -mfpmath=sse, which Zig
    // rejects). Only the libraries themselves are needed.
    for ([_][]const u8{ "gtk-4", "glib-2.0", "gobject-2.0", "gio-2.0" }) |lib|
        mod.linkSystemLibrary(lib, .{});

    const exe = b.addExecutable(.{ .name = "avell-leds", .root_module = mod });
    b.installArtifact(exe);

    // No argument passthrough: 0.17.1 dropped `b.args`. For the subcommands,
    // run ./zig-out/bin/avell-leds directly.
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    b.step("run", "Build and open the GUI").dependOn(&run_cmd.step);

    const tests = b.addTest(.{ .root_module = mod });
    b.step("test", "Run tests").dependOn(&b.addRunArtifact(tests).step);
}
