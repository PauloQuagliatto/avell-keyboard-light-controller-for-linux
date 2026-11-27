# avell-leds

Keyboard LED control for the Avell A52r on Linux. GTK4 GUI, CLI, and a daemon
for effects. One binary, Zig 0.17.1, no runtime dependencies beyond GTK4.

## Build

```sh
zig build -Doptimize=ReleaseSafe     # needs Zig 0.17.1
zig build test
cp zig-out/bin/avell-leds ~/.local/bin/
```

## Install

One command, once:

```sh
sudo ./install.sh
```

After that the GUI works on its own — no terminal, no password, across
reboots. To undo it all: `sudo ./install.sh uninstall`.

To confirm it worked:

```sh
./check.sh
```

That needs no root. It walks the driver, the helper, the polkit action,
brightness through logind, a real colour write, and the firmware rainbow,
printing PASS or FAIL for each with the fix for whatever failed. Every change
it makes — colour, brightness, and `state.json` — is restored before it exits.

### Why one privileged step is unavoidable

Kernel file permissions cannot be bypassed from inside the app, and the two
attributes differ:

| Attribute | Unprivileged path |
|---|---|
| `brightness` | **Yes.** logind's `Session.SetBrightness` allows it for the active session on the seat owning the device, and this LED carries udev's `seat` tag. No root, no password, no setup. |
| `multi_intensity`, `rainbow_animation` | **No.** sysfs does not support ACLs, logind covers only `brightness`, and there is no character device. |

So brightness needs nothing, and colour needs one privileged install.

### What install.sh does

1. Installs `/etc/modprobe.d/uniwill-a52r.conf` and
   `/etc/modules-load.d/uniwill-a52r.conf`, then loads the driver. The A52r is
   absent from `uniwill_laptop`'s DMI table, so the LED devices never appear
   without `force=1`.
2. Copies the binary to `/usr/lib/avell-leds/avell-leds`, root-owned.
3. Installs the polkit action `dev.avell.leds.helper`.

**It does not change any sysfs permissions.** The GUI never gets LED write
access. Instead it writes `state.json` and polkit starts a root helper that
applies it.

Re-run `sudo ./install.sh` after rebuilding, so the helper copy stays in sync.

### The privilege grant, stated plainly

The polkit action has `allow_active=yes`, meaning the active local session can
start `/usr/lib/avell-leds/avell-leds` as root without a password. That is what
removes the prompt and the need for a polkit agent.

Two things bound that grant:

- The helper is installed root-owned in a root-owned directory, so a non-root
  user cannot substitute other code at that path.
- polkit lets the caller choose argv, so the binary refuses every subcommand
  except `helper-daemon` when its euid is 0, and the helper takes **no path
  argument**. It derives the state file from `PKEXEC_UID`, which only pkexec
  can set, and refuses uid 0.

The net effect is comparable to granting the `video` group write access to the
three LED attributes, which is the alternative design in
`install/99-avell-leds.rules` (still shipped, see below).

If you would rather be asked for a password each time, change `allow_active`
to `auth_admin_keep` in `install/dev.avell.leds.policy` and re-run the
installer. That needs a polkit agent running in your session —
`hyprpolkitagent` on Hyprland — or the prompt cannot be shown at all.

### Alternative: the udev rule

`install/99-avell-leds.rules` is the other approach: it hands the three LED
attributes to the `video` group, so `avell-leds` writes them directly and no
root process is ever involved. Use it instead of the polkit route if you
prefer that trade.

```sh
sudo cp install/99-avell-leds.rules /etc/udev/rules.d/
sudo udevadm control --reload && sudo udevadm trigger
```

To remove it, note that deleting the file is not enough — the group and mode it
applied stay on the attributes until something resets them:

```sh
sudo rm -f /etc/udev/rules.d/99-avell-leds.rules
sudo udevadm control --reload
sudo chgrp root /sys/class/leds/uniwill:multicolor:kbd_backlight/{brightness,multi_intensity} \
                /sys/devices/platform/INOU0000:00/rainbow_animation
sudo chmod 644  /sys/class/leds/uniwill:multicolor:kbd_backlight/{brightness,multi_intensity} \
                /sys/devices/platform/INOU0000:00/rainbow_animation
```

### Optional: a user daemon instead of the helper

If you took the udev route, `install/avell-leds.service` runs the daemon as
your own user at login:

