//! GTK4 window, built on hand-written externs. Zig 0.17.1 removed `@cImport`,
//! and skipping the headers also skips pkg-config's `-mfpmath=sse`, which Zig
//! rejects. Only the four `-l` flags in build.zig are needed.
const std = @import("std");
const Io = std.Io;
const daemon = @import("daemon.zig");
const effects = @import("effects.zig");
const privileged = @import("privileged.zig");
const state = @import("state.zig");
const sysfs = @import("sysfs.zig");

const GtkApplication = opaque {};
const GtkWidget = opaque {};
const GtkCssProvider = opaque {};
const GdkDisplay = opaque {};

extern fn gtk_application_new(app_id: ?[*:0]const u8, flags: c_uint) ?*GtkApplication;
extern fn gtk_application_window_new(app: *GtkApplication) *GtkWidget;
extern fn gtk_window_set_title(win: *GtkWidget, title: [*:0]const u8) void;
extern fn gtk_window_set_default_size(win: *GtkWidget, w: c_int, h: c_int) void;
extern fn gtk_window_set_child(win: *GtkWidget, child: ?*GtkWidget) void;
extern fn gtk_window_present(win: *GtkWidget) void;
extern fn gtk_box_new(orientation: c_uint, spacing: c_int) *GtkWidget;
extern fn gtk_box_append(box: *GtkWidget, child: *GtkWidget) void;
extern fn gtk_grid_new() *GtkWidget;
extern fn gtk_grid_attach(grid: *GtkWidget, child: *GtkWidget, col: c_int, row: c_int, w: c_int, h: c_int) void;
extern fn gtk_grid_set_row_spacing(grid: *GtkWidget, spacing: c_uint) void;
extern fn gtk_grid_set_column_spacing(grid: *GtkWidget, spacing: c_uint) void;
extern fn gtk_button_new() *GtkWidget;
extern fn gtk_button_new_with_label(label: [*:0]const u8) *GtkWidget;
extern fn gtk_label_new(text: ?[*:0]const u8) *GtkWidget;
extern fn gtk_label_set_xalign(label: *GtkWidget, x: f32) void;
extern fn gtk_label_set_text(label: *GtkWidget, text: [*:0]const u8) void;
extern fn gtk_label_set_wrap(label: *GtkWidget, wrap: c_int) void;
extern fn gtk_widget_set_name(w: *GtkWidget, name: [*:0]const u8) void;
extern fn gtk_widget_add_css_class(w: *GtkWidget, class: [*:0]const u8) void;
extern fn gtk_widget_remove_css_class(w: *GtkWidget, class: [*:0]const u8) void;
extern fn gtk_widget_set_size_request(w: *GtkWidget, width: c_int, height: c_int) void;
extern fn gtk_widget_set_tooltip_text(w: *GtkWidget, text: [*:0]const u8) void;
extern fn gtk_widget_set_margin_top(w: *GtkWidget, m: c_int) void;
extern fn gtk_widget_set_margin_bottom(w: *GtkWidget, m: c_int) void;
extern fn gtk_widget_set_margin_start(w: *GtkWidget, m: c_int) void;
extern fn gtk_widget_set_margin_end(w: *GtkWidget, m: c_int) void;
extern fn gtk_scale_new_with_range(orientation: c_uint, min: f64, max: f64, step: f64) *GtkWidget;
extern fn gtk_scale_set_draw_value(scale: *GtkWidget, draw: c_int) void;
extern fn gtk_range_set_value(range: *GtkWidget, value: f64) void;
extern fn gtk_range_get_value(range: *GtkWidget) f64;
extern fn gtk_drop_down_new_from_strings(strings: [*:null]const ?[*:0]const u8) *GtkWidget;
extern fn gtk_drop_down_set_selected(dd: *GtkWidget, position: c_uint) void;
extern fn gtk_drop_down_get_selected(dd: *GtkWidget) c_uint;
extern fn gtk_css_provider_new() *GtkCssProvider;
extern fn gtk_css_provider_load_from_string(p: *GtkCssProvider, css: [*:0]const u8) void;
extern fn gtk_style_context_add_provider_for_display(d: *GdkDisplay, p: *GtkCssProvider, priority: c_uint) void;
extern fn gdk_display_get_default() ?*GdkDisplay;
extern fn g_application_run(app: *anyopaque, argc: c_int, argv: ?[*]?[*:0]u8) c_int;
extern fn g_signal_connect_data(
    instance: *anyopaque,
    signal: [*:0]const u8,
    handler: *const anyopaque,
    data: ?*anyopaque,
    destroy: ?*const anyopaque,
    flags: c_uint,
) c_ulong;
extern fn g_object_unref(o: *anyopaque) void;

