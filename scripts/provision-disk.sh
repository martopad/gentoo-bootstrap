#!/usr/bin/env bash
#
# provision-disk.sh — the disk-provisioning safety floor.
#
# Two subcommands, ported from the two Rust host-side sequences:
#
#   provision  the destructive path (GPT partitioning + LVM + mkfs + mounts),
#              gated: device-identity assert -> populated probe/refusal ->
#              --force confirmation -> forced wipe_old -> re-provision.
#              Port of server-setup-live/src/lib.rs::run_lvm_sequence
#              (lib.rs:239-366), the flat run_flat_sequence (lib.rs:370-435),
#              and their callees in partitioner.rs / lvm.rs / fs_provisioner.rs
#              / disk.rs.
#
#   attach     mount-only for an already-provisioned disk (no partitioning,
#              no mkfs): vgchange -ay -> udevadm settle -> verify LVs ->
#              blkid probes -> idempotent swap activation -> host mounts.
#              Port of lib.rs::attach_lvm (lib.rs:451-536) and, for a flat
#              layout, lib.rs::attach_flat (lib.rs:545-600).
#
# Usage:
#   provision-disk.sh provision --config FILE --target DEV [--force]
#     --config FILE   NOML config (config/example.noml format).
#     --target DEV    device to provision (or set TARGET_DEV); REQUIRED — the
#                     gate compares it to the config's PRIMARY_DRIVE exactly.
#     --force         allow re-provisioning a populated disk; echoes the exact
#                     device, requires the device path typed back, runs the
#                     forced wipe_old (swapoff -> probe-gated vgremove/pvremove).
#
#   provision-disk.sh attach --config FILE [--target DEV]
#     Mount-only. DEV, when supplied (or via TARGET_DEV), must equal the
#     config's PRIMARY_DRIVE.
#
# The workflow runs natively on the target as root (MIGRATION-PLAN.md §0);
# every probe here (`blkid`, `lvs`, `stat`, `/proc/meminfo`, `/proc/mounts`)
# assumes that. A failed command exits non-zero (stop + escalate); this is a
# deterministic helper, not a best-effort reporter.

set -euo pipefail

CONFIG_FILE=""
TARGET_DEV=""
FORCE=0
SUBCOMMAND=""
FLAT_CONF=""
LVM_PRESENT=0
PART_COUNT=0
ROOT_SIZE_BYTES=""

# Config values (populated by load_config).
CFG_PRIMARY_DRIVE=""
CFG_ROOT=""
CFG_VG=""
CFG_SWAP_LV=""
CFG_ROOT_LV=""
CFG_SWAP_SIZE_STR=""
CFG_SWAP_SIZE_BYTES=0
CFG_ROOT_FS=""
CFG_PV_UUID=""
CFG_EFI_UUID=""
SWAP_SIZE_BYTES=0

P_LABEL=()
P_SIZE_STR=()
P_SIZE_BYTES=()
P_UUID=()
P_TYPE=()
P_FS=()
P_SGDISK_CODE=()

log() {
    printf 'provision-disk: %s\n' "$*"
}

warn() {
    printf 'provision-disk: WARNING: %s\n' "$*" >&2
}

die() {
    printf 'provision-disk: ERROR: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<'EOF'
Usage:
  provision-disk.sh provision --config FILE --target DEV [--force]
  provision-disk.sh attach --config FILE [--target DEV]

  provision  Destructive: device-identity gate, populated-refusal (unless
             --force), forced wipe_old, then GPT/LVM/flat provisioning + mkfs
             + host mounts. --target (or TARGET_DEV) is REQUIRED.
  attach     Mount-only for an already-provisioned disk: vgchange -ay,
             udevadm settle, LVS verify, blkid probes, swap activation, mounts.

  --config FILE  NOML config file (config/example.noml format).
  --target DEV   Target block device; must equal the config's PRIMARY_DRIVE.
  --force        Allow re-provisioning a populated disk. The exact device
                 path must be typed back to confirm.
EOF
}

cleanup() {
    if [ -n "${FLAT_CONF:-}" ] && [ -f "$FLAT_CONF" ]; then
        rm -f "$FLAT_CONF"
    fi
}
trap cleanup EXIT

require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        die "must be run as root (Rust: lib.rs:54-58)"
    fi
}

# ---------------------------------------------------------------------------
# Config parsing. The NOML subset used by config/*.noml: top-level scalars,
# [[PARTITIONS]] array entries, and the optional [LVM] table. Values are
# quoted strings or bare true/false/numbers. We emit one tab-separated
# "<section>:<key>\t<value>" line per key; a [[PARTITIONS]] entry i becomes
# section "p<i>" (0-based index, matching the Rust vector order).
# ---------------------------------------------------------------------------
parse_config() {
    local file=$1
    [ -f "$file" ] || die "config file '$file' not found"
    FLAT_CONF=$(mktemp) || die "cannot create temporary file"

    awk '
        function trim(s) { sub(/^[ \t\r]+/, "", s); sub(/[ \t\r]+$/, "", s); return s }
        function strip_comment(s,   i, c, quoted, out) {
            quoted = 0
            out = ""
            for (i = 1; i <= length(s); i++) {
                c = substr(s, i, 1)
                if (c == "\"") { quoted = 1 - quoted }
                if (c == "#" && quoted == 0) { break }
                out = out c
            }
            return out
        }
        BEGIN { section = "top"; partidx = -1 }
        {
            line = trim(strip_comment($0))
            if (line == "") { next }
            if (line == "[[PARTITIONS]]") {
                partidx = partidx + 1
                section = "p" partidx
                next
            }
            if (line == "[LVM]") { section = "lvm"; next }
            if (line ~ /^\[\[.*\]\]$/) { section = "unknown"; next }
            if (line ~ /^\[[A-Za-z0-9_-]+\]$/) {
                section = tolower(substr(line, 2, length(line) - 2))
                next
            }
            eq = index(line, "=")
            if (eq == 0) { next }
            key = trim(substr(line, 1, eq - 1))
            val = trim(substr(line, eq + 1))
            if (substr(val, 1, 1) == "\"") {
                rest = substr(val, 2)
                qpos = index(rest, "\"")
                if (qpos == 0) {
                    val = ""
                } else {
                    val = substr(rest, 1, qpos - 1)
                }
            } else {
                sub(/[ \t].*$/, "", val)
            }
            val = trim(val)
            print section ":" key "\t" val
        }
    ' "$file" > "$FLAT_CONF" || die "failed to parse config '$file'"
}