```sh
mkdir -p ~/.config/systemd/user
cp install/avell-leds.service ~/.config/systemd/user/
systemctl --user enable --now avell-leds.service
```

## Use

```sh
avell-leds                   # GUI
avell-leds daemon            # effects loop; the systemd unit runs this
avell-leds set cyan          # palette name or #rrggbb
avell-leds brightness 3      # 0-4
avell-leds effect fade       # static | fade | cycle | rainbow
avell-leds speed 20          # seconds per full fade or hue cycle
avell-leds status            # saved state
```

Palette names: `red orange amber yellow lime green spring cyan azure blue
indigo violet magenta pink warm white off`.

State lives in `~/.config/avell-leds/state.json` (`$XDG_CONFIG_HOME` is
honoured). The GUI and CLI write it; the daemon watches its mtime and reloads
on change. That one `stat` per tick replaces an IPC layer.

In the GUI, clicking a swatch applies and saves immediately. There is no Apply
button.

## Effects

| Effect | Where it runs | Speed control |
|---|---|---|
| Static | one write | n/a |
| Fade | software, in the daemon | yes, 1-60 s |
| Cycle | software, in the daemon | yes, 1-60 s |
| Firmware rainbow | the EC, via `rainbow_animation` | **no** |

Fade and Cycle need the daemon running. The GUI applies them at phase 0 so you
see the colour immediately, but nothing animates without the daemon.

The firmware rainbow overrides `multi_intensity` while it runs, so setting a
colour turns it off automatically.

## What the hardware cannot do

**No wave effect.** `multi_index` is `red green blue` — three channels for the
entire keyboard, one zone, one colour at a time. There is exactly one
`kbd_backlight` LED device, so the driver sees one zone too. A wave needs
per-key or multi-zone addressing and this firmware exposes none. Rather than
ship a "wave" that flashes the whole keyboard in sequence, it is left out.

**No per-key colours**, for the same reason.

**No rainbow speed.** The firmware attribute is on/off only.

**51 levels per channel.** `multi_max_intensity` is `50 50 50`, so 8-bit sRGB
is rescaled on write. The palette is spaced to stay distinguishable after that.

## How it talks to the hardware

The keyboard is not a USB device, so there is no HID protocol. The A52r is a
Uniwill/Tongfang barebone (ACPI `UNIW0001`) and all control goes through the
in-tree `uniwill_laptop` kernel module:

| sysfs path | Range | Meaning |
|---|---|---|
| `/sys/class/leds/uniwill:multicolor:kbd_backlight/brightness` | 0-4 | brightness |
| `.../kbd_backlight/multi_intensity` | 3 x 0-50 | colour, `red green blue` |
| `/sys/devices/platform/INOU0000:00/rainbow_animation` | 0/1 | firmware rainbow |

**No EC poking.** The kernel driver already talks to the EC safely. Writing raw
EC registers from userspace on this chassis would risk fan control, charging,
and power, for no gain.

Every colour write still goes WMI -> ACPI -> EC, and that EC also runs the fans
and charging. The daemon therefore caps its tick rate: `min_tick_ms = 100` in
`src/daemon.zig`, and animations get at most ~60 steps per period. If a single
write turns out to cost more than ~20 ms on your machine, raise that floor.

## Layout

| File | Role |
|---|---|
| `src/sysfs.zig` | LED discovery, brightness, colour rescaling, rainbow. The only module that touches the filesystem. |
| `src/effects.zig` | Pure `colorAt(effect, base, t, period)`, the palette, colour parsing. Unit-tested. |
| `src/state.zig` | `state.json` load/save/mtime. |
| `src/logind.zig` | Brightness over D-Bus, no privilege. |
| `src/privileged.zig` | The polkit helper: starting it, and the `PKEXEC_UID` trust boundary. |
| `src/daemon.zig` | Tick loop, mtime watch, `applyOnce`. |
| `src/gui.zig` | GTK4 window, built on hand-written `extern` declarations. |
| `src/main.zig` | Argument dispatch, plus the root-mode argv guard. |

Zig 0.17.1 removed `@cImport`, so GTK4 is reached through ~40 `extern fn`
declarations. That also skips the headers, which is convenient: `pkg-config
--cflags gtk4` emits `-mfpmath=sse`, which Zig rejects. Only the four `-l`
flags in `build.zig` are needed.

## Out of scope

Tray icon, global hotkeys, profiles, a custom colour-picker dialog, and
time-of-day scheduling.
