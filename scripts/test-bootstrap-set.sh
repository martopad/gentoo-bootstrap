#!/usr/bin/env bash
# Tests for bootstrap-set.sh: the guards, the form-C dedup, the no-op re-run,
# and (when Portage's Python module is importable) that Portage's own set-file
# parser reads the result. Needs no root: everything happens in a temp tree.
set -uo pipefail
S="$(cd "$(dirname "$0")" && pwd)/bootstrap-set.sh"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
FAILED=0
fail() { printf 'FAIL: %s\n' "$*"; FAILED=1; }
pass() { printf ' ok  %s\n' "$*"; }
run()  { "$S" "$@" >/dev/null 2>&1; }

R="$T/root"
SETF="$R/etc/portage/sets/bootstrap"
WS="$R/var/lib/portage/world_sets"
atoms() { grep -vE '^[[:space:]]*(#|$)' "$SETF"; }

# ---- guards: refused with exit 2, nothing written
run; [ $? = 2 ] && pass "no arguments refused" || fail "no arguments"
run "$T/missing" sys-boot/grub; [ $? = 2 ] && pass "missing ROOT refused" || fail "missing ROOT"
run "" sys-boot/grub; [ $? = 2 ] && pass "empty ROOT refused" || fail "empty ROOT"
run / sys-boot/grub; [ $? = 2 ] && pass "host root refused" || fail "host root"
mkdir -p "$R"
run "$R" sys-boot/grub; [ $? = 2 ] && pass "ROOT without etc/portage refused" || fail "no etc/portage"
mkdir -p "$R/etc/portage" "$R/var/lib/portage"
for bad in "" grub @system "#sys-boot/grub" "sys-boot/grub extra" "sys boot/grub" "sys-boot/"; do
  run "$R" sys-fs/xfsprogs "$bad"; rc=$?
  { [ $rc = 2 ] && [ ! -e "$SETF" ] && [ ! -e "$WS" ]; } \
    && pass "bad atom '$bad' refused, nothing written" || fail "bad atom '$bad' (rc $rc)"
done
for good in sys-boot/grub sys-fs/fuse:0 net-libs/nodejs::gentoo ">=sys-kernel/linux-firmware-20260101" "dev-lang/python:3.14" "x11-libs/gtk+:3"; do
  T2="$T/good"; rm -rf "$T2"; mkdir -p "$T2/etc/portage"
  "$S" "$T2" "$good" >/dev/null 2>&1 && pass "atom '$good' accepted" || fail "atom '$good' refused"
done

# ---- first call: header + atoms, @bootstrap recorded, modes 0644
"$S" "$R" sys-kernel/linux-firmware sys-kernel/installkernel sys-kernel/gentoo-kernel-bin >/dev/null || fail "first call"
[ "$(atoms | tr '\n' ' ')" = "sys-kernel/linux-firmware sys-kernel/installkernel sys-kernel/gentoo-kernel-bin " ] \
  && pass "set lists the atoms in order" || fail "set content: $(atoms | tr '\n' ' ')"
head -n 1 "$SETF" | grep -q '^# @bootstrap: TEMPORARY\. Drop this set' && grep -q '^#   emerge --deselect @bootstrap && rm /etc/portage/sets/bootstrap$' "$SETF" \
  && pass "set file header says the set is temporary and how to drop it" || fail "header"
[ "$(cat "$WS")" = "@bootstrap" ] && pass "world_sets records @bootstrap" || fail "world_sets: $(cat "$WS")"
[ "$(stat -c %a "$SETF") $(stat -c %a "$WS") $(stat -c %a "$R/etc/portage/sets")" = "644 644 755" ] \
  && pass "modes 0644/0644, sets dir 0755" || fail "modes"
[ ! -e "$SETF.tmp" ] && [ ! -e "$WS.tmp" ] && pass "no .tmp left behind" || fail ".tmp left"

# ---- second stage: overlap is skipped, new atoms appended after the old ones
"$S" "$R" sys-kernel/installkernel sys-boot/grub >/dev/null || fail "second call"
[ "$(atoms | tr '\n' ' ')" = "sys-kernel/linux-firmware sys-kernel/installkernel sys-kernel/gentoo-kernel-bin sys-boot/grub " ] \
  && pass "overlapping atom not duplicated" || fail "dedup: $(atoms | tr '\n' ' ')"
[ "$(grep -c '^@bootstrap$' "$WS")" = 1 ] && pass "@bootstrap recorded once" || fail "@bootstrap duplicated"

# ---- re-run is a no-op: bytes and mtime unchanged
touch -d '2001-01-01' "$SETF" "$WS"
b1=$(md5sum "$SETF" "$WS")
"$S" "$R" sys-boot/grub sys-kernel/linux-firmware >/dev/null || fail "re-run"
[ "$(md5sum "$SETF" "$WS")" = "$b1" ] && [ "$(stat -c %Y "$SETF")" = "$(date -d 2001-01-01 +%s)" ] \
  && [ "$(stat -c %Y "$WS")" = "$(date -d 2001-01-01 +%s)" ] \
  && pass "re-run leaves both files untouched" || fail "re-run rewrote a file"

# ---- trimmed-line dedup and a last line without a newline
printf '  app-editors/nano  \napp-editors/vim' >> "$SETF"
printf '@lab-base\n@virtualization' > "$WS"
"$S" "$R" app-editors/nano app-editors/vim app-editors/neovim >/dev/null || fail "trim call"
[ "$(grep -c 'app-editors/nano' "$SETF")" = 1 ] && pass "padded line counts as present" || fail "trimmed dedup"
grep -qx 'app-editors/vim' "$SETF" && grep -qx 'app-editors/neovim' "$SETF" \
  && pass "unterminated last line kept, next atom on its own line" || fail "newline handling"
[ "$(tr '\n' ' ' < "$WS")" = "@lab-base @virtualization @bootstrap " ] \
  && pass "other world_sets entries kept" || fail "world_sets: $(tr '\n' ' ' < "$WS")"

# ---- a non-directory sets path is refused
T3="$T/fileset"; mkdir -p "$T3/etc/portage"; : > "$T3/etc/portage/sets"
"$S" "$T3" sys-boot/grub >/dev/null 2>&1; [ $? = 2 ] && pass "sets path as a file refused" || fail "sets file"

# ---- Portage's own parser reads the set (skipped when Portage is absent)
if python3 -c 'import portage' 2>/dev/null; then
  got=$(python3 -I - "$SETF" <<'PY'
import sys
from portage._sets.files import StaticFileSet
s = StaticFileSet(sys.argv[1])
s.load()
print(" ".join(sorted(str(a) for a in s.getAtoms())))
PY
)
  want=$(atoms | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | sort | tr '\n' ' ' | sed 's/ $//')
  [ "$got" = "$want" ] && pass "Portage parses the set ($(echo "$got" | wc -w) atoms)" || fail "Portage parse: '$got' vs '$want'"
else
  echo "skip  Portage parser check (portage module not importable)"
fi

[ $FAILED = 0 ] && echo "bootstrap-set tests passed" || { echo "bootstrap-set tests FAILED"; exit 1; }