const orientation_horizontal: c_uint = 0;
const orientation_vertical: c_uint = 1;
const css_priority_application: c_uint = 600;

const swatch_columns = 6;
const swatch_size = 40;

const Ctx = struct {
    io: Io,
    gpa: std.mem.Allocator,
    led: sysfs.Led,
    path: []const u8,
    current: state.State,
    effect_dropdown: ?*GtkWidget = null,
    status_label: ?*GtkWidget = null,
    status_buf: [256]u8 = undefined,
};

/// One window per process, so the signal handlers read it directly rather than
/// threading a context pointer through every `g_signal_connect_data` call.
var ctx: Ctx = undefined;

pub fn run(io: Io, gpa: std.mem.Allocator, led: sysfs.Led, file_path: []const u8, current: state.State) !void {
    ctx = .{ .io = io, .gpa = gpa, .led = led, .path = file_path, .current = current };

    const app = gtk_application_new("dev.avell.leds", 0) orelse return error.GtkInitFailed;
    defer g_object_unref(@ptrCast(app));
    _ = g_signal_connect_data(@ptrCast(app), "activate", @ptrCast(&onActivate), null, null, 0);
    const status = g_application_run(@ptrCast(app), 0, null);
    if (status != 0) return error.GtkRunFailed;
}

fn onActivate(app: *GtkApplication, _: ?*anyopaque) callconv(.c) void {
    installCss();

    const root = gtk_box_new(orientation_vertical, 10);
    for ([_]*const fn (*GtkWidget, c_int) callconv(.c) void{
        gtk_widget_set_margin_top,
        gtk_widget_set_margin_bottom,
        gtk_widget_set_margin_start,
        gtk_widget_set_margin_end,
    }) |set| set(root, 14);

    gtk_box_append(root, heading("Colour"));
    gtk_box_append(root, buildPalette());
    gtk_box_append(root, heading("Brightness"));
    gtk_box_append(root, buildBrightness());
    gtk_box_append(root, heading("Effect"));
    gtk_box_append(root, buildEffect());
    gtk_box_append(root, heading("Cycle duration (seconds)"));
    gtk_box_append(root, buildSpeed());
    gtk_box_append(root, buildStatus());

    const win = gtk_application_window_new(app);
    gtk_window_set_title(win, "Avell LEDs");
    gtk_window_set_default_size(win, 420, 420);
    gtk_window_set_child(win, root);
    gtk_window_present(win);
}

fn heading(text: [*:0]const u8) *GtkWidget {
    const label = gtk_label_new(text);
    gtk_label_set_xalign(label, 0);
    gtk_widget_add_css_class(label, "dim-label");
    return label;
}

fn buildPalette() *GtkWidget {
    const grid = gtk_grid_new();
    gtk_grid_set_row_spacing(grid, 6);
    gtk_grid_set_column_spacing(grid, 6);
    for (0..effects.palette.len) |i| {
        const btn = gtk_button_new();
        gtk_widget_set_size_request(btn, swatch_size, swatch_size);
        gtk_widget_set_name(btn, swatch_ids[i].ptr);
        gtk_widget_set_tooltip_text(btn, swatch_labels[i].ptr);
        // The index travels as the user-data pointer; no allocation to free.
        _ = g_signal_connect_data(@ptrCast(btn), "clicked", @ptrCast(&onSwatch), @ptrFromInt(i + 1), null, 0);
        gtk_grid_attach(grid, btn, @intCast(i % swatch_columns), @intCast(i / swatch_columns), 1, 1);
    }
    return grid;
}

