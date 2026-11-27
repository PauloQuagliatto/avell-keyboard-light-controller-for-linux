#!/bin/sh
# One-time privileged setup for avell-leds. Run once:
#
#   sudo ./install.sh
#
# After this the GUI works with no terminal and no password, across reboots.
# Nothing here loosens the permissions on the LED sysfs attributes; the writes
# happen in a root helper that polkit starts on demand.
#
# To undo everything: sudo ./install.sh uninstall

set -eu

HELPER_DIR=/usr/lib/avell-leds
HELPER=$HELPER_DIR/avell-leds
BIN=/usr/bin/avell-leds
POLICY=/usr/share/polkit-1/actions/dev.avell.leds.policy
DESKTOP=/usr/share/applications/avell-leds.desktop
MODPROBE=/etc/modprobe.d/uniwill-a52r.conf
MODLOAD=/etc/modules-load.d/uniwill-a52r.conf
PIDFILE=/run/avell-leds.pid

# The login service belongs to the user who invoked sudo, not to root.
target_user=${SUDO_USER:-}
if [ -n "$target_user" ]; then
    target_home=$(getent passwd "$target_user" | cut -d: -f6)
    unit_dir=$target_home/.config/systemd/user
    unit=$unit_dir/avell-leds.service
    wants=$unit_dir/graphical-session.target.wants
fi

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

if [ "$(id -u)" -ne 0 ]; then
    echo "install.sh needs root. Run: sudo $0" >&2
    exit 1
fi

if [ "${1:-install}" = "uninstall" ]; then
    if [ -f "$PIDFILE" ]; then
        kill "$(cat "$PIDFILE")" 2>/dev/null || true
        rm -f "$PIDFILE"
    fi
    rm -f "$HELPER" "$BIN" "$POLICY" "$DESKTOP" "$MODPROBE" "$MODLOAD"
    rmdir "$HELPER_DIR" 2>/dev/null || true
    if [ -n "$target_user" ]; then
        rm -f "$unit" "$wants/avell-leds.service"
        rmdir "$wants" 2>/dev/null || true
    fi
    echo "Removed the helper, the binary, the polkit action, the desktop entry,"
    echo "the login service, and the modprobe files."
    echo "The driver stays loaded until you reboot or run: modprobe -r uniwill_laptop"
    exit 0
fi

binary=$here/zig-out/bin/avell-leds
if [ ! -x "$binary" ]; then
    echo "Build it first: zig build -Doptimize=ReleaseSafe" >&2
    exit 1
fi

# 1. The driver. The A52r is absent from uniwill_laptop's DMI table, so the
#    LED devices do not appear without force=1.
install -m 0644 "$here/install/uniwill-a52r.conf" "$MODPROBE"
install -m 0644 "$here/install/modules-load-uniwill-a52r.conf" "$MODLOAD"
modprobe -r uniwill_laptop 2>/dev/null || true
modprobe uniwill_laptop force=1

# 2. The privileged helper, root-owned. The polkit action names this exact
#    path, so it must not be writable by a non-root user: anything placed here
#    can be run as root by the active session without a password.
install -d -o root -g root -m 0755 "$HELPER_DIR"
install -o root -g root -m 0755 "$binary" "$HELPER"

# 3. The polkit action that lets the GUI start the helper.
install -o root -g root -m 0644 "$here/install/dev.avell.leds.policy" "$POLICY"

# 4. The user-facing copy and a launcher entry, so the GUI can be started from
#    the app menu rather than a terminal. This path is NOT the privileged one:
#    polkit only grants root to $HELPER.
install -o root -g root -m 0755 "$binary" "$BIN"
install -o root -g root -m 0644 "$here/install/avell-leds.desktop" "$DESKTOP"

# 5. Bring the saved colour back at login. Enabled by hand rather than with
#    `systemctl --user enable`, which would need the user's session bus from a
#    root shell.
if [ -n "$target_user" ]; then
    install -d -o "$target_user" -g "$target_user" -m 0755 "$unit_dir" "$wants"
    install -o "$target_user" -g "$target_user" -m 0644 \
        "$here/install/avell-leds.service" "$unit"
    ln -sf ../avell-leds.service "$wants/avell-leds.service"
    chown -h "$target_user:$target_user" "$wants/avell-leds.service"
    echo "Enabled the login service for $target_user."
else
    echo "No SUDO_USER set, so the login service was skipped." >&2
    echo "Install it by hand from install/avell-leds.service if you want it." >&2
fi

echo
echo "Done. Colour, brightness and effects all work from the GUI:"
echo "    avell-leds          (also in your app launcher as \"Avell LEDs\")"
echo
echo "Verify with:  ./check.sh"
echo "Re-run this script after rebuilding, so the installed copies stay in sync."
