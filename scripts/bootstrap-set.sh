#!/usr/bin/env bash
#
# bootstrap-set.sh — record packages in the target's @bootstrap Portage set
# before the stage that installs them emerges them.
#
# NEW in this migration (no Rust counterpart: the Rust emerges bare atoms,
# which Portage records one by one in /var/lib/portage/world). Every package
# the installer puts down is listed in ONE user set instead, so the target's
# world file stays empty and the base system is a single named unit:
#
#   $ROOT/etc/portage/sets/bootstrap      the atoms, one per line
#   $ROOT/var/lib/portage/world_sets      carries the line `@bootstrap`
#
# The stages then emerge their batch with --oneshot (the atoms never reach
# world); the set is what keeps them selected. Why the script writes
# world_sets itself instead of running `emerge @bootstrap`: each stage keeps
# emerging exactly its own batch, as the Rust does (`emerge @bootstrap` in S6
# would also merge any missing S5 member), and with --oneshot nothing else
# records the set. Recording happens BEFORE the emerge, so a batch that is
# interrupted half-way is already selected when a resumed S4
# `emerge --depclean` runs.
#
# Form C (guarded mutation), both files: an atom / the `@bootstrap` line is
# appended only when no trimmed line already equals it (the same trimmed-line
# dedup the skills use for package.use, make_conf.rs:312). The set file is
# written first: a world_sets entry whose set file is missing makes every
# later emerge fail. Both writes are atomic (.tmp + rename, plan §7 item 8)
# and happen only when the content changes, so a re-run touches nothing.
#
# Usage: bootstrap-set.sh ROOT ATOM...
#   ROOT   host-side mount target of the Gentoo root (e.g. /mnt/gentoo)
#   ATOM   a package atom: category/name, optionally with a version operator,
#          :slot or ::repo (e.g. sys-boot/grub, sys-fs/fuse:0)
#
# Exit: 0 recorded (or already recorded), 2 usage / guard refusal,
#       1 a write failed.

set -euo pipefail

SET=bootstrap

die() { echo "bootstrap-set.sh: $*" >&2; exit 2; }

[ "$#" -ge 2 ] || { echo "usage: $(basename "$0") ROOT ATOM..." >&2; exit 2; }
root=$1; shift

# Guard (MIGRATION-PLAN §7 item 7): an empty, non-directory or host-root ROOT
# would write the set into the install HOST's own /etc/portage.
if [ -z "$root" ] || [ ! -d "$root" ]; then
    die "ROOT '$root' is empty or not a directory"
fi
if [ "$(realpath "$root")" = "/" ]; then
    die "refusing to operate on the host root '/'"
fi
# The target must be an extracted stage3 (S2 marker directory).
[ -d "$root/etc/portage" ] || die "'$root/etc/portage' is missing: is the stage3 extracted (S2)?"

# Validate every atom before writing anything: a set file line that Portage
# cannot parse breaks every later emerge of the set.
atom_re='^[<>=~]{0,2}[A-Za-z0-9][A-Za-z0-9+_.-]*/[A-Za-z0-9_][A-Za-z0-9+_.*-]*(:[A-Za-z0-9+_./*=-]+)?(::[A-Za-z0-9_][A-Za-z0-9_-]*)?$'
for a in "$@"; do
    [[ $a =~ $atom_re ]] || die "not a package atom: '$a'"
done

# append_lines FILE MODE HEADER LINE... : trimmed-line dedup-append, atomic,
# written only when something was appended. HEADER is written when FILE is
# new (empty string = none).
append_lines() {
    local file=$1 mode=$2 header=$3; shift 3
    local tmp="$file.tmp" line changed=0
    if [ -e "$file" ] && [ ! -f "$file" ]; then
        die "'$file' exists and is not a regular file"
    fi
    if [ -f "$file" ]; then
        cat -- "$file" > "$tmp"
        # a last line without a newline would be glued to the first append
        [ -s "$tmp" ] && [ -n "$(tail -c 1 "$tmp")" ] && echo >> "$tmp"
    else
        printf '%s' "$header" > "$tmp"
        changed=1
    fi
    for line in "$@"; do
        if ! awk -v l="$line" '
              { s = $0; sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s) }
              s == l { f = 1; exit }
              END { exit !f }' "$tmp"; then
            printf '%s\n' "$line" >> "$tmp"
            changed=1
        fi
    done
    if [ "$changed" = 1 ]; then
        chmod "$mode" "$tmp"
        mv -f -- "$tmp" "$file"
    else
        rm -f -- "$tmp"
    fi
    return 0
}

setdir="$root/etc/portage/sets"
if [ -e "$setdir" ] && [ ! -d "$setdir" ]; then
    die "'$setdir' exists and is not a directory"
fi
mkdir -p -m 0755 "$setdir" "$root/var/lib/portage"

header="# @$SET: TEMPORARY. Drop this set once the machine is configured for its use.
#
# gentoo-bootstrap installed these packages (the base system) and recorded them
# here instead of in the world file (written by scripts/bootstrap-set.sh). The
# set only holds them until the machine's own configuration selects what it
# needs: keeping it afterwards is not intended, and no tool needs the set.
#
# Drop it once your own sets are recorded (\`emerge --noreplace @<yours>\`):
#   emerge --deselect @$SET && rm /etc/portage/sets/$SET
# Not before: with nothing else selecting them, a depclean would remove the
# kernel, GRUB and NetworkManager. After dropping it, read \`emerge -pc\` before
# any depclean: what it lists is not covered by your sets.
"

append_lines "$setdir/$SET" 0644 "$header" "$@" || exit 1
append_lines "$root/var/lib/portage/world_sets" 0644 "" "@$SET" || exit 1

echo "bootstrap-set: @$SET holds $(grep -cvE '^[[:space:]]*(#|$)' "$setdir/$SET") atoms, recorded in world_sets ($*)"
