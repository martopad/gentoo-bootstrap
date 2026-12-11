#!/usr/bin/env bash
#
# clean-mounts.sh — detach the stale mounts left by a previous (crashed)
# run, before the next stage re-attaches the disk.
#
# Port of server-setup-live/src/lib.rs::force_unmount_previous_mounts
# (lib.rs:199-207), extended per MIGRATION-PLAN.md §4:
#
#   1. `umount -l {root}/efi` in a loop until it fails     (lib.rs:204)
#   2. `umount -l {root}/{dev,proc,sys,run}` in a loop     (EXTENSION —
#      each until it fails, same loop pattern as step 1)
#   3. `umount -l {root}` once, error ignored              (lib.rs:205)
#   4. `udevadm settle`, error ignored                     (lib.rs:206)
#
# Why the extension: the Rust loop only handles `efi` + `root` and relies
# on the lazy root unmount to take the in-chroot pseudo submounts with it
# (lib.rs:197-198 comment). Whether `umount -l` detaches nested pseudo
# submounts is unverified (MIGRATION-PLAN.md §10, Tier 1), so this script
# detaches them explicitly, in LIFO order: ESP first (it stacks on the
# host mount point), then dev/proc/sys/run, then root.
#
# A clean state has nothing to unmount: every `umount` failure is
# expected and ignored, exactly as in the Rust (`runner.run(...).is_ok()`
# loop condition, `let _ =` discards).
#
# Usage: clean-mounts.sh ROOT
#   ROOT   host-side mount target of the Gentoo root (e.g. /mnt/gentoo)

set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
    echo "clean-mounts.sh: must be run as root (lib.rs:54-58)" >&2
    exit 1
fi

if [ "$#" -ne 1 ]; then
    echo "usage: $(basename "$0") ROOT" >&2
    exit 2
fi

root=$1

# Guard (MIGRATION-PLAN §7): an empty or non-directory ROOT must never reach
# the umount loops — `"$root/$pseudo"` with an empty root expands to the
# host's own /dev, /proc, /sys, /run. Mirror stage3-fetch.sh's root check.
if [ -z "$root" ] || [ ! -d "$root" ]; then
    echo "clean-mounts.sh: ROOT '$root' is empty or not a directory" >&2
    exit 2
fi
# Refuse the host root itself (a mis-specified ROOT must not resolve to '/').
if [ "$(realpath "$root")" = "/" ]; then
    echo "clean-mounts.sh: refusing to operate on the host root '/'" >&2
    exit 2
fi

efi="$root/efi"

# 1. ESP layers. In-chroot ESP mounts share the host's mount namespace and
#    stack on top of the host-side mount point, so a crashed previous run
#    can leave several layers on {root}/efi. Keep unmounting until the
#    path is no longer a mount point: `umount` reports an error once
#    nothing is left, which ends the loop.
#    (lib.rs:204: `while runner.run(&["umount", "-l", efi_target], None).is_ok() {}`)
while umount -l "$efi"; do
    :
done

# 2. Pseudo submounts (extension beyond the Rust loop, MIGRATION-PLAN.md
#    §4): a chroot phase mounts dev/proc/sys/run inside the root; a
#    crashed run leaves them attached. Detach each explicitly, looping
#    until the path is no longer a mount point — the same pattern as the
#    ESP above, since repeated chroot phases stack layers the same way.
for pseudo in dev proc sys run; do
    while umount -l "$root/$pseudo"; do
        :
    done
done

# 3. Root mount: lazy, exactly once. The "not mounted" failure is
#    expected on a clean state and ignored, as in the Rust
#    (lib.rs:205: `let _ = runner.run(&["umount", "-l", root_target], None);`).
umount -l "$root" || true

# 4. Settle udev so device-node state is consistent before the next stage
#    re-mounts (lib.rs:206: `let _ = runner.run(&["udevadm", "settle"], None);`).
udevadm settle || true

echo "clean-mounts: $root is free of stale mounts (efi + dev/proc/sys/run detached, udev settled)"
