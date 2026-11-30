# t3-watchdog

A small watchdog for the T3 Code desktop app on Linux. Every 30 seconds it checks whether T3 Code is healthy. If T3 Code crashed, it starts it again.

It's a bash script plus a systemd user timer. There's no daemon to babysit and nothing runs as root.

## Why

The T3 Code AppImage sometimes dies on Linux like this:

1. The AppImage runtime keeps the app mounted at `/tmp/.mount_T3-*`. T3 Code moves its main process into its own systemd scope (`app-com.t3tools.T3Code-<pid>.scope`), but the runtime stays in the launcher's scope.
2. When the launcher's scope ends, the mount disappears.
3. The backend process (`apps/server/dist/bin.mjs`) then dies with **SIGBUS** on its next read from the mount. Usually the whole app exits a few seconds later.
4. Sometimes the window stays open with no backend and no mount. The app looks alive but does nothing.

The watchdog notices both cases and brings T3 Code back.

## What it does

Each check sorts T3 Code into one of these states:

| State | What the watchdog sees | What it does |
|---|---|---|
| **healthy** | main process + AppImage mount + backend all present | nothing |
| **degraded** | backend missing for less than 90 s | waits, since T3 restarts its own backend |
| **broken** | main window alive, but the mount is gone or the backend has been missing ≥ 90 s | stops the leftover T3 processes and relaunches |
| **crashed** | nothing running, **and** a `t3code` core dump or oom-kill appeared within 3 min of the last healthy check | relaunches |
| **quit** | nothing running, no crash evidence | nothing. You closed it on purpose. |

Safety rails:

- **Crash-loop guard:** at most 3 relaunches in 15 minutes. After that it stops and sends you a desktop notification.
- **Quits are left alone:** a normal quit leaves no core dump, so the watchdog won't fight you.
- **No session, no launch:** if there's no Wayland session, it won't launch anything.
- **Notifications:** every relaunch sends a desktop notification (`notify-send`).

## Requirements

- Linux with **systemd** (user instance) and **systemd-coredump** (`coredumpctl`). Crash detection depends on core dumps.
- A **Wayland** session that activates `graphical-session.target`. Hyprland via uwsm (Omarchy), GNOME and KDE all do.
- T3 Code installed as an AppImage, by default at `~/.local/share/t3code/T3-Code.AppImage`. This is where T3 Code puts itself.
- Optional: `notify-send` (libnotify) for notifications.

## Install

```bash
git clone https://github.com/swapnadeepmohapatra/t3-watchdog.git
cd t3-watchdog
./install.sh
```

This copies:

- `bin/t3-watchdog` → `~/.local/bin/t3-watchdog`
- `systemd/t3-watchdog.{service,timer}` → `~/.config/systemd/user/`

Then it enables the timer and starts it. The timer is tied to `graphical-session.target`, so it starts at every graphical login and stops at logout.

To check it's running:

```bash
systemctl --user list-timers t3-watchdog.timer
t3-watchdog status
```

## Usage

```bash
t3-watchdog status    # what it currently sees: main pid, backend pid, mount, state
t3-watchdog pause     # stop auto-relaunching (e.g. while you deliberately keep T3 closed)
t3-watchdog resume    # turn it back on
t3-watchdog check     # run one check by hand (the timer does this every 30 s)
```

To see what it decided and when:

```bash
journalctl --user -u t3-watchdog -f
```

The log has one line per state change. While T3 is healthy it stays quiet.

To dry-run a check (it logs what it *would* do, but kills and launches nothing):

```bash
T3_WATCHDOG_DRY_RUN=1 t3-watchdog check
```

## Configuration

| What | How |
|---|---|
| AppImage path | set `T3_APPIMAGE=/path/to/T3-Code.AppImage` (e.g. via `systemctl --user edit t3-watchdog.service` → `Environment=T3_APPIMAGE=...`) |
| Check interval | `systemctl --user edit t3-watchdog.timer` → change `OnUnitActiveSec=` |
| Grace periods, crash-loop limits | constants at the top of `bin/t3-watchdog` (`EVIDENCE_WINDOW`, `BACKEND_GRACE`, `MAX_RELAUNCHES`, `RELAUNCH_WINDOW`) |

State lives in `~/.local/state/t3-watchdog/`.

## How a relaunch works

T3 Code is started in its own transient scope under `app-graphical.slice`:

```bash
systemd-run --user --scope --slice=app-graphical.slice --unit=app-t3code-watchdog-<ts> -- T3-Code.AppImage
```

So it doesn't depend on the watchdog's own short-lived service. The watchdog waits up to 20 s to confirm the new main process is up, then notifies you.

When it has to clean up a broken instance, it stops T3's `app-com.t3tools.T3Code-<pid>.scope`. That takes out the backend, cloudflared and the resource monitor too. Then it kills any remaining process still running from the old `/tmp/.mount_T3-*` path. Agent sessions T3 spawned in their own scopes are not touched. They exit by themselves when their parent goes away.

## Troubleshooting

**It didn't relaunch after a crash.**
Run `coredumpctl list t3code` and check for a core dump at the crash time. Without one, the watchdog treats the exit as a normal quit. Also check `journalctl --user -u t3-watchdog` for "gave up" (crash-loop guard) or "paused".

**It keeps relaunching T3 after I close it.**
It shouldn't, because a clean quit leaves no core dump. If it does, run `t3-watchdog pause` and open an issue with the `journalctl --user -u t3-watchdog` output.

**No graphical-session.target.**
If your session doesn't activate it (some bare compositor setups), point the timer at `default.target` instead. Make sure `WAYLAND_DISPLAY` is imported into the systemd user environment (`systemctl --user import-environment WAYLAND_DISPLAY`):

```bash
systemctl --user edit --full t3-watchdog.timer   # change WantedBy= and PartOf= to default.target
systemctl --user reenable t3-watchdog.timer
```

**Testing it from inside T3 Code.**
Don't trigger a real kill or relaunch from a terminal or agent running inside T3. Cleaning up a broken instance kills that session too. Use `T3_WATCHDOG_DRY_RUN=1`.

## Uninstall

```bash
./uninstall.sh
```

This stops the timer and removes the script, the units and the state. T3 Code itself is not touched.
