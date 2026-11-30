# 🐕 t3-watchdog

**Your T3 Code crashed again? It's already back.**

`t3-watchdog` keeps the [T3 Code](https://github.com/pingdotgg/t3code) desktop app alive on Linux. Every 30 seconds it checks on T3. If T3 crashed, it brings it back and sends you a notification. If you closed T3 yourself, it leaves it closed.

It's one bash script and a systemd user timer. It has no daemon, needs no root and keeps no runtime state, and it uninstalls in one command.

```console
$ t3-watchdog status
main:    476800 (app-com.t3tools.T3Code-476800.scope)
backend: 477022
mount:   /tmp/.mount_T3-CodjiLnPl (ok)
paused:  no
state:   healthy (last healthy: 2026-11-30 16:41:07)
```

---

## ⚡ Install (30 seconds)

```bash
git clone https://github.com/swapnadeepmohapatra/t3-watchdog.git
cd t3-watchdog
./install.sh
```

That's it. It now runs whenever you're logged in to your desktop. To check:

```bash
t3-watchdog status
```

**You need:** Linux with systemd, `systemd-coredump` (the default on Arch, Fedora and Ubuntu), a graphical session, and T3 Code installed as an AppImage at `~/.local/share/t3code/T3-Code.AppImage`, which is where T3 puts itself.

---

## 🎮 Everyday use

| You want to… | Run |
|---|---|
| See what it sees right now | `t3-watchdog status` |
| Keep T3 closed for a while, no resurrections | `t3-watchdog pause` |
| Turn it back on | `t3-watchdog resume` |
| Watch what it decides, live | `journalctl --user -u t3-watchdog -f` |
| Ask "what would you do right now?" without doing it | `T3_WATCHDOG_DRY_RUN=1 t3-watchdog check` |
| Remove it completely | `./uninstall.sh` |

It logs only when something changes, so a healthy T3 means a quiet log.

---

## 🧠 How it decides

Every 30 seconds it sorts T3 into one of five states:

```mermaid
stateDiagram-v2
    direction LR
    [*] --> healthy: T3 running
    healthy --> degraded: backend missing
    degraded --> healthy: T3 restarted its backend
    degraded --> broken: still missing after 90 s
    healthy --> broken: AppImage mount vanished
    broken --> relaunched: stop leftovers, start T3
    healthy --> crashed: gone + core dump or OOM kill
    crashed --> relaunched: start T3
    healthy --> quit: gone, no crash evidence (3 min)
    relaunched --> healthy
    quit --> [*]: stays closed
```

| State | What it sees | What it does |
|---|---|---|
| 🟢 **healthy** | Window process, backend and AppImage mount are all there | Nothing |
| 🟡 **degraded** | Backend has been missing for less than 90 s | Waits, because T3 restarts its own backend |
| 🔴 **broken** | Window is still open, but the mount is gone or the backend has stayed dead | Stops the leftovers, relaunches |
| 💥 **crashed** | Nothing running, and *this* T3 instance left a core dump or was OOM-killed | Relaunches |
| 👋 **quit** | Nothing running and no crash evidence | Nothing. You closed it, and that's respected. |

**How it tells a crash from a quit:** a crash leaves a core dump in `coredumpctl`, tagged with the exact systemd scope of the T3 instance that died. A normal quit leaves no core dump. Core dumps from other programs, from the `t3` CLI or from an older T3 instance don't count.

---

## 🛡️ Safety rails

This tool can kill processes, so it's deliberately paranoid about it.

- **It only touches T3's own processes.** `pgrep` gives a first list, then every PID is re-checked with a *literal* string comparison against T3's mount directory before it gets a signal. A bad pattern still can't widen what gets killed, and the tests check exactly that.
- **It only looks at your processes.** Every process lookup is limited to your user (`-u $UID`), so other users' processes are invisible to it.
- **It refuses to clean up if anything looks off.** If the mount path doesn't look exactly like a T3 AppImage mount, it does nothing.
- **Crash-loop guard:** at most 3 relaunches in 15 minutes. After that it stops trying and tells you.
- **No stale surprises:** a crash older than 3 minutes (say, from before a logout) never triggers a relaunch at your next login.
- **It never relaunches into a dying session**, so nothing comes back while you're logging out.
- **Its state file is data, not code.** The file is parsed field by field and never executed, so a tampered file can't run commands. Numbers from the environment are checked the same way.
- **It can't wedge.** A check that hangs is killed after 120 s, and only one check runs at a time (`flock`).

---

## 🔬 Why T3 crashes (the backstory)

T3 Code ships as an **AppImage**. While it runs, the AppImage "mounts" itself at `/tmp/.mount_T3-XXXXXX`, and all of T3's code is read from there.

```
Hyprland launcher scope            T3's own scope (app-com.t3tools.T3Code-<pid>.scope)
┌──────────────────────────┐       ┌───────────────────────────────────────────┐
│ AppImage runtime (FUSE)  │──────▶│ T3 main window → backend (bin.mjs) → agents │
│ keeps /tmp/.mount_T3-* up│ mount │ reads its code from the mount               │
└──────────────────────────┘       └───────────────────────────────────────────┘
```

T3 moves itself into its own systemd scope, but the process that keeps the mount alive stays behind in the launcher's scope. When that scope goes away, the mount goes with it. The backend's next read from the mount fails, and it dies with **SIGBUS**. Usually the whole app follows a few seconds later. Sometimes the window stays open with nothing behind it.

The watchdog spots both cases. The root trigger is a T3/AppImage issue. This tool is the seatbelt, not the fix.

---

## ⚙️ Configuration

All optional. Set them with `systemctl --user edit t3-watchdog.service` under `[Service]`, as `Environment=NAME=value`.

| Variable | Default | Meaning |
|---|---|---|
| `T3_APPIMAGE` | `~/.local/share/t3code/T3-Code.AppImage` | What to launch |
| `T3_WATCHDOG_BACKEND_GRACE` | `90` | Seconds a missing backend is tolerated |
| `T3_WATCHDOG_EVIDENCE_WINDOW` | `180` | Seconds after the last healthy check in which a crash counts |
| `T3_WATCHDOG_MAX_RELAUNCHES` | `3` | Crash-loop guard: max relaunches… |
| `T3_WATCHDOG_RELAUNCH_WINDOW` | `900` | …per this many seconds |
| `T3_WATCHDOG_LAUNCH_WAIT` | `20` | Seconds to wait for a relaunched T3 to appear |
| `T3_WATCHDOG_NOTIFY` | `1` | `0` turns desktop notifications off |
| `T3_WATCHDOG_DRY_RUN` | `0` | `1` makes it log decisions without acting |

The check interval is in the timer (`systemctl --user edit t3-watchdog.timer` → `OnUnitActiveSec=`).

---

## ✅ Tests

There are two suites. Both are run before every release.

```bash
tests/unit.sh   # 58 checks, ~10 s, safe anywhere, even from inside T3
tests/e2e.sh    # 47 checks, ~1 min, real processes, real systemd scopes, real core dumps
```

- **`unit.sh` is hermetic.** Every system tool the watchdog uses (`pgrep`, `kill`, `systemctl`, `systemd-run`, `coredumpctl`, `journalctl`, `/proc`) is replaced by a stand-in that works on a fake process table, so nothing real is ever signalled. It covers every state and every guard, plus the kill-safety cases: bystanders, "`pgrep` matched everything", processes vanishing mid-check, hostile state files and injection through the environment. It was checked by putting 9 known bugs back into the script: every one makes it fail.
- **`e2e.sh` uses a fake T3** made of `sleep` processes dressed up with T3-shaped command lines in a temp folder, and crashes it for real with SIGSEGV. Every signal and every `systemctl stop`, from the test and from the watchdog under test, goes through a guard that refuses to touch anything outside the test folder. The run fails if the guard ever has to step in.

> ⚠️ **Why the paranoia:** an early version of `e2e.sh` had a broken regex escaper. Its cleanup pattern became `^/`, which matched every process, and it SIGKILLed the whole desktop session. The escaper is now pure bash. The watchdog re-checks every PID literally, and both test suites check exactly this failure.

Linting: `shellcheck -S style bin/t3-watchdog install.sh uninstall.sh` reports nothing.

---

## 🩺 Troubleshooting

<details>
<summary><b>T3 crashed but didn't come back</b></summary>

1. `journalctl --user -u t3-watchdog -n 20`. Look for `gave-up` (crash-loop guard), `paused`, `relaunch failed` or `no graphical session`.
2. `coredumpctl list t3code`. With no core dump around the crash time, it was treated as a normal quit.
3. `systemctl --user list-timers t3-watchdog.timer`. Is the timer running?
</details>

<details>
<summary><b>It brought T3 back after I closed it</b></summary>

It shouldn't, since a clean quit leaves no core dump. Run `t3-watchdog pause` and open an issue with the output of `journalctl --user -u t3-watchdog`.
</details>

<details>
<summary><b>My session has no <code>graphical-session.target</code></b></summary>

Some bare compositor setups don't activate it. Tie the timer to `default.target` instead, and make sure the user manager knows your display:

```bash
systemctl --user import-environment WAYLAND_DISPLAY DISPLAY
systemctl --user edit --full t3-watchdog.timer   # WantedBy= and PartOf= → default.target
systemctl --user reenable --now t3-watchdog.timer
```
</details>

<details>
<summary><b>I want to test it myself</b></summary>

Use `tests/unit.sh`, which is safe anywhere. Don't trigger a real kill or relaunch from a terminal *inside* T3: cleaning up a broken T3 also ends the terminal you're typing in.
</details>

---

## 🤖 For AI agents

Facts for a coding agent working on or with this repo:

```yaml
what: watchdog that relaunches the T3 Code desktop app (Linux AppImage) after crashes
license: MIT
entrypoint: bin/t3-watchdog            # bash; subcommands: check | status | pause | resume | help
installed_to:
  script: ~/.local/bin/t3-watchdog
  units:  ~/.config/systemd/user/t3-watchdog.{service,timer}   # oneshot, every 30 s
  state:  ${XDG_STATE_HOME:-~/.local/state}/t3-watchdog/{state,paused,lock}
logs: journalctl --user -u t3-watchdog
exit_codes: {0: ok (including "decided to do nothing"), 2: unknown subcommand}
state_file: key=value lines, parsed (never sourced); keys: last_status, last_healthy,
            backend_missing_since, last_unit, relaunches
process_model:
  main:    argv0 = <mount>/t3code (no --type=, no --require)
  backend: <mount>/t3code --require ... app.asar/apps/server/dist/bin.mjs
  mount:   /tmp/.mount_T3-XXXXXX   (MOUNT_RE)
  scope:   app-com.t3tools.T3Code-<main pid>.scope (crash evidence is matched to this)
invariants:
  - never signal a PID unless its argv0 literally starts with "<mount>/" or equals the AppImage path
  - only the current user's processes (pgrep -u $UID)
  - relaunch only on evidence tied to the last-seen instance's scope, within EVIDENCE_WINDOW
  - the launched T3 must not inherit the flock fd (9>&-)
verify_changes:
  - shellcheck -S style bin/t3-watchdog install.sh uninstall.sh
  - tests/unit.sh        # always; hermetic
  - tests/e2e.sh         # before release; real processes behind a kill guard
do_not:
  - run the kill/relaunch path for real from a shell inside T3 Code (it ends that shell)
  - use sed for regex escaping (re_escape is pure bash on purpose; see README "Tests")
  - add NoNewPrivileges/sandboxing to the service (the relaunched T3 would inherit it)
```

---

## 🧹 Uninstall

```bash
./uninstall.sh
```

This stops the timer and removes the script, the units and the state. T3 Code itself is not touched.

---

## 📄 License

[MIT](LICENSE). Use it, fork it, ship it.

Not affiliated with T3 Code or its authors.
