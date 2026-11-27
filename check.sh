#!/bin/sh
# Verifies an avell-leds install end to end. Needs no root.
#
#   ./check.sh
#
# Every colour or brightness change it makes is restored before it exits,
# including ~/.config/avell-leds/state.json.

set -u

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
binary=$here/zig-out/bin/avell-leds

LED=/sys/class/leds/uniwill:multicolor:kbd_backlight
RAINBOW=/sys/devices/platform/INOU0000:00/rainbow_animation
HELPER=/usr/lib/avell-leds/avell-leds
POLICY=/usr/share/polkit-1/actions/dev.avell.leds.policy
PIDFILE=/run/avell-leds.pid
STATE=${XDG_CONFIG_HOME:-$HOME/.config}/avell-leds/state.json

passed=0
failed=0
skipped=0

pass() { printf '  \033[32mPASS\033[0m  %s\n' "$1"; passed=$((passed + 1)); }
fail() { printf '  \033[31mFAIL\033[0m  %s\n' "$1"; failed=$((failed + 1)); }
skip() { printf '  \033[33mSKIP\033[0m  %s\n' "$1"; skipped=$((skipped + 1)); }
note() { printf '        %s\n' "$1"; }

# Restore whatever we touch, however we exit.
saved_state=
cleanup() {
    [ -n "$saved_state" ] && [ -f "$saved_state" ] && mv -f "$saved_state" "$STATE" 2>/dev/null
    if [ -n "${orig_colour:-}" ] && [ -x "$binary" ] && [ -w "$LED/multi_intensity" ] 2>/dev/null; then
        printf '%s' "$orig_colour" > "$LED/multi_intensity" 2>/dev/null
    fi
}
trap cleanup EXIT INT TERM

echo
echo "avell-leds install check"
echo

# ---------------------------------------------------------------- build
echo "Build"
if [ -x "$binary" ]; then
    pass "binary present at zig-out/bin/avell-leds"
    if [ -x /usr/bin/avell-leds ] &&
       cmp -s "$binary" /usr/bin/avell-leds; then
        pass "/usr/bin/avell-leds matches this build"
    elif [ -x /usr/bin/avell-leds ]; then
        fail "/usr/bin/avell-leds is a different build — re-run: sudo ./install.sh"
    else
        skip "/usr/bin/avell-leds not installed (app launcher and login service need it)"
    fi
else
    fail "binary missing — run: zig build -Doptimize=ReleaseSafe"
    echo; echo "Stopping: nothing else can be checked without it."; exit 1
fi

# --------------------------------------------------------------- driver
echo
echo "Driver"
if lsmod | grep -q '^uniwill_laptop'; then
    pass "uniwill_laptop is loaded"
else
    fail "uniwill_laptop is not loaded"
    note "the A52r is absent from its DMI table, so it needs force=1"
fi

if [ -d "$LED" ]; then
    pass "keyboard LED device exists"
    orig_colour=$(cat "$LED/multi_intensity" 2>/dev/null)
    orig_bright=$(cat "$LED/brightness" 2>/dev/null)
    note "colour now: $orig_colour   brightness now: $orig_bright/$(cat "$LED/max_brightness")"
else
    fail "no keyboard LED device under /sys/class/leds"
    note "run: sudo ./install.sh"
    echo
    echo "Stopping: the hardware is not reachable yet."
    exit 1
fi

if [ -r "$RAINBOW" ]; then
    pass "rainbow_animation attribute exists (currently $(cat "$RAINBOW"))"
else
    fail "rainbow_animation attribute missing"
fi

# ------------------------------------------------------------ privilege
echo
echo "Privilege setup"
if [ -f "$HELPER" ]; then
    owner=$(stat -c '%U:%G %a' "$HELPER")
    if [ "$(stat -c '%U' "$HELPER")" = root ] && [ "$(stat -c '%U' "$(dirname "$HELPER")")" = root ]; then
        pass "helper installed root-owned ($owner)"
    else
        fail "helper is NOT root-owned ($owner) — polkit would grant root to user-writable code"
    fi
else
    fail "helper missing at $HELPER"
    note "run: sudo ./install.sh"
fi