# getval <section> <key> — prints the value, returns non-zero when absent.
getval() {
    local section=$1
    local key=$2
    awk -F '\t' -v want="$section:$key" '
        $1 == want { print $2; found = 1; exit }
        END { exit !found }
    ' "$FLAT_CONF"
}

getval_opt() {
    local section=$1
    local key=$2
    getval "$section" "$key" || true
}

trim() {
    local s=$1
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

# parse_size_to_bytes "10G" -> bytes. Port of config.rs::parse_size_to_bytes
# (config.rs:786-830): trailing B/b stripped, K/M/G/T are binary multipliers,
# no suffix (or B) means bytes. Empty/invalid is fatal.
# NOTE: intentionally STRICTER than the Rust — the regex rejects interior
# whitespace (e.g. "100 M"); the Rust accepts it. Fail-closed direction; do not
# "fix" back to a mismatch.
parse_size_to_bytes() {
    local s=$1
    local num unit mult
    s=$(trim "$s")
    [ -n "$s" ] || return 1
    if [[ $s =~ ^([0-9]+)([A-Za-z]*)$ ]]; then
        num=${BASH_REMATCH[1]}
        unit=${BASH_REMATCH[2]}
    else
        return 1
    fi
    while [[ $unit == *[Bb] ]]; do
        unit=${unit%[Bb]}
    done
    unit=${unit^^}
    case $unit in
        K) mult=1024 ;;
        M) mult=1048576 ;;
        G) mult=1073741824 ;;
        T) mult=1099511627776 ;;
        B | "") mult=1 ;;
        *) return 1 ;;
    esac
    printf '%s' "$((10#$num * mult))"
}

# format_lv_size <bytes> — port of lvm.rs::format_lv_size (lvm.rs:484-497):
# whole GiB -> "NG", else whole MiB -> "NM", else whole KiB -> "NK", else
# raw bytes. Used as the `lvcreate -L` value.
format_lv_size() {
    local bytes=$1
    local gib=1073741824 mib=1048576 kib=1024
    if ((bytes >= gib && bytes % gib == 0)); then
        printf '%sG' "$((bytes / gib))"
    elif ((bytes >= mib && bytes % mib == 0)); then
        printf '%sM' "$((bytes / mib))"
    elif ((bytes >= kib && bytes % kib == 0)); then
        printf '%sK' "$((bytes / kib))"
    else
        printf '%s' "$bytes"
    fi
}