fn buildBrightness() *GtkWidget {
    const box = gtk_box_new(orientation_horizontal, 6);
    var level: u8 = 0;
    while (level <= 4) : (level += 1) {
        const labels = [_][*:0]const u8{ "Off", "1", "2", "3", "4" };
        const btn = gtk_button_new_with_label(labels[level]);
        _ = g_signal_connect_data(@ptrCast(btn), "clicked", @ptrCast(&onBrightness), @ptrFromInt(@as(usize, level) + 1), null, 0);
        gtk_box_append(box, btn);
    }
    return box;
}

fn buildEffect() *GtkWidget {
    const names = [_:null]?[*:0]const u8{ "Static", "Fade", "Cycle", "Firmware rainbow" };
    const dd = gtk_drop_down_new_from_strings(&names);
    gtk_drop_down_set_selected(dd, @backingInt(ctx.current.effect));
    _ = g_signal_connect_data(@ptrCast(dd), "notify::selected", @ptrCast(&onEffect), null, null, 0);
    ctx.effect_dropdown = dd;
    return dd;
}

fn buildSpeed() *GtkWidget {
    const scale = gtk_scale_new_with_range(orientation_horizontal, 1, 60, 1);
    gtk_scale_set_draw_value(scale, 1);
    gtk_range_set_value(scale, @floatFromInt(ctx.current.period_s));
    gtk_widget_set_tooltip_text(scale, "Length of one full Fade or Cycle. The firmware rainbow has no speed control.");
    _ = g_signal_connect_data(@ptrCast(scale), "value-changed", @ptrCast(&onSpeed), null, null, 0);
    return scale;
}

fn onSwatch(_: *GtkWidget, data: ?*anyopaque) callconv(.c) void {
    const index = @intFromPtr(data) - 1;
    if (index >= effects.palette.len) return;
    ctx.current.setRgb(effects.palette[index].rgb);
    // A colour pick is meaningless while the firmware animation runs.
    if (ctx.current.effect == .rainbow) {
        ctx.current.effect = .static;
        if (ctx.effect_dropdown) |dd| gtk_drop_down_set_selected(dd, @backingInt(effects.Effect.static));
    }
    commit();
}

fn onBrightness(_: *GtkWidget, data: ?*anyopaque) callconv(.c) void {
    ctx.current.brightness = @intCast(@intFromPtr(data) - 1);
    commit();
}

fn onEffect(dd: *GtkWidget, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    const selected = gtk_drop_down_get_selected(dd);
    if (selected >= @typeInfo(effects.Effect).@"enum".field_names.len) return;
    ctx.current.effect = @fromBackingInt(@intCast(selected));
    commit();
}

fn onSpeed(range: *GtkWidget, _: ?*anyopaque) callconv(.c) void {
    const value = gtk_range_get_value(range);
    ctx.current.period_s = @intFromFloat(std.math.clamp(value, 1, 60));
    commit();
}

fn buildStatus() *GtkWidget {
    const label = gtk_label_new("");
    gtk_label_set_xalign(label, 0);
    gtk_label_set_wrap(label, 1);
    gtk_widget_set_margin_top(label, 4);
    ctx.status_label = label;
    // Report the real situation before the first click, so a missing setup is
    // visible immediately rather than after a button appears to do nothing.
    apply();
    return label;
}

