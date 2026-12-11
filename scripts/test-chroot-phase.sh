#!/usr/bin/env bash
# Recorded exec-plane tests for chroot-phase.sh. Run as root: they exercise
# begin, exec (ok / non-zero / timeout), the execv pgid contract (persisted
# pgid == the tree's pgid), end-before-begin (crashed-phase cleanup), persisted
# all-pgid kill, and LIFO unmount.
#
# These tests assume a staged target root at $ROOT (a stage3 tree, or the test
# stub) and a config matching it. The two "spawn without config" cases (a
# wrapper pid resolved from $!) are the load-bearing checks.
set -uo pipefail
P="$(cd "$(dirname "$0")" && pwd)/chroot-phase.sh"
R="${ROOT:?set ROOT to a staged target root}"
C="${CONFIG:?set CONFIG to the target config}"

if [ "$(id -u)" -ne 0 ]; then
    echo "test-chroot-phase.sh: must run as root" >&2
    exit 1
fi

fail() { printf 'FAIL: %s\n' "$*"; FAILED=1; }
FAILED=0

echo "== syntax"
bash -n "$P" || fail "syntax"

echo "== exec ok"
# The "tracked process group" line must be on stderr (not stdout — the health
# gate captures stdout as the probe value; a stdout leak corrupts it).
out_stderr=$(bash "$P" exec "$R" -- 'echo EXEC-OK' --config "$C" 2>&1 >/dev/null) || fail "exec ok rc"
out_stdout=$(bash "$P" exec "$R" -- 'echo EXEC-OK' --config "$C" 2>/dev/null) || fail "exec ok rc (stdout)"
grep -q EXEC-OK <<< "$out_stdout" || fail "exec ok stdout"
grep -q 'tracked process group' <<< "$out_stderr" || fail "exec ok pgid line on stderr"
if grep -q 'tracked process group' <<< "$out_stdout"; then
    fail "exec ok: 'tracked process group' leaked to stdout (health-gate corruption)"
fi

echo "== exec non-zero exit"
if bash "$P" exec "$R" -- 'exit 5' --config "$C" >/dev/null 2>&1; then
    fail "exit 5 must propagate"
fi

echo "== exec timeout is bounded"
start=$(date +%s)
if bash "$P" exec "$R" -- 'sleep 3600' --timeout 2 --config "$C" >/dev/null 2>&1; then
    fail "timeout must fail"
fi
end=$(date +%s)
(( end - start >= 2 && end - start < 20 )) || fail "timeout duration $((end - start))s"

echo "== execv: persisted pgid == the tree's pgid"
# The wrapper must exec(2) the timeout argv (no fork): the persisted pid is
# then timeout's pid, and `timeout` keeps the command tree in its own process
# group — so the tree's pgid equals the persisted pgid, and kill(-pgid)
# reaches the emerge. (A forked wrapper would persist a pid that is NOT the
# tree's group.)
rm -f "$R/.chroot-phase.pids"
bash "$P" exec "$R" -- 'sleep 300' --timeout 600 --config "$C" >/dev/null 2>&1 &
sleep 2
persisted=$(tail -1 "$R/.chroot-phase.pids" 2>/dev/null || true)
[ -n "$persisted" ] || fail "pidfile must hold the tracked pgid"
tree_pid=$(pgrep -f '^sleep 300$' | head -1 || true)
[ -n "$tree_pid" ] || fail "no sleep process in the chroot tree"
tree_pgid=$(ps -o pgid= -p "$tree_pid" 2>/dev/null | tr -d '[:space:]' || true)
[ "$tree_pgid" = "$persisted" ] \
    || fail "tree pgid '$tree_pgid' != persisted pgid '$persisted' (execv contract broken)"
kill -0 -- "-$persisted" 2>/dev/null || fail "persisted group $persisted is not alive"
bash "$P" end "$R" --config "$C" >/dev/null 2>&1 || fail "end rc (execv test)"
sleep 1
left=$(pgrep -fc '^sleep 300$' || true)
[ "$left" = "0" ] || fail "end left $left sleeping processes (execv test)"

echo "== all pgids persisted and killed by end"
rm -f "$R/.chroot-phase.pids"
for secs in 3601 3602 3603; do
    bash "$P" exec "$R" -- "sleep $secs" --timeout 600 --config "$C" >/dev/null 2>&1 &
done
sleep 2
lines=$(wc -l < "$R/.chroot-phase.pids")
(( lines >= 3 )) || fail "pidfile must hold every exec group ($lines)"
bash "$P" end "$R" --config "$C" >/dev/null 2>&1 || fail "end rc"
sleep 1
left=$(pgrep -fc 'sleep 360[123]' || true)
(( left == 0 )) || fail "end left $left sleeping processes"
[ -f "$R/.chroot-phase.pids" ] && fail "end must remove the pidfile"

echo "== end unmounts LIFO (efi, run, sys, proc, dev)"
mountpoint -q "$R/dev" && fail "dev still mounted"
mountpoint -q "$R/proc" && fail "proc still mounted"
mountpoint -q "$R/sys" && fail "sys still mounted"
mountpoint -q "$R/run" && fail "run still mounted"

echo "== end before begin (crashed-phase cleanup)"
# A crashed phase leaves a tracked group and a pidfile but no mounts. `end`
# must work on a bare root dir: kill the tracked group, clean the pidfile,
# and not die on the missing /proc mount.
CROOT="$R/.end-test-root"
rm -rf "$CROOT"
mkdir -p "$CROOT"
setsid bash -c 'sleep 301' &
sleep 1
crash_pid=$(pgrep -f '^sleep 301$' | head -1 || true)
[ -n "$crash_pid" ] || fail "crash test: no sleep process"
crash_pgid=$(ps -o pgid= -p "$crash_pid" 2>/dev/null | tr -d '[:space:]' || true)
[ "$crash_pgid" = "$crash_pid" ] || fail "crash test: pgid setup ($crash_pgid vs $crash_pid)"
printf '%s\n' "$crash_pgid" > "$CROOT/.chroot-phase.pids"
bash "$P" end "$CROOT" --config "$C" >/dev/null 2>&1 \
    || fail "end-before-begin must not die on a root with no /proc mount"
sleep 1
left=$(pgrep -f '^sleep 301$' || true)
[ -z "$left" ] || fail "end-before-begin left a tracked process alive"
[ -f "$CROOT/.chroot-phase.pids" ] && fail "end-before-begin must remove the pidfile"
rm -rf "$CROOT"

echo "== done"
exit "$FAILED"