# auto_swap_size — port of lvm.rs::auto_swap_size (lvm.rs:537-560): MemTotal
# rounded UP to whole GiB; < 8 GiB RAM -> 4 GiB (the handbook default);
# >= 8 GiB -> clamp [8,16] GiB; probe failure -> 4 GiB fallback (C5).
auto_swap_size() {
    local kb ram_gib
    local fallback=4294967296
    local gib=1073741824
    kb=$(awk '/^MemTotal:/ { print $2; exit }' /proc/meminfo 2>/dev/null || true)
    if [ -z "$kb" ] || ! [[ $kb =~ ^[0-9]+$ ]]; then
        warn "could not read MemTotal from /proc/meminfo; falling back to 4G swap LV (lvm.rs:542-548)"
        printf '%s' "$fallback"
        return 0
    fi
    ram_gib=$(((10#$kb + 1048576 - 1) / 1048576))
    if ((ram_gib < 8)); then
        printf '%s' "$fallback"
    else
        if ((ram_gib > 16)); then
            ram_gib=16
        fi
        printf '%s' "$((ram_gib * gib))"
    fi
}

# parse_lv_size <lvs size column> — port of lvm.rs::parse_lv_size
# (lvm.rs:562-594): e.g. "4.00 g" / "4.00g" -> bytes. Returns non-zero when
# the column is unparseable (the Rust returns None, which skips the ext4
# `-T small` heuristic).
parse_lv_size() {
    awk -v raw="$1" 'BEGIN {
        gsub(/^[ \t]+/, "", raw); gsub(/[ \t]+$/, "", raw)
        num = raw
        sub(/[^0-9.].*$/, "", num)
        if (num == "") { exit 1 }
        unit = substr(raw, length(num) + 1)
        gsub(/[ \t]/, "", unit)
        unit = tolower(unit)
        mult = 1
        if (unit == "k") { mult = 1024 }
        else if (unit == "m") { mult = 1048576 }
        else if (unit == "g") { mult = 1073741824 }
        else if (unit == "t") { mult = 1099511627776 }
        n = split(num, p, ".")
        intpart = p[1] + 0
        frac = 0
        if (n > 1) {
            fs = substr(p[2], 1, 2)
            if (fs != "") {
                frac = fs + 0
                if (length(fs) == 1) { frac = frac * 10 }
            }
        }
        printf "%d", (intpart * 100 + frac) * mult / 100
    }'
}

# ---------------------------------------------------------------------------
# Config loading + validation (mirrors config.rs validation).
# ---------------------------------------------------------------------------
load_config() {
    local i role fs uuid_re

    LVM_PRESENT=0
    PART_COUNT=0
    parse_config "$CONFIG_FILE"

    CFG_PRIMARY_DRIVE=$(getval top PRIMARY_DRIVE || true)
    CFG_ROOT=$(getval top ARGPY || true)
    [ -n "$CFG_PRIMARY_DRIVE" ] || die "config is missing PRIMARY_DRIVE"
    [ -n "$CFG_ROOT" ] || die "config is missing ARGPY (the host-side mount target)"
    [[ $CFG_PRIMARY_DRIVE == /dev/* ]] || die "PRIMARY_DRIVE '$CFG_PRIMARY_DRIVE' must start with /dev/ (config.rs:70-77)"

    PART_COUNT=$(awk -F '\t' '$1 ~ /^p[0-9]+:label$/ { n++ } END { print n + 0 }' "$FLAT_CONF")
    ((PART_COUNT > 0)) || die "config has no [[PARTITIONS]] entries"

    if awk -F '\t' '/^lvm:/ { found = 1 } END { exit !found }' "$FLAT_CONF"; then
        LVM_PRESENT=1
    fi

    P_LABEL=()
    P_SIZE_STR=()
    P_SIZE_BYTES=()
    P_UUID=()
    P_TYPE=()
    P_FS=()
    P_SGDISK_CODE=()

    uuid_re='^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'

    for ((i = 0; i < PART_COUNT; i++)); do
        P_LABEL[i]=$(getval_opt "p$i" label)
        P_SIZE_STR[i]=$(getval_opt "p$i" size)
        P_UUID[i]=$(getval_opt "p$i" uuid)
        P_TYPE[i]=$(getval_opt "p$i" type)
        P_FS[i]=$(getval_opt "p$i" filesystem)

        [ -n "${P_LABEL[i]}" ] || die "partition $i is missing label"
        [ -n "${P_SIZE_STR[i]}" ] || die "partition $i is missing size"
        [ -n "${P_UUID[i]}" ] || die "partition $i is missing uuid"
        [ -n "${P_TYPE[i]}" ] || die "partition $i is missing type"
        [ -n "${P_FS[i]}" ] || die "partition $i is missing filesystem"

        # Rust's FromStr impls are case-insensitive (config.rs:413-424,
        # config.rs:429-438, config.rs:28-60).
        P_LABEL[i]=${P_LABEL[i],,}
        P_TYPE[i]=${P_TYPE[i],,}
        P_FS[i]=${P_FS[i],,}

        [[ ${P_UUID[i]} =~ $uuid_re ]] || die "partition $i has an invalid uuid '${P_UUID[i]}'"
        # uuid::Uuid normalizes to lowercase hyphenated; sgdisk and the
        # facts fallback use that exact case (config.rs:539-551, facts.rs:90-98).
        P_UUID[i]=${P_UUID[i],,}

        role=${P_LABEL[i]}
        fs=${P_FS[i]}
        case "$role" in
            efi)
                [ "$fs" = "vfat" ] || die "partition $i: efi must use vfat (config.rs:140-152)"
                ;;
            swap)
                [ "$fs" = "swap" ] || die "partition $i: swap must use swap filesystem (config.rs:140-152)"
                ;;
            root | data | home)
                case "$fs" in
                    ext4 | xfs | btrfs) ;;
                    *) die "partition $i: root/data/home must use ext4, xfs or btrfs (config.rs:140-152)" ;;
                esac
                ;;
            lvm)
                [ "$fs" = "none" ] || die "partition $i: the lvm PV partition must use filesystem 'none' (config.rs:140-152)"
                ;;
            *)
                die "partition $i: invalid partition role '$role' (config.rs:413-424)"
                ;;
        esac

        # sgdisk type code namespace (config.rs:429-438).
        case "${P_TYPE[i]}" in
            efi) P_SGDISK_CODE[i]="ef00" ;;
            swap) P_SGDISK_CODE[i]="8200" ;;
            linux) P_SGDISK_CODE[i]="8300" ;;
            lvm) P_SGDISK_CODE[i]="8e00" ;;
            *) die "partition $i: invalid partition type '${P_TYPE[i]}' (config.rs:429-438)" ;;
        esac

        P_SIZE_BYTES[i]=$(parse_size_to_bytes "${P_SIZE_STR[i]}") || die "partition $i: invalid size '${P_SIZE_STR[i]}'"
        if ((P_SIZE_BYTES[i] == 0)); then
            ((i == PART_COUNT - 1)) || die "partition $i: size 0 is only valid for the last partition (config.rs:217-244)"
        elif ((P_SIZE_BYTES[i] < 1048576)); then
            die "partition $i: size must be at least 1MB (config.rs:217-244)"
        fi
    done

    if ((LVM_PRESENT)); then
        # LVM layout: PARTITIONS must be exactly [efi, lvm] (config.rs:246-258).
        [ "$PART_COUNT" -eq 2 ] || die "LVM mode PARTITIONS must be exactly [efi, lvm], found $PART_COUNT entries (config.rs:246-258)"
        [ "${P_LABEL[0]}" = "efi" ] || die "LVM mode PARTITIONS[0] must be 'efi', found '${P_LABEL[0]}' (config.rs:246-258)"
        [ "${P_LABEL[1]}" = "lvm" ] || die "LVM mode PARTITIONS[1] must be 'lvm', found '${P_LABEL[1]}' (config.rs:246-258)"
        [ "${P_TYPE[1]}" = "lvm" ] || die "LVM mode PARTITIONS[1] type must be 'lvm' (sgdisk 8e00), found '${P_TYPE[1]}'"

        CFG_VG=$(getval lvm volume_group || true)
        CFG_SWAP_LV=$(getval lvm swap_lv || true)
        CFG_ROOT_LV=$(getval lvm root_lv || true)
        CFG_SWAP_SIZE_STR=$(getval lvm swap_size || true)
        CFG_ROOT_FS=$(getval lvm root_filesystem || true)
        CFG_ROOT_FS=${CFG_ROOT_FS,,}
        CFG_PV_UUID=$(getval_opt lvm pv_uuid)

        [ -n "$CFG_VG" ] || die "[LVM] is missing volume_group"
        [[ $CFG_VG =~ ^[A-Za-z0-9_-]+$ ]] || die "[LVM] volume_group '$CFG_VG' must match ^[a-zA-Z0-9_-]+$ (config.rs:260-264)"
        [ -n "$CFG_SWAP_LV" ] || die "[LVM] is missing swap_lv"
        [ -n "$CFG_ROOT_LV" ] || die "[LVM] is missing root_lv"
        [ "$CFG_SWAP_LV" != "$CFG_ROOT_LV" ] || die "[LVM] swap_lv must differ from root_lv (config.rs:265-273)"

        if [ -z "$CFG_SWAP_SIZE_STR" ]; then
            die "[LVM] is missing swap_size"
        fi
        if [[ ${CFG_SWAP_SIZE_STR,,} == "auto" ]]; then
            CFG_SWAP_SIZE_BYTES=4294967296
            SWAP_SIZE_BYTES=$(auto_swap_size)
        else
            CFG_SWAP_SIZE_BYTES=$(parse_size_to_bytes "$CFG_SWAP_SIZE_STR") || die "[LVM] invalid swap_size '$CFG_SWAP_SIZE_STR'"
            ((CFG_SWAP_SIZE_BYTES >= 1048576)) || die "[LVM] swap_size must be at least 1MB (config.rs:274-280)"
            SWAP_SIZE_BYTES=$CFG_SWAP_SIZE_BYTES
        fi

        case "$CFG_ROOT_FS" in
            ext4 | xfs | btrfs) ;;
            *) die "[LVM] root_filesystem '$CFG_ROOT_FS' is not supported; use ext4, xfs, or btrfs (config.rs:281-287)" ;;
        esac

        if [ -n "$CFG_PV_UUID" ]; then
            [[ $CFG_PV_UUID =~ $uuid_re ]] || die "[LVM] pv_uuid '$CFG_PV_UUID' is not a valid UUID"
            CFG_PV_UUID=${CFG_PV_UUID,,}
        fi

        # Record the ESP's config UUID for the blkid-PARTUUID fallback
        # (facts.rs:84-98 / facts.rs:148-160).
        CFG_EFI_UUID="${P_UUID[0]}"
    else
        # Flat layout: the Rust DiskDriver requires exactly [efi, swap, root]
        # in order (disk.rs:29-48); data/home/lvm are rejected by the
        # validator (config.rs:320-337).
        [ "$PART_COUNT" -eq 3 ] || die "flat layout PARTITIONS must be exactly [efi, swap, root], found $PART_COUNT entries (disk.rs:29-48)"
        [ "${P_LABEL[0]}" = "efi" ] || die "flat layout PARTITIONS[0] must be 'efi', found '${P_LABEL[0]}' (disk.rs:29-48)"
        [ "${P_LABEL[1]}" = "swap" ] || die "flat layout PARTITIONS[1] must be 'swap', found '${P_LABEL[1]}' (disk.rs:29-48)"
        [ "${P_LABEL[2]}" = "root" ] || die "flat layout PARTITIONS[2] must be 'root', found '${P_LABEL[2]}' (disk.rs:29-48)"
        CFG_EFI_UUID="${P_UUID[0]}"
    fi
}

# ---------------------------------------------------------------------------
# Shared helpers.
# ---------------------------------------------------------------------------

# get_partition_path <dev> <1-based number> — lib.rs:75-81:
# nvme/loop devices use "<dev>p<N>"; everything else "<dev><N>".
get_partition_path() {
    local dev=$1
    local num=$2
    case "$dev" in
        *nvme* | *loop*) printf '%s' "${dev}p${num}" ;;
        *) printf '%s' "${dev}${num}" ;;
    esac
}

# count_partitions — port of partitioner.rs::count_partitions
# (partitioner.rs:16-38): after a header line containing "Number", count
# lines whose first non-space character is a digit. A blank disk has no
# header and reports 0.
count_partitions() {
    awk '
        !found_header && /Number/ { found_header = 1; next }
        found_header && /^[[:space:]]*[0-9]/ { count++ }
        END { print count + 0 }
    '
}

# probe_existing_populated <dev> — returns 0 when the disk carries existing
# partitions/content, 1 when it looks empty. Ports the pre-flight probe
# (partitioner.rs:107-123, disk.rs:56-70) and adds the blkid content probe
# required by MIGRATION-PLAN.md §4: `sgdisk --print` for a GPT with
# partitions, `blkid -p` for a whole-disk signature, and a filtered global
# `blkid` scan for filesystem signatures on the target's partitions.
# A failing `sgdisk --print` is "no GPT yet", not a hard error
# (partitioner.rs:88-91): blank disks exit non-zero and are treated as empty.
probe_existing_populated() {
    local dev=$1
    local out count found=0 list

    out=$(sgdisk --print "$dev" 2>&1 || true)
    count=$(printf '%s\n' "$out" | count_partitions)
    if ((count > 0)); then
        log "probe: sgdisk --print reports $count existing partition(s) on $dev"
        found=1
    fi

    if blkid -p "$dev" >/dev/null 2>&1; then
        log "probe: blkid -p reports a whole-disk signature on $dev"
        found=1
    fi

    # Safety extension beyond the two plan-named probes: `sgdisk --print`
    # cannot see MBR partitions and `blkid` ignores raw (unformatted)
    # partitions. A kernel-visible partition child means the disk is not
    # empty, so refuse it (conservative: a mistaken wipe is unrecoverable).
    list=$(lsblk -rno NAME,TYPE "$dev" 2>/dev/null || true)
    if awk '$2 == "part" { hit = 1 } END { exit !hit }' <<< "$list"; then
        log "probe: lsblk reports a partition child on $dev"
        found=1
    fi

    list=$(blkid 2>/dev/null || true)
    if awk -v dev="$dev" '
        BEGIN {
            # Device naming: nvme/loop/mmcblk append "p<N>" to partition
            # names; sd/vd/hd-style disks append "<N>". Match only the
            # target device partition children (so /dev/loop1 does not
            # match /dev/loop10, and /dev/sda matches /dev/sda10).
            pstyle = (dev ~ /nvme|loop|mmcblk/)
        }
        {
            d = $1
            sub(/:$/, "", d)
            if (d == dev) { hit = 1; next }
            if (index(d, dev) == 1) {
                rem = substr(d, length(dev) + 1)
                if (pstyle) {
                    if (rem ~ /^p[0-9]+$/) { hit = 1 }
                } else {
                    if (rem ~ /^[0-9]+$/) { hit = 1 }
                }
            }
        }
        END { exit !hit }
    ' <<< "$list"; then
        log "probe: blkid reports filesystem content on $dev or one of its partitions"
        found=1
    fi

    if ((found)); then
        return 0
    fi
    return 1
}

# cleanup_previous_mounts — the Rust --force pre-step (lib.rs:116-120 ->
# lib.rs:199-207): unmount ESP layers at {root}/efi until nothing is left,
# then the root mount once, then settle udev. Errors are expected on a clean
# state and ignored (the Rust `while ... .is_ok()` / `let _ =`).
cleanup_previous_mounts() {
    local efi_target="$CFG_ROOT/efi"
    while umount -l "$efi_target" 2>/dev/null; do
        :
    done
    umount -l "$CFG_ROOT" 2>/dev/null || true
    udevadm settle 2>/dev/null || true
}

# format_root_device <device> <ext4|xfs|btrfs> [size_bytes]
# Port of fs_provisioner.rs::build_mkfs_root_args (fs_provisioner.rs:176-203):
# ext4 gets `-T small` only when a known size is below the 8 GiB threshold
# (fs_provisioner.rs:11, :182-190); xfs/btrfs are `-f` passthrough.
format_root_device() {
    local device=$1
    local fs=$2
    local size=${3:-}
    local -a args=()
    case "$fs" in
        ext4)
            args=(mkfs.ext4)
            if [ -n "$size" ] && ((size < 8589934592)); then
                args+=(-T small)
            fi
            args+=("$device")
            ;;
        xfs)
            args=(mkfs.xfs -f "$device")
            ;;
        btrfs)
            args=(mkfs.btrfs -f "$device")
            ;;
        *)
            die "unsupported root filesystem '$fs'"
            ;;
    esac
    "${args[@]}" || die "mkfs for root device '$device' failed"
}

# activate_swap — port of lvm.rs::activate_swap (lvm.rs:392-429). The
# `swapon --show` kernel name for an LVM swap LV is the dm node, not the
# LVM path, so resolve with `readlink -f` and compare both namings;
# skip when already active, else `swapon <device>`.
activate_swap() {
    local device=$1
    local resolved out
    resolved=$(readlink -f "$device" 2>/dev/null || true)
    if [ -z "$resolved" ]; then
        resolved=$device
    fi
    out=$(swapon --show --noheadings 2>/dev/null || true)
    if awk -v a="$device" -v b="$resolved" '
        $1 == a || $1 == b { found = 1 }
        END { exit !found }
    ' <<< "$out"; then
        log "$device is already active as swap; skipping swapon (lvm.rs:421-424)"
        return 0
    fi
    swapon "$device" || die "swapon '$device' failed (lvm.rs:425-428)"
}

# probe_blkid_uuid <device> — port of lib.rs:673-701: only a successful
# `blkid -s UUID -o value <dev>` with non-empty stdout yields a value.
probe_blkid_uuid() {
    local device=$1
    local out
    if out=$(blkid -s UUID -o value "$device" 2>/dev/null); then
        out=$(trim "$out")
        if [ -n "$out" ]; then
            printf '%s' "$out"
            return 0
        fi
    fi
    return 1
}

# probe_blkid_partuuid <device> — port of lib.rs:714-750. The case returned
# here is the exact case the target udev renders in /dev/disk/by-partuuid.
probe_blkid_partuuid() {
    local device=$1
    local out
    if out=$(blkid -s PARTUUID -o value "$device" 2>/dev/null); then
        out=$(trim "$out")
        if [ -n "$out" ]; then
            printf '%s' "$out"
            return 0
        fi
    fi
    return 1
}

# probe_facts <root_device> <efi_device> — the read-only blkid probes run
# after formatting (lib.rs:337-340, :496-504) / before attach mounts. Sets
# ROOT_FS_UUID and EFI_PARTUUID; when the ESP PARTUUID probe is empty it
# falls back to the config's uuid verbatim (facts.rs:84-98, never uppercase).
ROOT_FS_UUID=""
EFI_PARTUUID=""
probe_facts() {
    local root_device=$1
    local efi_device=$2
    ROOT_FS_UUID=$(probe_blkid_uuid "$root_device" || true)
    if [ -z "$ROOT_FS_UUID" ]; then
        warn "root filesystem UUID probe returned nothing on $root_device (facts.rs:6-9 leaves it absent)"
    fi
    EFI_PARTUUID=$(probe_blkid_partuuid "$efi_device" || true)
    if [ -z "$EFI_PARTUUID" ]; then
        EFI_PARTUUID=$CFG_EFI_UUID
        warn "ESP PARTUUID probe returned nothing on $efi_device; falling back to config uuid $EFI_PARTUUID (facts.rs:84-98)"
    fi
    log "root_fs_uuid=${ROOT_FS_UUID:-<none>}"
    log "efi_partuuid=$EFI_PARTUUID"
}

# mount_root_and_esp <root_dev> <efi_dev> — port of mount.rs::Mount::new
# (mount.rs:27-60: create_dir_all(target) then `mount device target`) and
# the LIFO order root-then-ESP used by both sequences
# (lib.rs:342-359, :511-529).
mount_root_and_esp() {
    local root_device=$1
    local efi_device=$2
    mkdir -p "$CFG_ROOT"
    # Form-A "already mounted" probe: a re-attach (resume) finds the mounts
    # still present; mounting again would stack a duplicate entry. The Rust
    # attach_lvm (lib.rs:511-529) mounts unconditionally — this probe is a
    # migration value-add that makes the attach path idempotent.
    if mountpoint -q "$CFG_ROOT"; then
        log "root already mounted at $CFG_ROOT; skipping mount (idempotent re-attach)"
    else
        mount "$root_device" "$CFG_ROOT" || die "mount '$root_device' -> '$CFG_ROOT' failed"
    fi
    mkdir -p "$CFG_ROOT/efi"
    if mountpoint -q "$CFG_ROOT/efi"; then
        log "ESP already mounted at $CFG_ROOT/efi; skipping mount (idempotent re-attach)"
    else
        mount "$efi_device" "$CFG_ROOT/efi" || die "mount '$efi_device' -> '$CFG_ROOT/efi' failed"
    fi
    log "mounted root $root_device -> $CFG_ROOT and ESP $efi_device -> $CFG_ROOT/efi"
}

# stat_lv_nodes <swap_dev> <root_dev> — lib.rs:321-335 / :481-494. The LV
# device nodes must exist before mounting.
stat_lv_nodes() {
    local swap_device=$1
    local root_device=$2
    stat "$swap_device" >/dev/null || die "LV device node $swap_device is missing — LVM provisioning/activation did not produce it (lib.rs:321-335)"
    stat "$root_device" >/dev/null || die "LV device node $root_device is missing — LVM provisioning/activation did not produce it (lib.rs:321-335)"
}

# verify_lvs — port of lvm.rs::verify (lvm.rs:322-374): run
# `lvm lvs <vg> -o lv_name,lv_size --noheadings`; the command must succeed
# and both the swap and root LVs must be present. Sets ROOT_SIZE_BYTES from
# the root LV's size column (None/unparseable skips the ext4 `-T small`
# heuristic, fs_provisioner.rs:149-150).
verify_lvs() {
    local out root_size_raw
    if ! out=$(lvm lvs "$CFG_VG" -o lv_name,lv_size --noheadings 2>&1); then
        die "VG '$CFG_VG' is not LVM-provisioned (lvs failed: $out) (lvm.rs:338-344)"
    fi
    if ! awk -v n="$CFG_SWAP_LV" '$1 == n { found = 1 } END { exit !found }' <<< "$out"; then
        die "LV '$CFG_SWAP_LV' not found in VG '$CFG_VG'; diagnose with lvm vgdisplay $CFG_VG / lvs (lvm.rs:364-371)"
    fi
    if ! awk -v n="$CFG_ROOT_LV" '$1 == n { found = 1 } END { exit !found }' <<< "$out"; then
        die "LV '$CFG_ROOT_LV' not found in VG '$CFG_VG'; diagnose with lvm vgdisplay $CFG_VG / lvs (lvm.rs:364-371)"
    fi
    root_size_raw=$(awk -v n="$CFG_ROOT_LV" '$1 == n { $1 = ""; sub(/^[ \t]+/, "", $0); print; exit }' <<< "$out")
    ROOT_SIZE_BYTES=$(parse_lv_size "$root_size_raw" || true)
}

# ---------------------------------------------------------------------------
# LVM provisioning + formatting (provision body).
# ---------------------------------------------------------------------------

# precheck_tools — port of lvm.rs::precheck_tools (lvm.rs:61-70).
precheck_tools() {
    local tool
    # `lvm` is added (beyond the Rust's pvcreate/vgcreate/lvcreate) because the
    # wipe_old probe (`lvm vgdisplay`) and verify_lvs (`lvm lvs`) use it — a
    # missing `lvm` would otherwise make the probe fail and be read as "absent".
    for tool in pvcreate vgcreate lvcreate lvm; do
        which "$tool" >/dev/null 2>&1 || die "LVM tool '$tool' is not available (install sys-fs/lvm2) (lvm.rs:61-70)"
    done
}

# wipe_old <force> <vg> <pv_device> <swap_device> — port of lvm.rs::wipe_old
# (lvm.rs:88-137). Only with --force: best-effort `swapoff <vg>/swap`
# (failures logged, not fatal), then probe-gated `vgremove -f` / `pvremove`
# on state that actually exists; a probe failure is fatal, as is a wipe
# failure on existing state. An unconditional vgremove on a never-LVM disk
# would abort with "Volume group not found" (lvm.rs:72-87).
wipe_old() {
    local force=$1
    local vg=$2
    local pv_device=$3
    local swap_device=$4
    local out

    ((force)) || return 0

    if out=$(swapoff "$swap_device" 2>&1); then
        log "swapped off $swap_device"
    else
        log "(swapoff $swap_device not active, ignoring: ${out:-no output})"
    fi

    if lvm vgdisplay "$vg" >/dev/null 2>&1; then
        vgremove -f "$vg" || die "vgremove failed (lvm.rs:115-123)"
    else
        log "VG '$vg' not present; nothing to vgremove"
    fi

    if lvm pvdisplay "$pv_device" >/dev/null 2>&1; then
        pvremove "$pv_device" || die "pvremove failed (lvm.rs:128-131)"
    else
        log "$pv_device is not an LVM PV; nothing to pvremove"
    fi
}

# lvm_provision <pv_device> <force> — port of lvm.rs::provision (lvm.rs:452-473):
# precheck -> wipe_old(force) -> skip creation when the VG exists -> otherwise
# pvcreate/vgcreate/lvcreate swap/lvcreate root -> verify.
lvm_provision() {
    local pv_device=$1
    local force=$2
    local -a pv_args=(--yes)

    precheck_tools
    wipe_old "$force" "$CFG_VG" "$pv_device" "$(lv_device "$CFG_VG" "$CFG_SWAP_LV")"

    if lvm vgdisplay "$CFG_VG" >/dev/null 2>&1; then
        log "VG '$CFG_VG' already exists; skipping PV/VG/LV creation (lvm.rs:461-466)"
    else
        if [ -n "$CFG_PV_UUID" ]; then
            pv_args+=(--uuid "$CFG_PV_UUID")
        fi
        pv_args+=("$pv_device")
        pvcreate "${pv_args[@]}" || die "pvcreate failed (lvm.rs:179-184)"

        vgcreate "$CFG_VG" "$pv_device" || die "vgcreate failed (lvm.rs:204-209)"

        # lvcreate --yes: a forced re-provision reuses the prior PEs, whose
        # stale mkswap/filesystem signatures otherwise trigger the
        # interactive "Wipe it?" prompt (lvm.rs:275-295).
        lvcreate --yes -L "$(format_lv_size "$SWAP_SIZE_BYTES")" -n "$CFG_SWAP_LV" "$CFG_VG" \
            || die "lvcreate (swap) failed (lvm.rs:234-238)"
        lvcreate --yes -l 100%FREE -n "$CFG_ROOT_LV" "$CFG_VG" \
            || die "lvcreate (root) failed (lvm.rs:239-242)"
    fi

    verify_lvs
}

lv_device() {
    local vg=$1
    local lv=$2
    printf '/dev/%s/%s' "$vg" "$lv"
}

# ---------------------------------------------------------------------------
# Partitioning.
# ---------------------------------------------------------------------------

# create_partitions_lvm <dev> <force> — port of partitioner.rs::create_partitions
# (partitioner.rs:101-184) with build_part_details (lib.rs:212-231) and the
# sgdisk batch builder (partitioner.rs:47-84):
#   preflight `sgdisk --print` -> refuse populated unless forced -> forced
#   `sgdisk --zap-all` -> one batched sgdisk call carrying --new,
#   --typecode and --partition-guid per partition -> verify partition count
#   -> `sync` -> `partprobe`.
create_partitions_lvm() {
    local dev=$1
    local force=$2
    local print_out count num start sectors current=2048
    local -a args=()
    local i

    print_out=$(sgdisk --print "$dev" 2>&1 || true)
    count=$(printf '%s\n' "$print_out" | count_partitions)
    if ((count > 0)) && ((force == 0)); then
        die "Target device already contains partitions. Please use the --force flag to wipe the disk. (partitioner.rs:125-129)"
    fi
    if ((force)); then
        sgdisk --zap-all "$dev" || die "sgdisk --zap-all failed (partitioner.rs:131-140)"
    fi

    # build_sgdisk_batch_args: starting sector 2048 for the ESP, otherwise
    # the running cursor. A configured size of 0 means "rest of disk"
    # (no end sector); otherwise end = start + size_sectors - 1, with
    # size_sectors = configured_bytes / 512 (integer division).
    for ((i = 0; i < PART_COUNT; i++)); do
        num=$((i + 1))
        start=$current
        if [ "${P_LABEL[i]}" = "efi" ]; then
            start=2048
        fi
        if ((P_SIZE_BYTES[i] == 0)); then
            args+=(--new "$num:$start")
        else
            sectors=$((P_SIZE_BYTES[i] / 512))
            args+=(--new "$num:$start:$((start + sectors - 1))")
            current=$((start + sectors))
        fi
        args+=(--typecode "$num:${P_SGDISK_CODE[i]}")
        args+=(--partition-guid "$num:${P_UUID[i]}")
    done
    args+=("$dev")

    sgdisk "${args[@]}" || die "sgdisk batched execution failed (partitioner.rs:142-147)"

    print_out=$(sgdisk --print "$dev" 2>&1 || true)
    count=$(printf '%s\n' "$print_out" | count_partitions)
    ((count == PART_COUNT)) || die "Partition verification failed: expected $PART_COUNT partitions, found $count (partitioner.rs:150-172)"

    sync || die "sync failed (partitioner.rs:176-179)"
    partprobe "$dev" || die "partprobe failed (partitioner.rs:180-181)"
}

# create_partitions_flat <dev> <force> — port of disk.rs::partition_drive
# (disk.rs:26-135). Same preflight/refusal/zap-all gate as the LVM path
# (disk.rs:50-85), then an fdisk script: `g` (new GPT), per partition
# `n <num> <default-start> <size>` + `t <num> <type>`, then `w`. Type codes:
# efi=1, lvm=13, swap=19, everything else (root)=20 (disk.rs:113-119). The
# last partition always uses the remaining space (disk.rs:95-108).
create_partitions_flat() {
    local dev=$1
    local force=$2
    local print_out count i num size size_str type_code
    local script

    print_out=$(sgdisk --print "$dev" 2>&1 || true)
    count=$(printf '%s\n' "$print_out" | count_partitions)
    if ((count > 0)) && ((force == 0)); then
        die "Target device already contains partitions. Please use the --force flag to wipe the disk. (disk.rs:71-74)"
    fi
    if ((force)); then
        sgdisk --zap-all "$dev" || die "sgdisk --zap-all failed (disk.rs:76-85)"
    fi

    # Exact fdisk stdin script (disk.rs:89-123): "g\n", then per partition
    # "n\n{num}\n\n{size_str}\n" + "t\n{num}\n{code}\n", then "w\n".
    script="g"$'\n'
    for ((i = 0; i < PART_COUNT; i++)); do
        num=$((i + 1))
        if ((i == PART_COUNT - 1)); then
            size_str=""
        else
            size=${P_SIZE_BYTES[i]}
            if ((size % 1073741824 == 0)); then
                size_str="+$((size / 1073741824))G"
            elif ((size % 1048576 == 0)); then
                size_str="+$((size / 1048576))M"
            elif ((size % 1024 == 0)); then
                size_str="+$((size / 1024))K"
            else
                size_str="+$((size / 512))"
            fi
        fi
        script+="n"$'\n'"$num"$'\n\n'"$size_str"$'\n'

        case "${P_LABEL[i]}" in
            efi) type_code=1 ;;
            lvm) type_code=13 ;;
            swap) type_code=19 ;;
            *) type_code=20 ;;
        esac
        script+="t"$'\n'"$num"$'\n'"$type_code"$'\n'
    done
    script+="w"$'\n'

    printf '%s' "$script" | fdisk "$dev" || die "fdisk failed (disk.rs:125-128)"
    sync || die "sync failed (disk.rs:129-132)"
    partprobe "$dev" || die "partprobe failed (disk.rs:129-132)"
}

# ---------------------------------------------------------------------------
# Formatting (flat layout).
# format_partitions — port of disk.rs::format_partitions (disk.rs:141-180):
# ESP mkfs.vfat -F 32; swap mkswap; LVM PV no mkfs; root honors the configured
# filesystem with the same helper as the LVM path (size None -> no ext4
# `-T small`, disk.rs:160-175).
# ---------------------------------------------------------------------------
format_partitions_flat() {
    local dev=$1
    local i part
    for ((i = 0; i < PART_COUNT; i++)); do
        part=$(get_partition_path "$dev" "$((i + 1))")
        case "${P_LABEL[i]}" in
            efi)
                mkfs.vfat -F 32 "$part" || die "mkfs.vfat failed on $part (disk.rs:153-155)"
                ;;
            swap)
                mkswap "$part" || die "mkswap failed on $part (disk.rs:157-159)"
                ;;
            lvm)
                # LVM PV: no mkfs here; the PV hosts the VG (disk.rs:160-161).
                ;;
            *)
                format_root_device "$part" "${P_FS[i]}" ""
                ;;
        esac
    done
}

# ---------------------------------------------------------------------------
# Provision body.
# ---------------------------------------------------------------------------
run_provision() {
    local target=$1
    local force=$2
    local pv_device efi_device root_device swap_device confirm
    local populated=0

    # A. Device-identity gate — the exact string, before any destructive op.
    # A wrong-disk wipe is unrecoverable (MIGRATION-PLAN.md §4 lines 128-132).
    log "device identity: target='$target' config PRIMARY_DRIVE='$CFG_PRIMARY_DRIVE'"
    [ "$target" = "$CFG_PRIMARY_DRIVE" ] || die "device-identity gate: --target '$target' != config PRIMARY_DRIVE '$CFG_PRIMARY_DRIVE' (refusing to touch a different disk)"
    [ -b "$target" ] || die "device-identity gate: '$target' is not a block device"

    # B. Probe existing partitions/content.
    if probe_existing_populated "$target"; then
        populated=1
    fi

    # C. Populated-refusal unless --force (partitioner.rs:125-129).
    if ((populated)) && ((force == 0)); then
        die "target '$target' is populated; refusing to provision without --force (stable data would be destroyed)"
    fi

    # D. --force: echo the exact device, require confirmation typed back,
    # then clean leftover mounts and run the forced wipe (MIGRATION-PLAN.md
    # §4 lines 132-135; wipe_old in lvm_provision below).
    if ((force)); then
        if ((populated == 0)); then
            log "WARNING: --force given on a disk that probes empty; the forced wipe will still run."
        fi
        printf 'DESTRUCTIVE: --force re-provision of the EXACT device %s\n' "$target" >&2
        printf 'Type the device path exactly to confirm: ' >&2
        IFS= read -r confirm || die "no confirmation typed on stdin; aborting"
        [ "$confirm" = "$target" ] || die "confirmation '$confirm' != '$target'; aborting"
        cleanup_previous_mounts
    fi

    # Body: partitioning -> udevadm settle -> LVM/flat formatting -> swap
    # activation -> blkid probes -> host mounts.
    if ((LVM_PRESENT)); then
        create_partitions_lvm "$target" "$force"                       # partitioner.rs:101-184
        udevadm settle || die "udevadm settle failed (lib.rs:262-265)"  # lib.rs:262-265

        pv_device=$(get_partition_path "$target" 2)                    # lib.rs:272-277
        efi_device=$(get_partition_path "$target" 1)                   # lib.rs:294-300
        root_device=$(lv_device "$CFG_VG" "$CFG_ROOT_LV")              # lvm.rs:476-480
        swap_device=$(lv_device "$CFG_VG" "$CFG_SWAP_LV")

        lvm_provision "$pv_device" "$force"                            # lvm.rs:452-473
        udevadm settle || die "udevadm settle failed (lib.rs:288-290)"  # lib.rs:288-290

        mkfs.vfat -F 32 "$efi_device" || die "mkfs.vfat failed on $efi_device (fs_provisioner.rs:209-214)"
        mkswap "$swap_device" || die "mkswap failed on $swap_device (fs_provisioner.rs:132-137)"
        format_root_device "$root_device" "$CFG_ROOT_FS" "$ROOT_SIZE_BYTES"  # fs_provisioner.rs:155-203

        activate_swap "$swap_device"                                   # lvm.rs:392-429
        stat_lv_nodes "$swap_device" "$root_device"                    # lib.rs:321-335
        probe_facts "$root_device" "$efi_device"                       # lib.rs:337-340
        mount_root_and_esp "$root_device" "$efi_device"                # lib.rs:342-359
    else
        create_partitions_flat "$target" "$force"                      # disk.rs:26-135
        format_partitions_flat "$target"                               # disk.rs:141-180
        udevadm settle || die "udevadm settle failed (lib.rs:391-394)"  # lib.rs:391-394

        efi_device=$(get_partition_path "$target" 1)
        swap_device=$(get_partition_path "$target" 2)
        root_device=$(get_partition_path "$target" 3)
        activate_swap "$swap_device"                                   # lib.rs:402-407
        probe_facts "$root_device" "$efi_device"                       # lib.rs:413-415
        mount_root_and_esp "$root_device" "$efi_device"                # lib.rs:417-434
    fi
}

# ---------------------------------------------------------------------------
# Attach (mount-only).
# ---------------------------------------------------------------------------
run_attach() {
    local target=$1
    local efi_device root_device swap_device

    if [ -n "$target" ] && [ "$target" != "$CFG_PRIMARY_DRIVE" ]; then
        die "device-identity gate (attach): '$target' != config PRIMARY_DRIVE '$CFG_PRIMARY_DRIVE'"
    fi

    if ((LVM_PRESENT)); then
        vgchange -ay "$CFG_VG" || die "vgchange -ay $CFG_VG failed (lib.rs:471)"   # lvm.rs:439-443
        udevadm settle || die "udevadm settle failed (lib.rs:473-475)"

        verify_lvs                                                              # lvm.rs:322-374
        root_device=$(lv_device "$CFG_VG" "$CFG_ROOT_LV")
        swap_device=$(lv_device "$CFG_VG" "$CFG_SWAP_LV")
        efi_device=$(get_partition_path "$CFG_PRIMARY_DRIVE" 1)
        stat_lv_nodes "$swap_device" "$root_device"                            # lib.rs:481-494
        probe_facts "$root_device" "$efi_device"                               # lib.rs:496-505
        activate_swap "$swap_device"                                           # lib.rs:507-509
        mount_root_and_esp "$root_device" "$efi_device"                        # lib.rs:511-529
    else
        udevadm settle || die "udevadm settle failed (lib.rs:554-556)"
        efi_device=$(get_partition_path "$CFG_PRIMARY_DRIVE" 1)
        swap_device=$(get_partition_path "$CFG_PRIMARY_DRIVE" 2)
        root_device=$(get_partition_path "$CFG_PRIMARY_DRIVE" 3)
        activate_swap "$swap_device"                                           # lib.rs:564-569
        probe_facts "$root_device" "$efi_device"                               # lib.rs:571-574
        mount_root_and_esp "$root_device" "$efi_device"                        # lib.rs:576-592
    fi
}

# ---------------------------------------------------------------------------
# CLI.
# ---------------------------------------------------------------------------
main() {
    local arg

    [ "$#" -ge 1 ] || { usage; exit 2; }
    SUBCOMMAND=$1
    shift

    case "$SUBCOMMAND" in
        provision | attach) ;;
        -h | --help) usage; exit 0 ;;
        *) usage >&2; die "unknown subcommand '$SUBCOMMAND'" ;;
    esac

    TARGET_DEV="${TARGET_DEV:-}"

    while [ "$#" -gt 0 ]; do
        arg=$1
        case "$arg" in
            --config)
                [ "$#" -ge 2 ] || die "--config needs a value"
                CONFIG_FILE=$2
                shift 2
                ;;
            --target)
                [ "$#" -ge 2 ] || die "--target needs a value"
                TARGET_DEV=$2
                shift 2
                ;;
            --force)
                FORCE=1
                shift
                ;;
            -h | --help)
                usage
                exit 0
                ;;
            *)
                die "unknown argument '$arg'"
                ;;
        esac
    done

    [ -n "$CONFIG_FILE" ] || die "--config FILE is required"
    require_root
    load_config

    if [ "$SUBCOMMAND" = "provision" ]; then
        [ -n "$TARGET_DEV" ] || die "provision requires --target DEV (or TARGET_DEV); refusing to infer device identity from the config"
        run_provision "$TARGET_DEV" "$FORCE"
    else
        [ "$FORCE" -eq 0 ] || die "attach is mount-only; --force is only valid with provision"
        run_attach "$TARGET_DEV"
    fi
}

main "$@"
