//! Brightness without any privilege.
//!
//! systemd-logind exposes `Session.SetBrightness(subsystem, name, value)` and
//! allows it for the active session on the seat that owns the device. The
//! uniwill LED carries udev's `seat` tag, so this works with no root, no
//! password, and no permission change — even while the sysfs attribute is
//! still root-owned 0644.
//!
//! It only covers the `brightness` attribute. logind has no equivalent for
//! `multi_intensity`, so colour goes through `privileged.zig` instead.
const std = @import("std");

const GDBusConnection = opaque {};
const GVariant = opaque {};
const GCancellable = opaque {};
const GError = extern struct {
    domain: u32,
    code: c_int,
    message: ?[*:0]u8,
};

extern fn g_bus_get_sync(bus_type: c_uint, cancellable: ?*GCancellable, err: ?*?*GError) ?*GDBusConnection;
extern fn g_dbus_connection_call_sync(
    conn: *GDBusConnection,
    bus_name: [*:0]const u8,
    object_path: [*:0]const u8,
    interface_name: [*:0]const u8,
    method_name: [*:0]const u8,
    parameters: ?*GVariant,
    reply_type: ?*anyopaque,
    flags: c_uint,
    timeout_msec: c_int,
    cancellable: ?*GCancellable,
    err: ?*?*GError,
) ?*GVariant;
extern fn g_variant_new_string(s: [*:0]const u8) *GVariant;
extern fn g_variant_new_uint32(v: u32) *GVariant;
extern fn g_variant_new_tuple(children: [*]const *GVariant, n_children: usize) *GVariant;
extern fn g_variant_unref(v: *GVariant) void;
extern fn g_error_free(e: *GError) void;
extern fn g_object_unref(o: *anyopaque) void;

const bus_type_system: c_uint = 1;
const call_flags_none: c_uint = 0;
const timeout_default: c_int = -1;

pub const Error = error{LogindUnavailable};

/// `/session/auto` resolves to the caller's own session, so no session id
/// bookkeeping is needed.
pub fn setBrightness(subsystem: [*:0]const u8, device: [*:0]const u8, value: u32) Error!void {
    var err: ?*GError = null;
    const conn = g_bus_get_sync(bus_type_system, null, &err) orelse {
        if (err) |e| g_error_free(e);
        return error.LogindUnavailable;
    };
    defer g_object_unref(@ptrCast(conn));

    // g_variant_new_tuple takes the children's floating references, and
    // call_sync takes the tuple's, so none of these need unreffing here.
    const children = [_]*GVariant{
        g_variant_new_string(subsystem),
        g_variant_new_string(device),
        g_variant_new_uint32(value),
    };
    const params = g_variant_new_tuple(&children, children.len);

    const reply = g_dbus_connection_call_sync(
        conn,
        "org.freedesktop.login1",
        "/org/freedesktop/login1/session/auto",
        "org.freedesktop.login1.Session",
        "SetBrightness",
        params,
        null,
        call_flags_none,
        timeout_default,
        null,
        &err,
    ) orelse {
        if (err) |e| {
            std.log.debug("logind SetBrightness failed: {s}", .{
                if (e.message) |m| std.mem.span(m) else "unknown",
            });
            g_error_free(e);
        }
        return error.LogindUnavailable;
    };
    g_variant_unref(reply);
}

/// The `leds` subsystem name for our keyboard device.
pub fn setKeyboardBrightness(device_name: [*:0]const u8, value: u32) Error!void {
    return setBrightness("leds", device_name, value);
}
