#!/usr/bin/env bash
# End-to-end tests for t3-watchdog against real processes, real systemd scopes
# and real core dumps — using a FAKE T3 Code, so your real T3 is never touched.
#
# The fake T3 is `sleep` processes whose command lines look exactly like T3's:
#   <tmp>/.mount_FAKE3-XXXXXX/t3code infinity                       (main)
#   <tmp>/.mount_FAKE3-XXXXXX/t3code --require fake-backend-marker  (backend)
# The watchdog under test only matches mounts under <tmp> (T3_WATCHDOG_MOUNT_RE).
#
# !! Run this with T3 Code CLOSED, from a plain terminal (not from inside T3).
#    On 2026-11-30 a run from inside T3 coincided with the whole desktop session
#    being SIGKILLed; the test itself sent no such signal and the cause is unknown.
#
# Requires: systemd user session, systemd-coredump. Takes ~1 minute.
# Usage: tests/e2e.sh   (pauses an installed t3-watchdog while it runs)

set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
WD="$here/bin/t3-watchdog"
T=$(mktemp -d "${TMPDIR:-/tmp}/t3wd-e2e.XXXXXX") || exit 1
eval "$(sed -n '/^re_escape()/,/^}/p' "$WD")" # same escaper as the watchdog
T_RE=$(re_escape "$T")
[[ $T == /?*/t3wd-e2e.?* && -n $T_RE && $T_RE == /* ]] || { echo "refusing to run: bad temp dir '$T' / pattern '$T_RE'"; exit 1; }
export T

# ---- SAFETY NET ------------------------------------------------------------
# Every signal and every scope stop -- from this test AND from the watchdog under
# test -- goes through a guard that refuses to touch any process whose argv[0]
# is not inside $T. Refusals are logged to $T/guard.log and fail the run.
# (Added after a 2026-11-30 incident where a broken escaper made a cleanup
#  pattern match every process and SIGKILLed the desktop session.)
guard_ok() { # pid -> 0 if it is one of ours
  local a; [[ -r /proc/$1/cmdline ]] || return 2
  a=$(tr '\0' '\n' <"/proc/$1/cmdline" 2>/dev/null | head -n1); [[ $a == "$T/"* ]]
}
kill() {
  local x sig=() ok=() rc
  for x in "$@"; do
    if [[ $x =~ ^[0-9]+$ ]]; then
      guard_ok "$x"; rc=$?
      if (( rc == 0 )); then ok+=("$x")
      elif (( rc == 1 )); then echo "GUARD: refused to signal pid $x: $(tr '\0' ' ' </proc/"$x"/cmdline 2>/dev/null | cut -c1-120)" >>"$T/guard.log"; fi
    else sig+=("$x"); fi
  done
  (( ${#ok[@]} )) && builtin kill "${sig[@]}" "${ok[@]}"
}
export -f kill guard_ok
mkdir -p "$T/guardbin"
cat >"$T/guardbin/systemctl" <<'GUARD'
#!/usr/bin/env bash
if [[ $1 == --user && $2 == stop ]]; then
  cg=$(/usr/bin/systemctl --user show -p ControlGroup --value "$3")
  for p in $(cat "/sys/fs/cgroup$cg/cgroup.procs" 2>/dev/null); do
    a=$(tr '\0' '\n' <"/proc/$p/cmdline" 2>/dev/null | head -n1)
    [[ $a == "$T/"* ]] || { echo "GUARD: refused 'systemctl stop $3' (contains pid $p: $a)" >>"$T/guard.log"; exit 1; }
  done
fi
exec /usr/bin/systemctl "$@"
GUARD
chmod +x "$T/guardbin/systemctl"; export PATH="$T/guardbin:$PATH"

export XDG_STATE_HOME="$T/state" T3_WATCHDOG_NOTIFY=0 T3_APPIMAGE="$T/fake-appimage"
# Fakes deliberately do NOT look like real T3 to other tools: different mount prefix,
# and no app.asar/bin.mjs in the backend's command line.
export T3_WATCHDOG_MOUNT_RE="$T_RE/\.mount_FAKE3-[^ /]+" T3_WATCHDOG_BACKEND_RE=fake-backend-marker
export T3_WATCHDOG_BACKEND_GRACE=3 T3_WATCHDOG_EVIDENCE_WINDOW=8 T3_WATCHDOG_LAUNCH_WAIT=10
[[ -z ${WAYLAND_DISPLAY:-} && -z ${DISPLAY:-} ]] && export DISPLAY=:0 # only gates relaunch
ulimit -c unlimited # so the fake crash leaves a core dump
STATE="$XDG_STATE_HOME/t3-watchdog/state"

# ---- fake T3 ---------------------------------------------------------------
cat >"$T/fake-appimage" <<EOF
#!/usr/bin/env bash
M=\$(mktemp -d "$T/.mount_FAKE3-XXXXXX")
printf '#!/bin/sh\n' >"\$M/t3code"; chmod +x "\$M/t3code"
(exec -a "\$M/t3code --require fake-backend-marker" sleep infinity) &
exec -a "\$M/t3code" sleep infinity
EOF
chmod +x "$T/fake-appimage"

# ---- helpers ---------------------------------------------------------------
pass=0 fail=0
ok() { pass=$((pass + 1)); printf '  \e[32mPASS\e[0m %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf '  \e[31mFAIL\e[0m %s\n' "$1"; [[ -n ${2:-} ]] && printf '       %s\n' "$2"; return 0; }
expect() { # description, haystack, needle
  if [[ $2 == *"$3"* ]]; then ok "$1"; else bad "$1" "expected '$3' in: ${2:-<empty>}"; fi
}
expect_not() { if [[ $2 != *"$3"* ]]; then ok "$1"; else bad "$1" "did not expect '$3' in: $2"; fi; }
state_has() { grep -qx "$1" "$STATE" 2>/dev/null; }
wd() { "$WD" "$@" 2>&1; }
main() { pgrep -u "$UID" -f "^$T_RE/\.mount_FAKE3-[^ /]+/t3code infinity\$" | head -1; }
backend() { pgrep -u "$UID" -f "^$T_RE/\.mount_FAKE3-[^ /]+/t3code --require" | head -1; }
unit_of() { sed -n 's|^0::.*/||p' "/proc/$1/cgroup"; }
start_fake() { # -> starts the fake in app-com.t3tools.T3Code-<n>.scope, like real T3
  setsid -f systemd-run --user --scope --collect --quiet \
    --unit="app-com.t3tools.T3Code-$((7000000000 + RANDOM * 1000 + RANDOM % 1000)).scope" \
    -- "$T/fake-appimage" >/dev/null 2>&1 </dev/null
  for _ in {1..20}; do sleep 0.25; [[ -n $(main) && -n $(backend) ]] && return 0; done
  return 1
}
kill_fakes() { local p; for p in $(pgrep -u "$UID" -f "^$T_RE/"); do kill -KILL "$p" 2>/dev/null; done; sleep 0.5; }
reset_state() { rm -rf "$XDG_STATE_HOME"; }
age_state() { sed -i "s/^last_healthy=.*/last_healthy=$(($(date +%s) - $1))/" "$STATE"; }
wait_coredump() { # unit
  for _ in {1..40}; do
    coredumpctl list "COREDUMP_USER_UNIT=$1" -q --no-legend --no-pager 2>/dev/null | grep -q . && return 0
    sleep 0.5
  done; return 1
}

real_paused=0
cleanup() {
  kill_fakes
  [[ $real_paused == 1 ]] && XDG_STATE_HOME="$HOME/.local/state" t3-watchdog resume >/dev/null 2>&1
  rm -rf "$T"
}
trap cleanup EXIT
if command -v t3-watchdog >/dev/null && [[ ! -f $HOME/.local/state/t3-watchdog/paused ]]; then
  XDG_STATE_HOME="$HOME/.local/state" t3-watchdog pause >/dev/null && real_paused=1
fi
real_t3=$(pgrep -u "$UID" -f -x '/[^ ]*/\.mount_T3-[^ /]+/t3code' | head -1)

# ---- tests -----------------------------------------------------------------
echo "== 1. never seen running (fresh login)"
reset_state
out=$(wd check); expect_not "no relaunch when T3 was never running" "$out" relaunching
[[ -z $(main) ]] && ok "nothing started" || bad "nothing started"

echo "== 2. healthy"
start_fake || bad "fake T3 started"
out=$(wd check); expect "detects healthy main + backend + mount" "$out" "healthy (main pid $(main))"
state_has "last_unit=$(unit_of "$(main)")" && ok "remembers the instance's scope" || bad "remembers the instance's scope" "$(cat "$STATE")"
out=$(wd check); [[ -z $out ]] && ok "quiet while healthy (logs only on change)" || bad "quiet while healthy" "$out"
out=$(wd status); expect "status shows main" "$out" "main:    $(main)"; expect "status shows mount ok" "$out" "(ok)"

echo "== 3. backend dies and does not come back (half-dead)"
old=$(main); kill -TERM "$(backend)"; sleep 0.3
out=$(wd check); expect "tolerates a missing backend during grace" "$out" "grace 3s"
[[ $(main) == "$old" ]] && ok "does not kill during grace" || bad "does not kill during grace"
sleep 3.2
out=$(wd check)
expect "declares BROKEN after grace" "$out" "BROKEN: backend missing"
expect "stops the instance's scope" "$out" "stopping app-com.t3tools.T3Code-"
expect "relaunches" "$out" "T3 Code is back up"
new=$(main); [[ -n $new && $new != "$old" ]] && ok "new main process running" || bad "new main process running"
kill -0 "$old" 2>/dev/null && bad "old main killed" || ok "old main killed"
state_has "last_status=relaunched" && ok "state = relaunched" || bad "state = relaunched"

echo "== 4. AppImage mount disappears under a live window"
out=$(wd check); expect "relaunched instance is healthy (and did not inherit the lock)" "$out" healthy
old=$(main); mdir=$(dirname "$(tr '\0' '\n' </proc/"$old"/cmdline | head -1)")
chmod -x "$mdir/t3code"
out=$(wd check)
expect "detects lost mount" "$out" "AppImage mount"
expect "relaunches" "$out" "T3 Code is back up"
kill -0 "$old" 2>/dev/null && bad "old instance killed" || ok "old instance killed"

echo "== 5. crash (SIGSEGV with a real core dump)"
kill_fakes; reset_state; start_fake
out=$(wd check); expect "healthy before crash" "$out" healthy
victim=$(main); unit=$(unit_of "$victim")
kill -SEGV "$victim"
if wait_coredump "$unit"; then ok "systemd-coredump recorded the crash for $unit"; else bad "core dump recorded"; fi
for p in $(pgrep -u "$UID" -f "^$T_RE/.*--require"); do kill -KILL "$p"; done # the crashed instance's orphan backend
out=$(wd check)
expect "relaunches on core dump evidence" "$out" "relaunching T3 Code (coredump)"
expect "comes back up" "$out" "back up"

echo "== 6. a core dump from ANOTHER t3code instance is not evidence"
out=$(wd check) # healthy, records the new instance
kill -TERM "$(backend)" "$(main)"; sleep 0.5 # clean quit of the new instance; old dump still exists
out=$(wd check)
expect_not "old instance's dump does not trigger a relaunch" "$out" relaunching

echo "== 7. clean quit is left alone"
sleep "$T3_WATCHDOG_EVIDENCE_WINDOW"; sleep 1
out=$(wd check); expect "treated as normal quit after evidence window" "$out" "normal quit"
out=$(wd check); [[ -z $out && -z $(main) ]] && ok "stays quiet and does not relaunch" || bad "stays quiet" "$out"

echo "== 8. stale crash evidence at next login does not relaunch"
kill_fakes; reset_state; start_fake; wd check >/dev/null
unit=$(unit_of "$(main)"); kill -SEGV "$(main)"; wait_coredump "$unit"; kill_fakes
age_state 600
out=$(wd check); expect "old crash is ignored" "$out" "normal quit"; expect_not "no relaunch" "$out" relaunching

echo "== 9. crash-loop guard"
reset_state; start_fake; wd check >/dev/null
n=$(date +%s); printf 'relaunches=%s %s %s\n' $((n-30)) $((n-20)) $((n-10)) >>"$STATE"
unit=$(unit_of "$(main)"); kill -SEGV "$(main)"; wait_coredump "$unit"; kill_fakes
out=$(wd check); expect "gives up after 3 relaunches in 15 min" "$out" "NOT relaunching"
[[ -z $(main) ]] && ok "did not relaunch" || bad "did not relaunch"
out=$(wd check); [[ -z $out ]] && ok "gave-up is sticky (no retry loop)" || bad "gave-up is sticky" "$out"

echo "== 10. AppImage missing: fails once, no retry loop"
reset_state; start_fake; wd check >/dev/null
unit=$(unit_of "$(main)"); kill -SEGV "$(main)"; wait_coredump "$unit"; kill_fakes
out=$(T3_APPIMAGE="$T/nope" wd check); expect "reports missing AppImage" "$out" "AppImage not found"
out=$(T3_APPIMAGE="$T/nope" wd check); [[ -z $out ]] && ok "does not retry every tick" || bad "does not retry every tick" "$out"

echo "== 11. pause / resume"
reset_state; start_fake; wd check >/dev/null; wd pause >/dev/null
unit=$(unit_of "$(main)"); kill -SEGV "$(main)"; wait_coredump "$unit"; kill_fakes
out=$(wd check); [[ -z $(main) ]] && ok "paused: no relaunch" || bad "paused: no relaunch"
wd resume >/dev/null
out=$(wd check); expect "resumed: relaunches" "$out" "back up"

echo "== 12. dry run changes nothing"
out=$(wd check); old=$(main); chmod -x "$(dirname "$(tr '\0' '\n' </proc/"$old"/cmdline | head -1)")/t3code"
before=$(cat "$STATE")
out=$(T3_WATCHDOG_DRY_RUN=1 wd check)
expect "dry run logs the decision" "$out" "relaunching"
kill -0 "$old" 2>/dev/null && ok "dry run did not kill" || bad "dry run did not kill"
[[ $(cat "$STATE") == "$before" ]] && ok "dry run did not write state" || bad "dry run did not write state"
kill_fakes

echo "== 13. hostile state file is parsed, never executed"
reset_state; mkdir -p "$(dirname "$STATE")"
cat >"$STATE" <<EOF
last_status=healthy; touch $T/pwned1
last_healthy=\$(touch $T/pwned2)
backend_missing_since=a[\$(touch $T/pwned3)]
relaunches=x[\$(touch $T/pwned4)] 123
last_unit=\$(touch $T/pwned5).scope
\$(touch $T/pwned6)
EOF
wd check >/dev/null; wd status >/dev/null
ls "$T"/pwned* >/dev/null 2>&1 && bad "no code executed from state" "$(ls "$T"/pwned*)" || ok "no code executed from state"
out=$(T3_WATCHDOG_MAX_RELAUNCHES='$(touch '"$T"'/pwned7)' T3_WATCHDOG_BACKEND_GRACE='a[$(touch '"$T"'/pwned8)]' wd check)
ls "$T"/pwned* >/dev/null 2>&1 && bad "no code executed from env config" || ok "no code executed from env config"

echo "== 14. concurrent checks are serialized"
reset_state; mkdir -p "$(dirname "$STATE")"
(flock 9; sleep 2) 9>"$XDG_STATE_HOME/t3-watchdog/lock" & sleep 0.3
out=$(wd check); expect "second check backs off" "$out" "already running"
wait

echo "== 15. your real T3 was never touched"
if [[ -n $real_t3 ]]; then [[ -d /proc/$real_t3 ]] && ok "real T3 (pid $real_t3) still running" || bad "real T3 still running"
else ok "no real T3 running (nothing to protect)"; fi

echo "== 16. resource use: 300 checks"
reset_state; start_fake; wd check >/dev/null
files_before=$(find "$XDG_STATE_HOME" | wc -l)
s=$(date +%s%N)
for _ in $(seq 300); do "$WD" check >/dev/null 2>&1; done
ms=$(( ($(date +%s%N) - s) / 300000000 ))
files_after=$(find "$XDG_STATE_HOME" | wc -l)
(( ms < 250 )) && ok "avg ${ms}ms per check" || bad "avg ${ms}ms per check (expected < 250ms)"
[[ $files_before == "$files_after" ]] && ok "no file growth ($files_after files in state dir)" || bad "no file growth" "$files_before -> $files_after"
[[ $(wc -c <"$STATE") -lt 400 ]] && ok "state file stays small ($(wc -c <"$STATE") bytes)" || bad "state file small"
leftover=$(pgrep -u "$UID" -f "$here/bin/t3-watchdog" | wc -l)
[[ $leftover == 0 ]] && ok "no lingering watchdog processes" || bad "no lingering watchdog processes" "$leftover"
if command -v /usr/bin/time >/dev/null; then
  kb=$(/usr/bin/time -f %M "$WD" check 2>&1 >/dev/null | tail -1)
  ok "peak memory of one check: ${kb} KB"
fi

echo "== 17. safety net"
if [[ -s $T/guard.log ]]; then bad "guard never had to refuse anything" "$(cat "$T/guard.log")"; else ok "guard never had to refuse anything"; fi

echo
echo "passed: $pass  failed: $fail"
(( fail == 0 ))