/// `ok = false` styles the line as a warning and mirrors it to stderr. A dim
/// label at the bottom of the window is too easy to miss when the thing it is
/// reporting is the reason nothing happens.
fn setStatus(ok: bool, comptime fmt: []const u8, args: anytype) void {
    const label = ctx.status_label orelse return;
    const text = std.mem.printSentinel(&ctx.status_buf, fmt, args, 0) catch return;
    gtk_label_set_text(label, text.ptr);

    if (ok) {
        gtk_widget_remove_css_class(label, "warning");
        gtk_widget_add_css_class(label, "dim-label");
    } else {
        gtk_widget_remove_css_class(label, "dim-label");
        gtk_widget_add_css_class(label, "warning");
        std.log.warn("{s}", .{text});
    }
}

/// Saves first, because the state file is how the privileged helper and any
/// running daemon learn about the change. Then tries to apply directly for
/// instant feedback, and falls back to asking polkit to start the helper.
fn commit() void {
    state.save(ctx.io, ctx.gpa, ctx.path, ctx.current) catch |err| {
        setStatus(false, "Could not save {s}: {s}", .{ ctx.path, @errorName(err) });
        return;
    };
    apply();
}

fn apply() void {
    var applied = daemon.applyOnce(ctx.io, ctx.led, ctx.current);
    if (applied.allOk()) {
        setStatus(true, "Applied.", .{});
        return;
    }

    if (applied.needsPrivilege()) {
        if (privileged.helperRunning(ctx.io)) {
            setStatus(true, "Applied by the background helper.", .{});
            return;
        }
        privileged.ensureHelper(ctx.io, ctx.gpa) catch |err| {
            // Brightness goes through logind, so it works even here. Say so,
            // otherwise the window looks entirely broken.
            if (applied.brightness == null)
                setStatus(false, "Colour not applied \u{2014} brightness works, colour needs setup. {s}", .{privileged.hint(err)})
            else
                setStatus(false, "Not applied. {s}", .{privileged.hint(err)});
            return;
        };
        setStatus(true, "Applied by the background helper.", .{});
        return;
    }

    for ([_]?anyerror{ applied.color, applied.rainbow, applied.brightness }) |maybe| {
        if (maybe) |err| {
            setStatus(false, "LED write failed: {s}", .{@errorName(err)});
            return;
        }
    }
}

fn installCss() void {
    var buf: [effects.palette.len * 96 + 1]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    for (effects.palette, 0..) |entry, i| {
        w.print(
            "#{s} {{ background-image: none; background-color: #{x:0>2}{x:0>2}{x:0>2}; box-shadow: none; border-radius: 6px; }}\n",
            .{ swatch_ids[i], entry.rgb.r, entry.rgb.g, entry.rgb.b },
        ) catch return;
    }
    w.writeByte(0) catch return;
    const css: [*:0]const u8 = @ptrCast(buf[0 .. w.end - 1 :0].ptr);

    const display = gdk_display_get_default() orelse return;
    const provider = gtk_css_provider_new();
    gtk_css_provider_load_from_string(provider, css);
    gtk_style_context_add_provider_for_display(display, provider, css_priority_application);
}

/// CSS ids and tooltips, one per palette entry, built at comptime so the
/// widgets can point straight at them.
const swatch_ids = blk: {
    var ids: [effects.palette.len][:0]const u8 = undefined;
    for (&ids, 0..) |*id, i| id.* = std.fmt.comptimePrint("swatch{d}", .{i});
    break :blk ids;
};

const swatch_labels = blk: {
    var labels: [effects.palette.len][:0]const u8 = undefined;
    for (&labels, 0..) |*l, i| l.* = std.fmt.comptimePrint("{s}", .{effects.palette[i].name});
    break :blk labels;
};

test "every swatch has a unique css id and a label" {
    try std.testing.expectEqualStrings("swatch0", swatch_ids[0]);
    try std.testing.expectEqualStrings("red", swatch_labels[0]);
    for (swatch_ids, 0..) |a, i| {
        for (swatch_ids[i + 1 ..]) |b| try std.testing.expect(!std.mem.eql(u8, a, b));
    }
}