if [ -f "$POLICY" ]; then
    pass "polkit action installed"
    if command -v xmllint >/dev/null 2>&1 &&
       xmllint --noout --dtdvalid /usr/share/polkit-1/policyconfig-1.dtd "$POLICY" 2>/dev/null; then
        pass "polkit action validates against the polkit DTD"
    else
        skip "could not validate the policy XML (xmllint or DTD missing)"
    fi
    grep -q '<allow_active>yes</allow_active>' "$POLICY" &&
        note "allow_active=yes: no password, no polkit agent needed"
else
    fail "polkit action missing at $POLICY"
    note "run: sudo ./install.sh"
fi

# ---------------------------------------------- brightness, no privilege
echo
echo "Brightness (logind, needs no privilege)"
target=$([ "$orig_bright" = 2 ] && echo 3 || echo 2)
if "$binary" brightness "$target" >/dev/null 2>&1 || true; then
    sleep 0.5
    now=$(cat "$LED/brightness")
    if [ "$now" = "$target" ]; then
        pass "brightness changed $orig_bright -> $now through logind"
    else
        fail "asked for brightness $target, hardware reports $now"
        note "logind only allows this for the ACTIVE session on the owning seat"
    fi
    "$binary" brightness "$orig_bright" >/dev/null 2>&1
    sleep 0.3
else
    fail "could not run the brightness command"
fi

# ---------------------------------------------------- colour, privileged
echo
echo "Colour (polkit helper)"
[ -f "$STATE" ] && saved_state=$(mktemp) && cp "$STATE" "$saved_state"

out=$("$binary" set green 2>&1); rc=$?
sleep 1.5
now=$(cat "$LED/multi_intensity")
expected="0 $(cat "$LED/multi_max_intensity" | cut -d' ' -f2) 0"

if [ "$now" = "$expected" ]; then
    pass "colour applied: multi_intensity is now '$now'"
    [ "$rc" -eq 0 ] || note "the command returned $rc but the hardware did change"
else
    fail "asked for green, hardware reports '$now' (expected '$expected')"
    [ -n "$out" ] && note "$out"
fi

if [ -f "$PIDFILE" ]; then
    pid=$(cat "$PIDFILE")
    if [ -d "/proc/$pid" ]; then
        pass "privileged helper running as $(stat -c %U "/proc/$pid") (pid $pid)"
    else
        fail "stale pid file: $PIDFILE names pid $pid, which is gone"
    fi
elif [ -w "$LED/multi_intensity" ]; then
    skip "no helper needed — the udev rule grants direct write access"
else
    fail "no helper running and no direct write access"
fi

# --------------------------------------------------- login persistence
echo
echo "Colour after a reboot"
unit_dir=${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user
if [ -f "$unit_dir/avell-leds.service" ]; then
    pass "login service installed"
    if [ -L "$unit_dir/graphical-session.target.wants/avell-leds.service" ]; then
        pass "login service enabled — colour comes back at next login"
    else
        fail "login service present but not enabled"
        note "run: systemctl --user enable avell-leds.service"
    fi
else
    fail "no login service — your colour will not come back after a reboot"
    note "run: sudo ./install.sh"
fi
if systemctl is-enabled --quiet "systemd-backlight@leds:uniwill:multicolor:kbd_backlight.service" 2>/dev/null ||
   [ -n "$(systemctl list-units --all --no-legend 'systemd-backlight@leds*' 2>/dev/null)" ]; then
    note "brightness is restored separately by systemd-backlight"
fi

# ------------------------------------------------------------- rainbow
echo
echo "Firmware rainbow"
"$binary" effect rainbow >/dev/null 2>&1
sleep 1.5
if [ "$(cat "$RAINBOW")" = 1 ]; then
    pass "rainbow_animation turned on"
else
    fail "rainbow_animation is still $(cat "$RAINBOW")"
fi
"$binary" effect static >/dev/null 2>&1
sleep 1.0
if [ "$(cat "$RAINBOW")" = 0 ]; then
    pass "rainbow_animation turned back off"
else
    fail "rainbow_animation stuck at $(cat "$RAINBOW")"
fi

# --------------------------------------------------------------- result
echo
printf 'Result: %d passed' "$passed"
[ "$failed" -gt 0 ] && printf ', %d FAILED' "$failed"
[ "$skipped" -gt 0 ] && printf ', %d skipped' "$skipped"
echo
echo
if [ "$failed" -eq 0 ]; then
    echo "Working. Open the GUI and click a swatch:"
    echo "    $binary"
else
    echo "Something is not set up. The notes above say which step."
fi
exit "$failed"
