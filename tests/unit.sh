#!/usr/bin/env bash
# Hermetic tests for t3-watchdog. SAFE TO RUN ANYWHERE, including from inside T3 Code:
# every system tool the watchdog touches is replaced by a stub that works on a fake
# process table in a temp dir. No real process is started, signalled or stopped.
#
#   stubs (on PATH): pgrep systemctl systemd-run setsid coredumpctl journalctl notify-send
#   stub functions:  kill sleep   (bash functions override builtins)
#   fake /proc:      T3_WATCHDOG_PROC
#
# Usage: tests/unit.sh

set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
WD="$here/bin/t3-watchdog"
T=$(mktemp -d "${TMPDIR:-/tmp}/t3wd-unit.XXXXXX")
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/proc" "$T/state"

export PATH="$T/bin:$PATH" T="$T" ME=$UID
export XDG_STATE_HOME="$T/state" T3_WATCHDOG_PROC="$T/proc" T3_APPIMAGE="$T/T3-Code.AppImage"
export T3_WATCHDOG_MOUNT_RE="/[^ ]*/\.mount_T3-[^ /]+" WAYLAND_DISPLAY="" DISPLAY=":0"
printf '#!/bin/sh\n' >"$T3_APPIMAGE"; chmod +x "$T3_APPIMAGE"
STATE="$T/state/t3-watchdog/state"

# ---- fake process table: $T/ps lines "pid<TAB>uid<TAB>unit<TAB>cmdline" --------
: >"$T/ps"; : >"$T/calls"; : >"$T/dumps"; : >"$T/journal"; echo 1000 >"$T/nextpid"
cat >"$T/bin/_lib.sh" <<'EOF'
addproc() { # uid unit argv...
  local uid=$1 unit=$2 pid; shift 2
  pid=$(cat "$T/nextpid"); echo $((pid + 1)) >"$T/nextpid"
  mkdir -p "$T/proc/$pid"
  printf '%s\0' "$@" >"$T/proc/$pid/cmdline"
  echo "0::/user.slice/user-$uid.slice/user@$uid.service/app.slice/$unit" >"$T/proc/$pid/cgroup"
  printf '%s\t%s\t%s\t%s\n' "$pid" "$uid" "$unit" "$*" >>"$T/ps"
  echo "$pid"
}
delproc() { awk -F'\t' -v p="$1" '$1!=p' "$T/ps" >"$T/ps.n" && mv "$T/ps.n" "$T/ps"; rm -rf "${T:?}/proc/$1"; }
start_t3() { # uid unit -> creates mount dir, main, backend, renderer; echoes mount dir
  local m; m=$(mktemp -d "$T/.mount_T3-XXXXXX"); printf '#!/bin/sh\n' >"$m/t3code"; chmod +x "$m/t3code"
  addproc "$1" "$2" "$m/t3code" >/dev/null
  addproc "$1" "$2" "$m/t3code" --require "$m/resources/app.asar/apps/desktop/compileCache.cjs" "$m/resources/app.asar/apps/server/dist/bin.mjs" >/dev/null
  addproc "$1" "app-Hyprland-gtk-launch-1.scope" "$m/t3code" --type=renderer >/dev/null
  echo "$m"
}
EOF
cat >"$T/bin/pgrep" <<'EOF'
#!/usr/bin/env bash
uid="" all=0 oldest=0 exact=0
while [[ $1 == -* ]]; do
  case $1 in -u) uid=$2; shift ;; -a) all=1 ;; -o) oldest=1 ;; -x) exact=1 ;; -f) ;; --) shift; break ;; esac; shift
done
pat=$1; ((exact)) && pat="^($pat)\$"
[[ ${BROKEN_PGREP:-0} == 1 && $all == 0 ]] && pat='.' # simulate a pattern that matches everything
out=$(while IFS=$'\t' read -r pid u _ cmd; do
  [[ -n $uid && $u != "$uid" ]] && continue
  grep -qE -- "$pat" <<<"$cmd" && { ((all)) && echo "$pid $cmd" || echo "$pid"; }
done <"$T/ps" | sort -n)
((oldest)) && out=$(head -1 <<<"$out")
[[ -n $out ]] && echo "$out"
[[ -n $out ]]
EOF
cat >"$T/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "systemctl $*" >>"$T/calls"
case "$2" in
  stop) . "$T/bin/_lib.sh"; for p in $(awk -F'\t' -v u="$3" '$3==u{print $1}' "$T/ps"); do delproc "$p"; done ;;
  is-active) echo "${SESSION_STATE:-active}" ;;
esac
EOF
cat >"$T/bin/systemd-run" <<'EOF'
#!/usr/bin/env bash
echo "systemd-run $*" >>"$T/calls"
[[ ${LAUNCH_FAIL:-0} == 1 ]] && exit 1
unit=$(printf '%s\n' "$@" | sed -n 's/^--unit=//p')
. "$T/bin/_lib.sh"; start_t3 "$ME" "${RELAUNCH_UNIT_AS:-$unit.scope}" >/dev/null
# Like real T3, leave a long-lived process behind that inherits our open fds.
(command sleep 4 >/dev/null 2>&1 </dev/null &)
EOF
cat >"$T/bin/setsid" <<'EOF'
#!/usr/bin/env bash
[[ $1 == -f ]] && shift; exec "$@"
EOF
cat >"$T/bin/coredumpctl" <<'EOF'
#!/usr/bin/env bash
since=0 unit="" comm=""
for a in "$@"; do case $a in --since=@*) since=${a#--since=@} ;; COREDUMP_USER_UNIT=*) unit=${a#*=} ;; COREDUMP_COMM=*) comm=${a#*=} ;; esac; done
awk -v s="$since" -v u="$unit" -v c="$comm" '$1>=s && (u=="" || $2==u) && (c=="" || $3==c)' "$T/dumps" | grep .
EOF
cat >"$T/bin/journalctl" <<'EOF'
#!/usr/bin/env bash
since=0; for a in "$@"; do case $a in --since=@*) since=${a#--since=@} ;; esac; done
awk -v s="$since" '$1>=s' "$T/journal"
EOF
cat >"$T/bin/notify-send" <<'EOF'
#!/usr/bin/env bash
echo "notify $*" >>"$T/calls"
EOF
chmod +x "$T"/bin/*
# shellcheck source=/dev/null
. "$T/bin/_lib.sh"
kill() { # record + remove from the fake table; never touches a real process
  local sig=$1; shift; echo "kill $sig $*" >>"$T/calls"
  local p; for p in "$@"; do [[ -e $T/immortal.$p ]] || delproc "$p"; done
}
sleep() { :; }
export -f kill sleep delproc

# ---- helpers ---------------------------------------------------------------
pass=0 fail=0
ok() { pass=$((pass + 1)); printf '  \e[32mPASS\e[0m %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf '  \e[31mFAIL\e[0m %s\n' "$1"; [[ -n ${2:-} ]] && printf '       %s\n' "$2"; return 0; }
expect() { if [[ $2 == *"$3"* ]]; then ok "$1"; else bad "$1" "expected '$3' in: ${2:-<empty>}"; fi; }
expect_not() { if [[ $2 != *"$3"* ]]; then ok "$1"; else bad "$1" "did not expect '$3' in: $2"; fi; }
quiet() { if [[ -z $2 ]]; then ok "$1"; else bad "$1" "expected no output, got: $2"; fi; }
reset() { : >"$T/ps"; : >"$T/calls"; : >"$T/dumps"; : >"$T/journal"; rm -rf "$T/state" "$T"/proc/* "$T"/.mount_T3-* "$T"/immortal.*; mkdir -p "$T/state"; }
wd() { "$WD" "$@" 2>&1; }
mains() { awk -F'\t' '$4 ~ /\/t3code$/' "$T/ps" | wc -l; }
now() { date +%s; }
U1=app-com.t3tools.T3Code-500.scope

# ---- tests -----------------------------------------------------------------
echo "== detection"
reset; quiet "nothing running, never seen: silent" "$(wd check)"
m=$(start_t3 "$ME" $U1)
expect "healthy: main + backend + mount" "$(wd check)" "healthy (main pid"
grep -qx "last_unit=$U1" "$STATE" && ok "remembers the instance's scope" || bad "remembers scope" "$(cat "$STATE")"
quiet "quiet on repeat checks" "$(wd check)"
reset; m=$(start_t3 "$ME" $U1); addproc "$ME" $U1 "$m/t3code" "t3code://open?x=1" >/dev/null
delproc "$(awk -F'\t' '$4 ~ /\/t3code$/{print $1}' "$T/ps")"
expect "main launched with a URL argument is still found" "$(wd check)" "healthy"
reset; start_t3 1234 app-com.t3tools.T3Code-9.scope >/dev/null
quiet "another user's T3-looking processes are ignored" "$(wd check)"
[[ ! -s $T/calls ]] && ok "...and never signalled" || bad "never signalled" "$(cat "$T/calls")"

echo "== half-dead instance"
reset; m=$(start_t3 "$ME" $U1); wd check >/dev/null
delproc "$(awk -F'\t' '/bin\.mjs/{print $1}' "$T/ps")"
expect "backend missing: waits during grace" "$(wd check)" "grace 90s"
[[ $(mains) == 1 ]] && ok "nothing killed during grace" || bad "nothing killed during grace"
sed -i "s/^backend_missing_since=.*/backend_missing_since=$(($(now) - 91))/" "$STATE"
out=$(wd check)
expect "backend gone past grace: BROKEN" "$out" "BROKEN: backend missing"
expect "stops the instance scope" "$(cat "$T/calls")" "systemctl --user stop $U1"
expect "kills leftovers outside the scope (renderer)" "$(cat "$T/calls")" "kill -TERM"
expect "relaunches into its own scope" "$(cat "$T/calls")" "--unit=app-t3code-watchdog-"
expect "comes back" "$out" "T3 Code is back up"
expect "notifies" "$(cat "$T/calls")" "notify"
grep -q '^last_status=relaunched' "$STATE" && ok "state: relaunched" || bad "state: relaunched"
[[ $(mains) == 1 ]] && ok "exactly one T3 running afterwards" || bad "exactly one T3" "$(cat "$T/ps")"
expect_not "relaunched T3 does not inherit the lock (next check runs)" "$(wd check)" "already running"

reset; m=$(start_t3 "$ME" $U1); wd check >/dev/null; chmod -x "$m/t3code"
out=$(wd check); expect "mount lost under a live window: BROKEN" "$out" "AppImage mount"; expect "...relaunched" "$out" "back up"

reset; m=$(start_t3 "$ME" $U1); wd check >/dev/null; chmod -x "$m/t3code"
for p in $(awk -F'\t' '{print $1}' "$T/ps"); do touch "$T/immortal.$p"; done
out=$(wd check) # the renderer lives outside the scope and ignores SIGTERM
expect "escalates to SIGKILL when TERM is ignored" "$(cat "$T/calls")" "kill -KILL"

echo "== crashes"
reset; start_t3 "$ME" $U1 >/dev/null; wd check >/dev/null; : >"$T/ps"
quiet "gone, no evidence yet: waits a tick" "$(wd check)"
echo "$(now) $U1 t3code" >>"$T/dumps"
out=$(wd check); expect "core dump from this instance: relaunch" "$out" "relaunching T3 Code (coredump)"

reset; start_t3 "$ME" $U1 >/dev/null; wd check >/dev/null; : >"$T/ps"
echo "$(now) systemd[1]: $U1: Failed with result 'oom-kill'." >>"$T/journal"
expect "oom-kill of this instance: relaunch" "$(wd check)" "relaunching T3 Code (oom-kill)"

reset; start_t3 "$ME" $U1 >/dev/null; wd check >/dev/null; : >"$T/ps"
echo "$(now) app-com.t3tools.T3Code-999.scope t3code" >>"$T/dumps"
echo "$(now) user@1000.service t3code" >>"$T/dumps" # e.g. the `t3` CLI crashing
expect_not "core dumps from OTHER t3code processes are ignored" "$(wd check)" relaunching

reset; start_t3 "$ME" $U1 >/dev/null; wd check >/dev/null; : >"$T/ps"
sed -i "s/^last_healthy=.*/last_healthy=$(($(now) - 181))/" "$STATE"
out=$(wd check); expect "no evidence within 3 min: normal quit" "$out" "normal quit"
quiet "after a quit it stays quiet" "$(wd check)"
[[ $(mains) == 0 ]] && ok "a normal quit is never relaunched" || bad "quit relaunched"

reset; start_t3 "$ME" $U1 >/dev/null; wd check >/dev/null; : >"$T/ps"
echo "$(($(now) - 590)) $U1 t3code" >>"$T/dumps"
sed -i "s/^last_healthy=.*/last_healthy=$(($(now) - 600))/" "$STATE"
expect "stale crash at next login: not relaunched" "$(wd check)" "normal quit"

echo "== guards"
reset; start_t3 "$ME" $U1 >/dev/null; wd check >/dev/null; : >"$T/ps"; echo "$(now) $U1 t3code" >>"$T/dumps"
n=$(now); echo "relaunches=$((n - 300)) $((n - 200)) $((n - 100))" >>"$STATE"
out=$(wd check); expect "crash-loop guard: 3 in 15 min -> gives up" "$out" "NOT relaunching"
expect "...and tells you" "$(cat "$T/calls")" "keeps crashing"
quiet "gave-up is sticky (no retry every tick)" "$(wd check)"

reset; start_t3 "$ME" $U1 >/dev/null; wd check >/dev/null; : >"$T/ps"; echo "$(now) $U1 t3code" >>"$T/dumps"
n=$(now); echo "relaunches=$((n - 2000)) $((n - 1900)) $((n - 1800))" >>"$STATE"
expect "old relaunches age out of the window" "$(wd check)" "back up"

reset; start_t3 "$ME" $U1 >/dev/null; wd check >/dev/null; : >"$T/ps"; echo "$(now) $U1 t3code" >>"$T/dumps"
out=$(T3_APPIMAGE="$T/missing" wd check); expect "missing AppImage: reported" "$out" "AppImage not found"
quiet "missing AppImage: no retry loop" "$(T3_APPIMAGE="$T/missing" wd check)"

reset; start_t3 "$ME" $U1 >/dev/null; wd check >/dev/null; : >"$T/ps"; echo "$(now) $U1 t3code" >>"$T/dumps"
out=$(LAUNCH_FAIL=1 T3_WATCHDOG_LAUNCH_WAIT=1 wd check); expect "launch failure: reported" "$out" "relaunch failed"
grep -q '^last_status=relaunch-failed' "$STATE" && ok "launch failure: state recorded" || bad "launch failure state"

reset; start_t3 "$ME" $U1 >/dev/null; wd check >/dev/null; : >"$T/ps"; echo "$(now) $U1 t3code" >>"$T/dumps"
out=$(SESSION_STATE=deactivating wd check); expect "logging out: does not relaunch" "$out" "no graphical session"
reset; start_t3 "$ME" $U1 >/dev/null; wd check >/dev/null; : >"$T/ps"; echo "$(now) $U1 t3code" >>"$T/dumps"
out=$(DISPLAY="" WAYLAND_DISPLAY="" wd check); expect "no display: does not relaunch" "$out" "no graphical session"

reset; start_t3 "$ME" $U1 >/dev/null; wd check >/dev/null; : >"$T/ps"; echo "$(now) $U1 t3code" >>"$T/dumps"
wd pause >/dev/null; quiet "paused: does nothing" "$(wd check)"; wd resume >/dev/null
expect "resumed: acts again" "$(wd check)" "back up"

reset; m=$(start_t3 "$ME" $U1); wd check >/dev/null; chmod -x "$m/t3code"; cp "$STATE" "$T/before"; : >"$T/calls"
out=$(T3_WATCHDOG_DRY_RUN=1 wd check)
expect "dry run: logs the decision" "$out" "relaunching"
expect_not "dry run: no kill / stop / launch" "$(grep -E '^(kill|systemd-run|systemctl --user stop)' "$T/calls")" " "
cmp -s "$STATE" "$T/before" && ok "dry run: state untouched" || bad "dry run: state untouched"

reset; mkdir -p "$T/state/t3-watchdog"
(exec 9>"$T/state/t3-watchdog/lock"; flock 9; command sleep 1.5) & command sleep 0.3
expect "concurrent check backs off" "$(wd check)" "already running"; wait

echo "== hostile input"
reset; mkdir -p "$T/state/t3-watchdog"
cat >"$STATE" <<EOF
last_status=healthy; touch $T/pwned1
last_healthy=\$(touch $T/pwned2)
backend_missing_since=a[\$(touch $T/pwned3)]
relaunches=x[\$(touch $T/pwned4)] 123 08
last_unit=\$(touch $T/pwned5).scope
\$(touch $T/pwned6)
EOF
start_t3 "$ME" $U1 >/dev/null; wd check >/dev/null; wd status >/dev/null
out=$(T3_WATCHDOG_MAX_RELAUNCHES='$(touch '"$T"'/pwned7)' T3_WATCHDOG_BACKEND_GRACE='a[$(touch '"$T"'/pwned8)]' \
      T3_WATCHDOG_EVIDENCE_WINDOW='08' wd check)
ls "$T"/pwned* >/dev/null 2>&1 && bad "no code executed from state file or env" "$(ls "$T"/pwned*)" || ok "no code executed from state file or env"
grep -qx 'relaunches=123' "$STATE" && ok "invalid numbers dropped, valid kept (08 rejected)" || bad "invalid numbers dropped" "$(grep relaunches "$STATE")"
reset; m="$T/.mount_T3-a.b*c"; mkdir -p "$m"; printf '#!/bin/sh\n' >"$m/t3code"; chmod +x "$m/t3code"
addproc "$ME" $U1 "$m/t3code" >/dev/null
decoy=$(addproc "$ME" x.scope "$T/.mount_T3-aXbbbc/t3code" --type=renderer)
chmod -x "$m/t3code"; wd check >/dev/null
if grep -qE "^kill .*\b$decoy\b" "$T/calls"; then bad "regex metacharacters in mount path are escaped"; else ok "regex metacharacters in mount path are escaped"; fi

echo "== kill safety"
reset; m=$(start_t3 "$ME" $U1); wd check >/dev/null
bystander=$(addproc "$ME" other.scope /usr/bin/vim "$m/t3code")          # mentions the mount, lives elsewhere
sibling=$(addproc "$ME" other.scope "${m}-other/t3code" --type=renderer)  # shares the prefix string only
mgr=$(addproc "$ME" init.scope /usr/lib/systemd/systemd --user)
chmod -x "$m/t3code"; out=$(wd check)
for p in $bystander $sibling $mgr; do
  if grep -qE "^kill .*\b$p\b" "$T/calls"; then bad "never signals unrelated pid $p ($(tr '\0' ' ' <"$T/proc/$p/cmdline"))"; else ok "never signals unrelated pid $p ($(tr '\0' ' ' <"$T/proc/$p/cmdline" | cut -c1-40)...)"; fi
done
reset; m=$(start_t3 "$ME" $U1); wd check >/dev/null
mgr=$(addproc "$ME" init.scope /usr/lib/systemd/systemd --user); term=$(addproc "$ME" foot.scope /usr/bin/foot)
chmod -x "$m/t3code"; : >"$T/calls"; out=$(BROKEN_PGREP=1 wd check)
if grep -qE "^kill .*\b($mgr|$term)\b" "$T/calls"; then bad "even if pgrep matched EVERYTHING, only T3's own processes are killed" "$(grep ^kill "$T/calls")"
else ok "even if pgrep matched EVERYTHING, only T3's own processes are killed"; fi
reset; addproc "$ME" $U1 "$T/.mount_T3-gone/t3code" >/dev/null # main whose /proc entry vanished mid-check
rm -rf "$T"/proc/*; mgr=$(addproc "$ME" init.scope /usr/lib/systemd/systemd --user)
out=$(wd check)
expect "process vanishing mid-check: cleanup refused" "$out" "refusing to clean up"
expect_not "...and nothing is signalled" "$(cat "$T/calls")" "kill"
(( $(stat -c %a "$T/state/t3-watchdog") == 700 )) && ok "state dir is private (700)" || bad "state dir 700"

echo "== cli"
reset; expect "status works with nothing running" "$(wd status)" "main:    not running"
expect "help" "$(wd help)" "Usage: t3-watchdog"
out=$(wd bogus); rc=$?; [[ $rc == 2 && $out == *usage* ]] && ok "unknown command: usage + exit 2" || bad "unknown command: usage + exit 2" "rc=$rc $out"

echo
echo "passed: $pass  failed: $fail"
(( fail == 0 ))
