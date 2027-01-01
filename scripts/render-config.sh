#!/usr/bin/env bash
#
# render-config.sh — render form-B (exact-content) files into the target root,
# from the NOML config plus live probes (blkid UUID / PARTUUID, lvs).
#
# Renders, one file at a time (the AI decides WHEN; this script produces the
# exact bytes):
#
#   fstab       /etc/fstab from blkid-probed UUID/PARTUUID + the LVM/flat layout
#               (the dangerous one — a wrong key = no boot).
#               Port of system_config.rs::build_fstab_entries (:728-816) and
#               configure_fstab (:200-229), plus the LVM gate (lvm.rs:322-374):
#               a missing/renamed LV must not produce an fstab pointing at a
#               non-existent device.
#   make.conf   /etc/portage/make.conf keys — FORM C, verify-or-append, not a
#               blind rewrite. Port of make_conf.rs::write_make_conf (:123-196),
#               set_target_keys (:45-49), filter_to_append (:79-93).
#   binhost     /etc/portage/binrepos.conf INI — sync-uri read from config
#               (binhost_url), optional v2/v3 sections derived from it
#               (strip "x86-64/" -> base, append "x86-64-vN/";
#               config/example.noml). Port of
#               system_config.rs::render_binrepos_ini (:675-699), binpkg_section
#               (:703-711), resolve_binpkg_levels (:659-664),
#               detect_cpu_binpkg_levels (:644-652).
#   nm          NetworkManager keyfile <iface>-<ethernet|wifi>.ini, mode 0600,
#               wifi vs ethernet by the `wl*` prefix. ${VAR} config references
#               (SSID/PASSWORD) are expanded from the environment at render
#               time; an unset variable is fatal (a literal ${WIFI_PSK} in the
#               keyfile would silently break Wi-Fi). Port of
#               system_config.rs::configure_network_manager (:412-535).
#   hostname    /etc/hostname (line-oriented, trailing newline;
#               system_config.rs::set_hostname, :125-144).
#   hosts       /etc/hosts (handbook form; write_hosts, :153-169).
#   timezone    /etc/timezone + the /etc/localtime symlink (atomic; the target
#               is the chroot-internal /usr/share/zoneinfo/<tz>, validated to
#               exist in $ROOT before linking). Port of setup_timezone
#               (:178-194) including the ln half.
#   kernel      /etc/kernel/cmdline + /etc/cmdline.d/00-installkernel.conf
#               symlink. Port of kernel.rs::configure_kernel_cmdline (:99-157).
#               Consumed by installkernel's 90-loaderentry (systemd-boot) and
#               UKI, NOT by GRUB.
#   grub-cmdline  /etc/default/grub active lines:
#               GRUB_CMDLINE_LINUX_DEFAULT="quiet splash" (both layouts) and
#               GRUB_CMDLINE_LINUX="rd.lvm.vg=<vg>" (LVM) / "" (flat).
#               GRUB 10_linux builds root= itself (/dev/mapper/<vg>-<root_lv>
#               for an LVM root), so no root= is written here. Run in S7
#               AFTER sys-boot/grub is emerged: the package installs
#               /etc/default/grub under CONFIG_PROTECT, so pre-creating it in
#               S5 would only produce a ._cfg0000_ protected copy.
#   grub-refresh  /etc/portage/bashrc: a Portage hook that repeats
#               grub-install for both EFI images after every sys-boot/grub
#               install. Without it a GRUB update never reaches the files the
#               machine boots from: the package only replaces /usr/lib/grub.
#               An existing bashrc this script did not write is refused, not
#               overwritten.
#   dracut      /etc/dracut.conf.d/conf.conf (flat root=; kernel.rs:164-187) and
#               /etc/dracut.conf.d/99-server-setup.conf (portable pin;
#               kernel.rs:211-241). BOTH files are always written; the `lvm`
#               dracut module is added only for the LVM layout (the Rust writes
#               99 for both, kernel.rs:211-241).
#   license     /etc/portage/package.license — exact content
#               (system_config.rs::configure_package_license, :78-85).
#   lvm-unit    /etc/systemd/system/lvm-boot-activate-<vg>.service, the LVM
#               boot activation oneshot (system_config.rs:290-317). The unit is
#               written but NOT enabled: `systemctl enable` must run inside the
#               chroot (S8), and this script is host-side. The name is
#               deliberately NOT `lvm-activate-<vg>`: lvm2's udev rule
#               `69-dm-lvm.rules` creates a transient unit named
#               `lvm-activate-$VG` at boot (`systemd-run --unit ...`), and a
#               persistent fragment with the same name makes that udev
#               autoactivation fail (`Unit ... was already loaded or has a
#               fragment file`) on every boot.
#
# ALL form-B file writes are atomic: write `<file>.tmp` in the same directory,
# chmod, fsync (FATAL on failure), `rename` into place; on any failure the .tmp
# is removed (no stale-.tmp trap). A crashed render leaves the old file intact,
# never a half-written fstab / keyfile (the Rust does this only for make.conf
# and the NM keyfile, system_config.rs:438; this migration applies it
# everywhere).
#
# Usage:
#   render-config.sh [--config FILE] root fstab|make.conf|binhost|nm|hostname|
#                   hosts|timezone|kernel|grub-cmdline|grub-refresh|dracut|
#                   license|lvm-unit|all
#
#   --config FILE  NOML config (config/example.noml format). Default: the
#                  config file passed by an env var, `CONFIG_FILE`, or the
#                  first positional argument (so the caller may write
#                  `render-config.sh config/example.noml ENTRY`).
#   root           host-side mount target of the Gentoo root ($ROOT).
#   ENTRY          one renderer name (front matter above) or `all`.
#
# `--device DEV` overrides the config's PRIMARY_DRIVE for the blkid probes
# (the LVM/flat layout still follows the config, as in the Rust).
# `--iface NAME` overrides NETWORK INTERFACE on the command line.

set -euo pipefail

CFG_ENV="${CONFIG_FILE:-}"   # the skills export CONFIG_FILE as the env var
CONFIG_FILE=""
ROOT=""
DEVICE=""
IFACE=""

# Config merged file (section:key \t value lines); removed on exit.
CFG_FILE=""
# Per-render atomic .tmp path, removed on exit.
TMP_FILE=""
FAILED=0
RENDERED=()
FAILED_ENTRIES=()

log() {
    printf 'render-config: %s\n' "$*"
}

warn() {
    printf 'render-config: WARNING: %s\n' "$*" >&2
}

die() {
    printf 'render-config: ERROR: %s\n' "$*" >&2
    exit 1
}

# fail() reports a renderer-level failure and lets the render loop carry on;
# it is the return-code half of the "collect failures" policy. die() stays for
# app-level, non-recoverable failures (bad config, no root, write error).
fail() {
    printf 'render-config: ERROR: %s\n' "$*" >&2
}

usage() {
    cat <<'EOF'
Usage:
  render-config.sh [--config FILE] [--device DEV] [--iface NAME] <root> \
                    <fstab|make.conf|binhost|nm|hostname|hosts|timezone|kernel| \
                     grub-cmdline|grub-refresh|dracut|license|lvm-unit|all>

  fstab       /etc/fstab from blkid UUID/PARTUUID + LVM/flat layout (LVM gate:
              lvs + device-node check before any write).
  make.conf   /etc/portage/make.conf keys (form C: verify-or-append).
  binhost     /etc/portage/binrepos.conf INI (binhost_url from config; the URL
              must end with 'x86-64/' so the v2/v3 sections can be derived).
  nm          NetworkManager keyfile (wifi vs ethernet by the wl* prefix;
              ${VAR} references expanded from the environment).
  hostname    /etc/hostname (line-oriented, trailing newline).
  hosts       /etc/hosts (handbook form from the configured hostname).
  timezone    /etc/timezone + /etc/localtime symlink (chroot-internal target).
  kernel      /etc/kernel/cmdline + /etc/cmdline.d (installkernel symlink;
              for systemd-boot loader entries / UKI — GRUB does not read it).
  grub-cmdline  /etc/default/grub: quiet splash + rd.lvm.vg=<vg> on LVM
              (GRUB 10_linux supplies root= itself). Run after grub is emerged.
  grub-refresh  /etc/portage/bashrc: rerun grub-install for both EFI images
              after every sys-boot/grub install. Refuses a foreign bashrc.
  dracut      /etc/dracut.conf.d/conf.conf + 99-server-setup.conf (portable;
              lvm module only for the LVM layout).
  license     /etc/portage/package.license.
  lvm-unit    /etc/systemd/system/lvm-boot-activate-<vg>.service.
  all         every renderer above, in the S8/S4 order, except the two that
              belong to S7: grub-cmdline needs sys-boot/grub emerged first, and
              grub-refresh must not act before S7 has checked the ESP.

  --config FILE  NOML config (config/example.noml format).
  --device DEV   Override PRIMARY_DRIVE for the probes (layout from config).
  --iface NAME   Override NETWORK INTERFACE.
  <root>         Host-side mount target of the Gentoo root ($ROOT).
EOF
}

cleanup() {
    if [ -n "${CFG_FILE:-}" ] && [ -f "$CFG_FILE" ]; then
        rm -f "$CFG_FILE"
    fi
    if [ -n "${TMP_FILE:-}" ] && [ -f "$TMP_FILE" ]; then
        rm -f "$TMP_FILE"
    fi
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# Config. Same NOML subset parser as chroot-phase.sh (top-level scalars until
# the first [TABLE]/[[ARRAY]]); `[[PARTITIONS]]` entries are numbered p0..pN
# (0-based, per-role, matching the Rust vector order).
# Emits one tab-separated "section:key\tvalue" line per key so the awk probes
# run on parsed values, never on raw file text.
# ---------------------------------------------------------------------------
parse_config() {
    local file=$1
    [ -f "$file" ] || die "config file '$file' not found"
    rm -f "$CFG_FILE"
    CFG_FILE=$(mktemp) || die "cannot create a temporary file"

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
                if (qpos == 0) { val = "" } else { val = substr(rest, 1, qpos - 1) }
            } else {
                sub(/[ \t].*$/, "", val)
            }
            val = trim(val)
            print section ":" key "\t" val
        }
    ' "$file" > "$CFG_FILE" || die "failed to parse config '$file'"
}

# getval <section> <key> — prints the value, returns non-zero when absent.
getval() {
    local section=$1
    local key=$2
    awk -F '\t' -v want="$section:$key" '
        $1 == want { print $2; found = 1; exit }
        END { exit !found }
    ' "$CFG_FILE"
}

getval_opt() {
    getval "$1" "$2" || true
}

# getval_bool <section> <key> — prints 1/0 for true/false, returns non-zero
# when the key is absent (the tri-state binpkg_v2/v3 and fstab_device_key
# fields need absent-is-distinct).
getval_bool() {
    local v
    v=$(getval "$1" "$2" || true)
    case "${v,,}" in
        true) printf '1' ;;
        false) printf '0' ;;
        *) return 1 ;;
    esac
}

trim() {
    local s=$1
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

# section_has_partition <n> — true when [[PARTITIONS]] entry n exists.
partition_count() {
    awk -F '\t' '$1 ~ /^p[0-9]+:label$/ { n++ } END { print n + 0 }' "$CFG_FILE"
}

# ---------------------------------------------------------------------------
# Layout model (mirrors the Rust PartitionRole order).
# ---------------------------------------------------------------------------
PART_COUNT=0
LVM_PRESENT=0

load_layout() {
    local i fs label
    PART_COUNT=$(partition_count)
    ((PART_COUNT > 0)) || die "config has no [[PARTITIONS]] entries"
    LVM_PRESENT=0
    if awk -F '\t' '/^lvm:/ { found = 1 } END { exit !found }' "$CFG_FILE"; then
        LVM_PRESENT=1
    fi

    # Role / filesystem sanity (same checks as scripts/provision-disk.sh:364-400).
    for ((i = 0; i < PART_COUNT; i++)); do
        label=$(getval_opt "p$i" label)
        fs=$(getval_opt "p$i" filesystem)
        case "$label" in
            efi)
                [ "${fs,,}" = "vfat" ] || die "partition $i: efi must use vfat"
                ;;
            swap)
                [ "${fs,,}" = "swap" ] || die "partition $i: swap must use the swap filesystem"
                ;;
            root | data | home)
                case "${fs,,}" in
                    ext4 | xfs | btrfs) ;;
                    *) die "partition $i: $label must use ext4, xfs or btrfs" ;;
                esac
                ;;
            lvm)
                [ "${fs,,}" = "none" ] || die "partition $i: an LVM PV must have filesystem 'none'"
                ;;
            *)
                die "partition $i: invalid partition role '$label'"
                ;;
        esac
    done
}

# partition_index_by_role <role> — prints the 0-based index (Rust `position`).
partition_index_by_role() {
    local want=$1 i label
    for ((i = 0; i < PART_COUNT; i++)); do
        label=$(getval_opt "p$i" label)
        if [ "$label" = "$want" ]; then
            printf '%s' "$i"
            return 0
        fi
    done
    return 1
}

# get_partition_path <dev> <1-based number> — lib.rs:75-81.
get_partition_path() {
    local dev=$1
    local num=$2
    case "$dev" in
        *nvme* | *loop* | *mmcblk*) printf '%s' "${dev}p${num}" ;;
        *) printf '%s' "${dev}${num}" ;;
    esac
}

# ---------------------------------------------------------------------------
# Probes (lib.rs:673-750). Only a successful `blkid -s UUID|PARTUUID -o value`
# with non-empty stdout yields a value; the caller decides the fallback.
# ---------------------------------------------------------------------------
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

# ---------------------------------------------------------------------------
# Atomic write helpers. ALL form-B writes go through these:
#   write `<path>.tmp` in the SAME directory (nearly free rename), chmod,
#   fsync (FATAL on failure — a crash must not leave a renamed file with
#   baked holes), then `mv -T` (rename(2); no cross-device copy). On any
#   failure the destination is untouched AND the .tmp is removed (no stale
#   .tmp trap).
# ---------------------------------------------------------------------------
ensure_parent() {
    mkdir -p "$(dirname "$1")" || die "cannot create the parent directory of '$1'"
}

# atomic_write_from_stdin <abs_path> <mode>  (content on stdin)
atomic_write_from_stdin() {
    local dest=$1
    local mode=${2:-}
    local tmp
    tmp="$dest.tmp"
    TMP_FILE=$tmp
    ensure_parent "$dest"
    rm -f "$tmp"
    if ! cat > "$tmp"; then
        rm -f "$tmp"
        TMP_FILE=""
        die "cannot write '$tmp'"
    fi
    if [ -n "$mode" ] && ! chmod "$mode" "$tmp"; then
        rm -f "$tmp"
        TMP_FILE=""
        die "cannot chmod '$tmp'"
    fi
    # fsync the tmp so a later crash cannot leave the renamed file with baked
    # holes (the Rust does sync_all() for make.conf, make_conf.rs:184-185).
    # FATAL: a sync failure means the content is not durable; renaming anyway
    # would ship a file the kernel has not acknowledged.
    sync "$tmp" 2>/dev/null || { rm -f "$tmp"; TMP_FILE=""; die "cannot sync '$tmp'"; }
    if ! mv -T "$tmp" "$dest"; then
        rm -f "$tmp"
        TMP_FILE=""
        die "cannot rename '$tmp' into '$dest'"
    fi
    TMP_FILE=""
}

# atomic_write_str <abs_path> <mode> <content>  (content as a single string)
atomic_write_str() {
    atomic_write_from_stdin "$1" "$2" <<< "$3"
}

# atomic_symlink <link> <ref> — build a temp link in the same directory, rename
# it over the target: a stale/dangling link never survives a crash, and there
# is no unlink window where the path is absent.
atomic_symlink() {
    local link=$1
    local ref=$2
    local tmp
    tmp="$link.tmp"
    TMP_FILE=$tmp
    ensure_parent "$link"
    rm -f "$tmp"
    if ! ln -s "$ref" "$tmp"; then
        rm -f "$tmp"
        TMP_FILE=""
        die "cannot create symlink $tmp -> $ref"
    fi
    if ! mv -T "$tmp" "$link"; then
        rm -f "$tmp"
        TMP_FILE=""
        die "cannot rename symlink $tmp -> $link"
    fi
    TMP_FILE=""
}
# ---------------------------------------------------------------------------
# Renderers.
# ---------------------------------------------------------------------------

# verify_lvs <vg> <swap_lv> <root_lv> — port of lvm.rs::verify (lvm.rs:322-374):
# lvs must succeed and BOTH the swap and root LVs must exist. A
# missing/renamed LV means the fstab root key would point at a device that does
# not exist — no boot. Renderer-level failure (fail + return 1).
verify_lvs() {
    local vg=$1
    local swap_lv=$2
    local root_lv=$3
    local out
    if ! out=$(lvm lvs "$vg" -o lv_name --noheadings 2>&1); then
        fail "fstab: VG '$vg' is not LVM-provisioned (lvs failed: $out) (lvm.rs:322-374)"
        return 1
    fi
    if ! awk -v n="$swap_lv" '$1 == n { found = 1 } END { exit !found }' <<< "$out"; then
        fail "fstab: LV '$swap_lv' not found in VG '$vg' (lvm.rs:364-371)"
        return 1
    fi
    if ! awk -v n="$root_lv" '$1 == n { found = 1 } END { exit !found }' <<< "$out"; then
        fail "fstab: LV '$root_lv' not found in VG '$vg' (lvm.rs:364-371)"
        return 1
    fi
    return 0
}

# render_fstab <root> — port of build_fstab_entries (system_config.rs:728-816)
# and configure_fstab (system_config.rs:200-229).
#
# LVM layout (config.lvm present): ESP /efi (vfat umask=0077,tz=UTC, pass 2),
# swap LV (none, sw, pass 0), root LV (/ , defaults,noatime, pass 1).
# Device keys are the default (`fstab_device_key` true). With it false, the
# ESP is PARTUUID=<probed/list-partuuid> and root is UUID=<probed fs uuid>;
# while a key source is unknown the entry falls back to the device path
# instead of emitting a broken empty key (system_config.rs:767-787).
# LVM GATE (synthesis): before any write, verify_lvs + a stat of both LV
# device nodes — a missing/renamed LV must not write an fstab pointing at a
# non-existent device (no boot).
#
# Flat layout (no [LVM]): legacy per-role entries keyed by device path
# (system_config.rs:729-763), EXCEPT root, which is UUID-keyed when the probed
# fs UUID exists (B10, :748-753) — so a moved disk still boots. Mount order
# follows the partition order for the roles that map to mount points.
render_fstab() {
    local root=$1
    local dev efi_dev efi_idx root_dev swap_dev root_fs
    local swap_lv root_lv vg
    local root_uuid efi_ptuuid devkey lvm_key_ok

    dev=$(resolve_device)
    [ -n "$dev" ] || { fail "fstab: no PRIMARY_DRIVE in config (or --device)"; return 1; }

    root_uuid=""
    if [ "$LVM_PRESENT" -eq 1 ]; then
        vg=$(getval_opt lvm volume_group)
        swap_lv=$(getval_opt lvm swap_lv)
        root_lv=$(getval_opt lvm root_lv)
        root_fs=$(getval_opt lvm root_filesystem)
        root_fs=${root_fs,,}
        [ -n "$vg" ] || { fail "fstab: [LVM] is missing volume_group"; return 1; }
        [ -n "$swap_lv" ] || { fail "fstab: [LVM] is missing swap_lv"; return 1; }
        [ -n "$root_lv" ] || { fail "fstab: [LVM] is missing root_lv"; return 1; }
        [ -n "$root_fs" ] || { fail "fstab: [LVM] is missing root_filesystem"; return 1; }

        [ "$PART_COUNT" -eq 2 ] || { fail "fstab: LVM layout needs exactly [efi, lvm]"; return 1; }
        efi_idx=0
        [ "$(getval_opt p0 label)" = "efi" ] || { fail "fstab: LVM layout PARTITIONS[0] must be 'efi'"; return 1; }
        [ "$(getval_opt p1 label)" = "lvm" ] || { fail "fstab: LVM layout PARTITIONS[1] must be 'lvm'"; return 1; }

        efi_dev=$(get_partition_path "$dev" "$((efi_idx + 1))")
        root_dev="/dev/$vg/$root_lv"
        swap_dev="/dev/$vg/$swap_lv"

        # LVM gate: both LVs must exist in the VG (lvm.rs:322-374) and both
        # device nodes must be present (lib.rs:321-335). Without this, a
        # renamed LV would produce an fstab that cannot boot.
        verify_lvs "$vg" "$swap_lv" "$root_lv" || return 1
        stat "$root_dev" >/dev/null 2>&1 \
            || { fail "fstab: root LV device node $root_dev is missing — LVM activation did not produce it (lib.rs:321-335)"; return 1; }
        stat "$swap_dev" >/dev/null 2>&1 \
            || { fail "fstab: swap LV device node $swap_dev is missing — LVM activation did not produce it (lib.rs:321-335)"; return 1; }

        # fstab_device_key defaults to true (config/example.noml:149-153).
        devkey=1
        if value=$(getval_bool lvm fstab_device_key); then
            devkey=$value
        fi

        root_uuid=$(probe_blkid_uuid "$root_dev" || true)
        efi_ptuuid=$(probe_blkid_partuuid "$efi_dev" || true)

        lvm_key_ok=0
        if [ "$devkey" -eq 0 ]; then
            if [ -n "$efi_ptuuid" ]; then
                lvm_key_ok=1
            elif [ -n "$(getval_opt p0 uuid)" ]; then
                # system_config.rs:90-98 / facts.rs:84-98: fall back to the
                # config uuid verbatim — never a blind uppercase.
                efi_ptuuid=$(getval_opt p0 uuid)
                lvm_key_ok=1
            fi
        fi

        {
            printf '# /etc/fstab - generated by gentoo-bootstrap (render-config)\n'
            printf '# <file system> <mount point> <type> <options> <dump> <pass>\n\n'
            if [ "$devkey" -eq 1 ] || [ "$lvm_key_ok" -eq 0 ]; then
                printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$efi_dev" "/efi" "vfat" "umask=0077,tz=UTC" "0" "2"
            else
                printf '%s\t%s\t%s\t%s\t%s\t%s\n' "PARTUUID=$efi_ptuuid" "/efi" "vfat" "umask=0077,tz=UTC" "0" "2"
            fi
            printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$swap_dev" "none" "swap" "sw" "0" "0"
            if [ "$devkey" -eq 1 ] || [ -z "$root_uuid" ]; then
                printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$root_dev" "/" "$root_fs" "defaults,noatime" "0" "1"
            else
                printf '%s\t%s\t%s\t%s\t%s\t%s\n' "UUID=$root_uuid" "/" "$root_fs" "defaults,noatime" "0" "1"
            fi
        } | atomic_write_from_stdin "$root/etc/fstab" 0644 || return 1

        log "rendered /etc/fstab (LVM: ESP $([ "$devkey" -eq 0 ] && echo "PARTUUID/device" || echo device), swap $swap_dev, root $root_dev)"
        return 0
    fi

    # Flat layout (system_config.rs:729-763). Swap has no mount point.
    root_uuid=""
    root_idx=$(partition_index_by_role root || true)
    if [ -n "$root_idx" ]; then
        root_dev=$(get_partition_path "$dev" "$((root_idx + 1))")
        root_uuid=$(probe_blkid_uuid "$root_dev" || true)
    fi

    {
        printf '# /etc/fstab - generated by gentoo-bootstrap (render-config)\n'
        printf '# <file system> <mount point> <type> <options> <dump> <pass>\n\n'
        for ((i = 0; i < PART_COUNT; i++)); do
            label=$(getval_opt "p$i" label)
            fs=$(getval_opt "p$i" filesystem)
            fs=${fs,,}
            part_dev=$(get_partition_path "$dev" "$((i + 1))")
            case "$label" in
                lvm) continue ;;
                root)
                    mount="/"; opts="defaults"; dump="0"; pass="1"
                    key="$part_dev"
                    if [ -n "$root_uuid" ]; then
                        key="UUID=$root_uuid"
                    fi
                    ;;
                efi)
                    mount="/efi"; opts="umask=0"; dump="0"; pass="2"
                    key="$part_dev"
                    ;;
                swap)
                    mount="none"; opts="sw"; dump="0"; pass="0"
                    key="$part_dev"
                    ;;
                home)
                    mount="/home"; opts="defaults"; dump="0"; pass="2"
                    key="$part_dev"
                    ;;
                data)
                    mount="/data"; opts="defaults"; dump="0"; pass="2"
                    key="$part_dev"
                    ;;
                *)
                    die "fstab: unsupported flat partition role '$label'"
                    ;;
            esac
            printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$key" "$mount" "$fs" "$opts" "$dump" "$pass"
        done
    } | atomic_write_from_stdin "$root/etc/fstab" 0644 || return 1

    log "rendered /etc/fstab (flat: $( [ -n "$root_uuid" ] && echo "root UUID=$root_uuid" || echo root device path))"
}

# render_make_conf <root> — FORM C, verify-or-append (make_conf.rs:123-196).
# The stage's /etc/portage/make.conf is preserved; the app's keys are appended:
#   FEATURES="${FEATURES} getbinpkg binpkg-request-signature"
#   USE="${USE} dist-kernel networkmanager"
#   GRUB_PLATFORMS="efi-64"
# Rules per key (filter_to_append, make_conf.rs:79-93):
#   - expansion-form values (`${…}`) are appended unless the exact rendered
#     line is already present (idempotent across re-runs);
#   - a plain value is appended only when the key is not already defined
#     (verify-or-append; a stage GRUB_PLATFORMS is never duplicated).
# An stale global ACCEPT_LICENSE= line is cleared (make_conf.rs:149-161): the
# license posture is per-package in package.license.
# An EMPTY existing file produces no leading blank line (synthesis §4.6).
render_make_conf() {
    local root=$1
    local dest="$root/etc/portage/make.conf"
    local existing="" appended="" last_byte
    # shellcheck disable=SC2016  # the ${...} is written to make.conf verbatim; do not expand here.
    local -a keys=(
        'FEATURES=${FEATURES} getbinpkg binpkg-request-signature'
        'USE=${USE} dist-kernel networkmanager'
    )
    local key value rendered

    ensure_parent "$dest"
    if [ -f "$dest" ]; then
        existing=$(cat "$dest")
    fi
    # Drop the stale global ACCEPT_LICENSE line, keep everything else verbatim
    # (the Rust joins with '\n', which loses the trailing newline — it restores
    # one before appending, so the result is a normal text file).
    existing=$(printf '%s\n' "$existing" | grep -v '^[[:space:]]*ACCEPT_LICENSE=' || true)

    # Plain keys: append only when the key is absent (verify-or-append).
    # (An empty $existing makes grep report "absent" — the key is appended.)
    if ! grep -Eq '^[[:space:]]*GRUB_PLATFORMS=' <<< "$existing"; then
        rendered='GRUB_PLATFORMS="efi-64"'
        if ! grep -Fxq -- "$rendered" <<< "$existing"; then
            appended+="$rendered"$'\n'
        fi
    fi
    # Expansion-form keys: append unless the exact rendered line exists.
    for entry in "${keys[@]}"; do
        key=${entry%%=*}
        value=${entry#*=}
        rendered="$key=\"$value\""
        if ! grep -Fxq -- "$rendered" <<< "$existing"; then
            appended+="$rendered"$'\n'
        fi
        # A stage's own key line is preserved; Portage expands ${FEATURES}.
    done

    # Compose and write atomically: existing content (newline-terminated) + the
    # appended block. An empty existing file contributes nothing, so the result
    # starts with the first appended key — no leading blank line.
    {
        if [ -n "$existing" ]; then
            printf '%s' "$existing"
            # No pipe for the trailing-newline check (SC2337): the last byte of
            # the accumulated existing content is read directly.
            last_byte=${existing: -1}
            [ "$last_byte" = $'\n' ] || printf '\n'
        fi
        printf '%s' "$appended"
    } | atomic_write_from_stdin "$dest" 0644 || return 1

    log "rendered /etc/portage/make.conf (form C: stage content preserved, keys appended once)"
}

# resolve_binpkg_levels — port of resolve_binpkg_levels (system_config.rs:659-664)
# and detect_cpu_binpkg_levels (:644-652), binpkg_levels_supported (:626-632).
# The app runs natively on the target, so /proc/cpuinfo IS the target CPU; a
# read failure (e.g. a VM that exposes no flags) falls back to v1-only (safe:
# only the always-available section) — no efi bit hack.
detect_cpu_binpkg_levels() {
    local flags lb
    flags=$(awk '/^flags/ { sub(/^[^:]*:[ \t]*/, ""); print; exit }' /proc/cpuinfo 2>/dev/null || true)
    if [ -z "$flags" ]; then
        warn "binhost: /proc/cpuinfo flags unreadable; assuming v1-only binhost"
    fi
    lb=' '
    # shellcheck disable=SC2086  # deliberate word-splitting of the flag list
    for f in $flags; do
        lb+="$f "
    done
    v2=0
    v3=0
    if [[ $lb == *" sse4_1 "* && $lb == *" sse4_2 "* && $lb == *" popcnt "* ]]; then
        v2=1
        if [[ $lb == *" avx2 "* && $lb == *" bmi1 "* && $lb == *" bmi2 "* && $lb == *" fma "* && $lb == *" f16c "* ]]; then
            v3=1
        fi
    fi
    printf '%s %s' "$v2" "$v3"
}

# render_binhost <root> — port of render_binrepos_ini (system_config.rs:675-699)
# and binpkg_section (:703-711). The sync-uri comes from the config
# `binhost_url`; the optional v2/v3 sections are the explicit config tri-state
# (absent = auto from the target CPU's x86-64 capability).
#
# URL derivation (synthesis): the config URL must end with "x86-64/"
# (config/example.noml); strip that suffix (keeping the preceding slash) to
# get the base, and append "x86-64-v2/" / "x86-64-v3/" for the derived
# sections.
binpkg_section() {
    local name=$1 priority=$2 uri=$3
    printf '[%s]\npriority = %s\nsync-uri = %s\nverify-signature = true\nlocation = /var/cache/binhost/%s' "$name" "$priority" "$uri" "$name"
}

render_binhost() {
    local root=$1
    local url v2 v3 base
    local dest="$root/etc/portage/binrepos.conf"
    url=$(getval_opt top binhost_url)
    [ -n "$url" ] || { fail "binhost: config is missing binhost_url (the base URL is explicit config)"; return 1; }
    url=${url%$'\r'}

    if ! v2=$(getval_bool top binpkg_v2); then
        v2=auto
    fi
    if ! v3=$(getval_bool top binpkg_v3); then
        v3=auto
    fi
    if [ "$v2" = auto ] || [ "$v3" = auto ]; then
        read -r auto_v2 auto_v3 <<< "$(detect_cpu_binpkg_levels)"
        [ "$v2" = auto ] && v2=$auto_v2
        [ "$v3" = auto ] && v3=$auto_v3
    fi

    # Strip only the trailing "x86-64/" (keep the preceding slash) so the
    # derived v2/v3 URLs stay on the same host/path: <base>x86-64-v2/.
    [[ $url == *x86-64/ ]] \
        || { fail "binhost: binhost_url must end with 'x86-64/' so the v2/v3 URLs can be derived (got '$url')"; return 1; }
    base=${url%x86-64/}

    # Stage3 ships /etc/portage/binrepos.conf as a directory (drop-in
    # convention, with the stage's own gentoo.conf). The renderer writes a
    # single INI file — remove the directory so the atomic mv -T can replace
    # it (the Rust's File::create would also fail on a directory; this is a
    # migration handling of the stage3 reality).
    if [ -d "$dest" ]; then
        warn "removing existing directory at $dest (stage3 drop-in)"
        rm -rf "$dest"
    fi

    {
        binpkg_section "gentoo" 9959 "$url"
        if [ "$v2" -eq 1 ]; then
            printf '\n\n%s' "$(binpkg_section 'gentoo-x86-64-v2' 9979 "${base}x86-64-v2/")"
        fi
        if [ "$v3" -eq 1 ]; then
            printf '\n\n%s' "$(binpkg_section 'gentoo-x86-64-v3' 9999 "${base}x86-64-v3/")"
        fi
        printf '\n'
    } | atomic_write_from_stdin "$dest" 0644 || return 1

    log "rendered /etc/portage/binrepos.conf (sync-uri=$url, v2=$v2 v3=$v3)"
}

# expand_env_ref <value> — a config value of the form ${VAR} is expanded from
# the environment at render time (config/example.noml: PASSWORD = "${WIFI_PSK}").
# An unset reference is fatal: a literal "${WIFI_PSK}" in the keyfile would
# silently break Wi-Fi.
expand_env_ref() {
    local v=$1
    local name val
    # shellcheck disable=SC2016  # matching the literal '${' prefix
    case "$v" in
        '${'*)
            name=${v#\${}
            name=${name%%\}*}
            [[ $name =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] \
                || die "config value '$v' is not a valid \${VAR} reference"
            val=$(printenv "$name" 2>/dev/null || true)
            [ -n "$val" ] \
                || die "config references \${$name} but the variable is not set in the environment"
            printf '%s' "$val"
            ;;
        *)
            printf '%s' "$v"
            ;;
    esac
}

# render_nm <root> — port of configure_network_manager (system_config.rs:412-535).
# Interface `wl*` = wifi ({iface}-wifi.ini, [wifi]/[wifi-security]); otherwise
# ethernet ({iface}-ethernet.ini). NOT bound to the interface name (no
# interface-name=), so the profile survives renames. Mode 0600 before any
# content (the PSK must never be world-readable; NM rejects 0o077 bits).
# SSID/PASSWORD may be ${VAR} references, expanded at render time.
render_nm() {
    local root=$1
    local iface is_wifi conn profile dest content
    local dhcp="" ip="" gateway="" dns="" ssid="" password=""

    iface=$(resolve_iface)
    [ -n "$iface" ] || { fail "nm: no NETWORK INTERFACE in config (or --iface)"; return 1; }

    is_wifi=0
    case "$iface" in
        wl*) is_wifi=1 ;;
    esac
    if [ "$is_wifi" -eq 1 ]; then
        conn="wifi"
    else
        conn="ethernet"
    fi
    profile="$iface-$conn"
    dest="$root/etc/NetworkManager/system-connections/$profile.ini"

    dhcp=$(getval_bool network DHCP || true)
    if [ -z "$dhcp" ]; then
        dhcp=1
    fi
    if [ "$dhcp" -eq 0 ]; then
        ip=$(getval_opt network IP)
        gateway=$(getval_opt network GATEWAY)
        dns=$(getval_opt network DNS)
        [ -n "$ip" ] || { fail "nm: DHCP is false but NETWORK IP is empty"; return 1; }
        [ -n "$gateway" ] || { fail "nm: DHCP is false but NETWORK GATEWAY is empty"; return 1; }
        [ -n "$dns" ] || { fail "nm: DHCP is false but NETWORK DNS is empty"; return 1; }
    fi
    if [ "$is_wifi" -eq 1 ]; then
        # expand_env_ref runs in a command-substitution subshell, and renderers
        # execute under `if render_entry` (a conditional context where set -e
        # is suspended) — so the failure must be caught explicitly here, or an
        # unset ${VAR} would leave the field empty and ship a broken keyfile.
        ssid=$(getval_opt network SSID)
        if ! ssid=$(expand_env_ref "$ssid"); then
            die "config references an unset variable for NETWORK SSID"
        fi
        password=$(getval_opt network PASSWORD)
        if [ -n "$password" ]; then
            if ! password=$(expand_env_ref "$password"); then
                die "config references an unset variable for NETWORK PASSWORD"
            fi
        fi
        # A present-but-empty SSID is a validation error (the caller's
        # validator fails it; the renderer only refuses to silently open it).
        [ -n "$ssid" ] || { fail "nm: wifi interface '$iface' needs NETWORK SSID"; return 1; }
        # An OPEN network deletes PASSWORD; we write wifi-security only when a
        # password is supplied, never an empty PSK.
    fi

    content="[connection]"$'\n'"id=$profile"$'\n'"type=$conn"$'\n'
    if [ "$is_wifi" -eq 1 ]; then
        content+=$'\n''[wifi]'$'\n'"ssid=$ssid"$'\n'
        if [ -n "$password" ]; then
            content+=$'\n''[wifi-security]'$'\n'"psk=$password"$'\n''key-mgmt=wpa-psk'$'\n'
        fi
    fi
    content+=$'\n''[ipv4]'$'\n'
    if [ "$dhcp" -eq 1 ]; then
        content+='method=auto'$'\n'
    else
        content+="addresses=$ip"$'\n'
        content+="gateway=$gateway"$'\n'
        content+="dns=$dns"$'\n'
        content+='method=manual'$'\n'
    fi

    atomic_write_str "$dest" 0600 "$content"
    log "rendered $dest (type=$conn, mode 0600)"
}

# render_hostname <root> — set_hostname (system_config.rs:125-144): exact
# content "HOSTNAME\n" (a missing trailing newline mis-parses in some tools).
render_hostname() {
    local root=$1
    local hostname
    hostname=$(getval_opt top HOSTNAME)
    [ -n "$hostname" ] || { fail "hostname: config is missing HOSTNAME"; return 1; }
    printf '%s\n' "$hostname" | atomic_write_from_stdin "$root/etc/hostname" 0644 || return 1
    log "rendered /etc/hostname ($hostname)"
}

# render_hosts <root> — write_hosts (system_config.rs:153-169): the handbook
# form with the configured hostname (both loopback addresses).
render_hosts() {
    local root=$1
    local hostname
    hostname=$(getval_opt top HOSTNAME)
    [ -n "$hostname" ] || { fail "hosts: config is missing HOSTNAME"; return 1; }
    {
        printf '127.0.0.1  %s localhost\n' "$hostname"
        printf '::1        %s localhost\n' "$hostname"
    } | atomic_write_from_stdin "$root/etc/hosts" 0644 || return 1
    log "rendered /etc/hosts ($hostname)"
}

# render_timezone <root> — setup_timezone (system_config.rs:178-194) INCLUDING
# the ln half: /etc/timezone plus the /etc/localtime symlink. The symlink
# target is a CHROOT-INTERNAL path (/usr/share/zoneinfo/<tz>) — it must exist
# inside $ROOT before we link (a dangling /etc/localtime breaks date on the
# target). Written atomically (temp link + rename, no unlink window).
render_timezone() {
    local root=$1
    local tz zoneinfo
    tz=$(getval_opt top TIMEZONE)
    [ -n "$tz" ] || { fail "timezone: config is missing TIMEZONE"; return 1; }
    printf '%s\n' "$tz" | atomic_write_from_stdin "$root/etc/timezone" 0644 || return 1

    zoneinfo="$root/usr/share/zoneinfo/$tz"
    if ! [ -e "$zoneinfo" ]; then
        fail "timezone: $zoneinfo does not exist in the root (is TIMEZONE '$tz' a valid zoneinfo path?); /etc/localtime not linked"
        return 1
    fi
    atomic_symlink "$root/etc/localtime" "/usr/share/zoneinfo/$tz"
    log "rendered /etc/timezone ($tz) + /etc/localtime -> /usr/share/zoneinfo/$tz"
}
# render_kernel <root> — configure_kernel_cmdline (kernel.rs:99-157):
#   cmdline = "quiet splash" [+ " rd.lvm.vg=<vg>"] [+ " root=UUID=<fs uuid>"
#            or " root=<device path>" when the fs UUID probe is empty].
# Writes /etc/kernel/cmdline and the /etc/cmdline.d/00-installkernel.conf
# symlink (which the caller's installkernel reads).
render_kernel() {
    local root=$1
    local dev vg root_dev root_uuid cmdline link dest

    dev=$(resolve_device)
    [ -n "$dev" ] || { fail "kernel: no PRIMARY_DRIVE in config (or --device)"; return 1; }

    if [ "$LVM_PRESENT" -eq 1 ]; then
        vg=$(getval_opt lvm volume_group)
        root_lv=$(getval_opt lvm root_lv)
        [ -n "$vg" ] && [ -n "$root_lv" ] || { fail "kernel: [LVM] needs volume_group and root_lv"; return 1; }
        root_dev="/dev/$vg/$root_lv"
    else
        root_idx=$(partition_index_by_role root || true)
        [ -n "$root_idx" ] || { fail "kernel: flat layout has no root partition"; return 1; }
        root_dev=$(get_partition_path "$dev" "$((root_idx + 1))")
    fi
    root_uuid=$(probe_blkid_uuid "$root_dev" || true)

    cmdline="quiet splash"
    if [ "$LVM_PRESENT" -eq 1 ]; then
        cmdline+=" rd.lvm.vg=$vg"
    fi
    if [ -n "$root_uuid" ]; then
        cmdline+=" root=UUID=$root_uuid"
    else
        cmdline+=" root=$root_dev"
    fi

    dest="$root/etc/kernel/cmdline"
    ensure_parent "$dest"
    printf '%s\n' "$cmdline" | atomic_write_from_stdin "$dest" 0644 || return 1

    # The symlink is a directory entry, not a file: replace it atomically by
    # creating a new link in the same directory and renaming it over the old
    # one (a dangling or stale link never survives a crash).
    link="$root/etc/cmdline.d/00-installkernel.conf"
    atomic_symlink "$link" "/etc/kernel/cmdline"
    log "rendered /etc/kernel/cmdline ($cmdline) + cmdline.d symlink"
}

# render_grub_cmdline <root> — GRUB never reads /etc/kernel/cmdline. Its
# 10_linux sets LINUX_ROOT_DEVICE=${GRUB_DEVICE} for an LVM root (the
# `uses_abstraction "${GRUB_DEVICE}" lvm` branch) and appends
# GRUB_CMDLINE_LINUX + GRUB_CMDLINE_LINUX_DEFAULT, so the parameters that
# belong in GRUB's menu are written to /etc/default/grub:
#   GRUB_CMDLINE_LINUX_DEFAULT="quiet splash"  (both layouts)
#   GRUB_CMDLINE_LINUX="rd.lvm.vg=<vg>"         (LVM)
#   GRUB_CMDLINE_LINUX=""                       (flat; no stale rd.lvm.vg)
# root= is deliberately NOT written here: GRUB already emits its own root=
# and a second root= on the same command line would be ambiguous (the kernel
# keeps the last one). Run this in S7 after sys-boot/grub is emerged, before
# grub-mkconfig: the grub package installs /etc/default/grub under
# CONFIG_PROTECT, so writing it in S5 would make the later merge drop a
# ._cfg0000_ copy instead of using ours.
render_grub_cmdline() {
    local root=$1
    local grub="$root/etc/default/grub"
    local linux_default="quiet splash" linux_extra="" vg

    if [ "$LVM_PRESENT" -eq 1 ]; then
        vg=$(getval_opt lvm volume_group)
        [ -n "$vg" ] || { fail "grub-cmdline: [LVM] is missing volume_group"; return 1; }
        linux_extra="rd.lvm.vg=$vg"
    fi

    if ! [ -f "$grub" ]; then
        fail "grub-cmdline: $grub does not exist (emerge sys-boot/grub first; do not create it earlier — CONFIG_PROTECT)"
        return 1
    fi

    # Replace existing ACTIVE assignments in place (commented examples stay as
    # comments), drop duplicate active assignments, append any missing key at
    # the end. The whole file is rewritten atomically.
    if ! awk -v kd='GRUB_CMDLINE_LINUX_DEFAULT' -v vd="$linux_default" \
             -v ke='GRUB_CMDLINE_LINUX' -v ve="$linux_extra" '
        {
            if ($0 ~ "^[ \t]*" kd "[ \t]*=") {
                if (!sd) { print kd "=\"" vd "\""; sd = 1 }
                next
            }
            if ($0 ~ "^[ \t]*" ke "[ \t]*=") {
                if (!se) { print ke "=\"" ve "\""; se = 1 }
                next
            }
            print
        }
        END {
            if (!sd) print kd "=\"" vd "\""
            if (!se) print ke "=\"" ve "\""
        }' "$grub" | atomic_write_from_stdin "$grub" 0644; then
        return 1
    fi
    log "rendered /etc/default/grub (GRUB_CMDLINE_LINUX_DEFAULT=\"$linux_default\", GRUB_CMDLINE_LINUX=\"$linux_extra\")"
}

# render_grub_refresh <root> — not in the Rust reference (MIGRATION-PLAN.md §7
# item 13). S7 runs grub-install once; this hook repeats it after every later
# sys-boot/grub install, for the same two images with the same options. It has
# to be /etc/portage/bashrc: package.env files only take KEY=value lines. The
# machine's owner may have hooks of their own there, so a bashrc without this
# script's first line is left alone.
render_grub_refresh() {
    local root=$1
    local dest="$root/etc/portage/bashrc" first=""

    if [ -s "$dest" ]; then
        IFS= read -r first < "$dest" || true
        if [[ $first != "# Written by gentoo-bootstrap"* ]]; then
            fail "grub-refresh: $dest was not written by this script; merge the hook into it by hand (MIGRATION-PLAN.md §7 item 13)"
            return 1
        fi
    fi

    atomic_write_from_stdin "$dest" 0644 <<'EOF' || return 1
# Written by gentoo-bootstrap (render-config). Portage sources this file for
# every package phase, so it holds nothing but a function that checks which
# package it is called for.
#
# sys-boot/grub: installing the package only replaces /usr/lib/grub and the
# tools. The copies GRUB boots from (the two EFI images and the modules in
# /boot/grub) stay at the old version until grub-install runs, and nothing else
# runs it. Both images load their modules from /boot/grub, so both are
# refreshed together. --no-nvram leaves the firmware's boot entries alone;
# grub.cfg is not touched. LVM_SUPPRESS_FD_WARNINGS hides harmless notices
# about file descriptors that Portage leaves open.
post_pkg_postinst() {
	[[ ${CATEGORY}/${PN} == sys-boot/grub ]] || return 0
	[[ ${ROOT:-/} == / ]] || return 0
	local efi="/efi" target
	if ! mountpoint -q "${efi}"; then
		ewarn "${efi} is not mounted: GRUB's EFI images and modules were NOT refreshed."
		ewarn "Mount it and run grub-install for both the bootloader-id and --removable images."
		return 0
	fi
	einfo "Refreshing the GRUB EFI images and modules under ${efi}"
	for target in "--bootloader-id=GRUB" "--removable"; do
		LVM_SUPPRESS_FD_WARNINGS=1 grub-install --target=x86_64-efi --efi-directory="${efi}" "${target}" --no-nvram \
			|| ewarn "grub-install ${target} failed: re-run it by hand before the next reboot"
	done
}
EOF
    log "rendered /etc/portage/bashrc (grub-install after every sys-boot/grub install)"
}

# render_dracut <root> — configure_dracut (kernel.rs:164-187) writes
# /etc/dracut.conf.d/conf.conf (flat root=; LVM targets use the portable
# pin's cmdline), and configure_dracut_portable (kernel.rs:211-241) writes
# 99-server-setup.conf (hostonly="no", + add_dracutmodules+=" lvm " for LVM).
# BOTH files are always written (the Rust writes 99 for both layouts,
# kernel.rs:211-241); the lvm module is added only for the LVM layout.
# Portability is the point: the initramfs is built INSIDE the install chroot,
# whose /proc is the install host's — a host-derived initramfs lacks the lvm
# module and target drivers and hangs first boot (kernel.rs:189-207).
render_dracut() {
    local root=$1
    local dev root_dev dest portable="" with_lvm=0

    dev=$(resolve_device)
    [ -n "$dev" ] || { fail "dracut: no PRIMARY_DRIVE in config (or --device)"; return 1; }

    if [ "$LVM_PRESENT" -eq 1 ]; then
        with_lvm=1
        root_lv=$(getval_opt lvm root_lv)
        vg=$(getval_opt lvm volume_group)
        root_dev="/dev/$vg/$root_lv"
    else
        root_idx=$(partition_index_by_role root || true)
        [ -n "$root_idx" ] || { fail "dracut: flat layout has no root partition"; return 1; }
        root_dev=$(get_partition_path "$dev" "$((root_idx + 1))")
    fi

    dest="$root/etc/dracut.conf.d/conf.conf"
    printf 'kernel_cmdline="root=%s"\n' "$root_dev" | atomic_write_from_stdin "$dest" 0644 || return 1

    portable='# Written by gentoo-bootstrap (render-config).
# This initramfs is generated inside the install chroot: dracut'"'"'s
# hostonly detection would see the install host'"'"'s device stack, not the
# target'"'"'s. Ship all storage drivers — the target may move to another
# machine.
hostonly="no"'
    if [ "$with_lvm" -eq 1 ]; then
        portable+="\nadd_dracutmodules+=\" lvm \""
    fi
    printf '%b\n' "$portable" | atomic_write_from_stdin "$root/etc/dracut.conf.d/99-server-setup.conf" 0644 || return 1
    log "rendered /etc/dracut.conf.d/{conf.conf,99-server-setup.conf} (portable, lvm=$with_lvm)"
}

# render_license <root> — configure_package_license (system_config.rs:78-85):
# the curated EULA/redistributable minimum. No blanket ACCEPT_LICENSE="*" (that
# is per-package here; make.conf clears any stale global line).
render_license() {
    local root=$1
    local dest="$root/etc/portage/package.license"
    ensure_parent "$dest"
    printf '%s\n' 'sys-kernel/linux-firmware linux-fw-redistributable' | atomic_write_from_stdin "$dest" 0644 || return 1
    log "rendered /etc/portage/package.license"
}

# render_lvm_unit <root> — configure_lvm_boot_activation, part 4
# (system_config.rs:296-317): the bounded oneshot activation unit. Written but
# NOT enabled here (systemctl enable is a chroot step, S8).
# The filename is `lvm-boot-activate-<vg>.service`, not the Rust's
# `lvm-activate-<vg>.service`: lvm2's /usr/lib/udev/rules.d/69-dm-lvm.rules
# runs `systemd-run --unit lvm-activate-$VG ...`, and a persistent fragment
# of that exact name blocks the transient unit at every boot ("Unit ...
# was already loaded or has a fragment file"), producing an exit-1 udev
# warning even though the fallback itself works.
render_lvm_unit() {
    local root=$1
    local vg dest
    vg=$(getval_opt lvm volume_group)
    [ -n "$vg" ] || { fail "lvm-unit: [LVM] is missing volume_group"; return 1; }
    dest="$root/etc/systemd/system/lvm-boot-activate-$vg.service"
    ensure_parent "$dest"
    {
        printf '[Unit]\n'
        printf 'Description=Activate LVM volume group %s (bounded fallback for the udev applet path)\n' "$vg"
        printf 'After=systemd-udevd.service\n\n'
        printf '[Service]\n'
        printf 'Type=oneshot\n'
        printf 'RemainAfterExit=yes\n'
        printf 'TimeoutStartSec=90\n'
        printf 'ExecStart=/sbin/lvm vgchange -ay %s\n\n' "$vg"
        printf '[Install]\n'
        printf 'WantedBy=sysinit.target\n'
    } | atomic_write_from_stdin "$dest" 0644 || return 1
    log "rendered $dest"
}

# ---------------------------------------------------------------------------
# Resolve helpers. --device/--iface override the config's PRIMARY_DRIVE /
# NETWORK INTERFACE early in the CLI; a bare primary-drive string may also be the
# `--device` value or the positional first argument.
# ---------------------------------------------------------------------------
resolve_device() {
    if [ -n "$DEVICE" ]; then
        printf '%s' "$DEVICE"
        return 0
    fi
    getval_opt top PRIMARY_DRIVE
}

resolve_iface() {
    if [ -n "$IFACE" ]; then
        printf '%s' "$IFACE"
        return 0
    fi
    getval_opt network INTERFACE
}

# ---------------------------------------------------------------------------
# CLI.
# ---------------------------------------------------------------------------
render_entry() {
    local entry=$1
    case "$entry" in
        fstab) render_fstab "$ROOT" ;;
        make.conf) render_make_conf "$ROOT" ;;
        binhost) render_binhost "$ROOT" ;;
        nm) render_nm "$ROOT" ;;
        hostname) render_hostname "$ROOT" ;;
        hosts) render_hosts "$ROOT" ;;
        timezone) render_timezone "$ROOT" ;;
        kernel) render_kernel "$ROOT" ;;
        grub-cmdline) render_grub_cmdline "$ROOT" ;;
        grub-refresh) render_grub_refresh "$ROOT" ;;
        dracut) render_dracut "$ROOT" ;;
        license) render_license "$ROOT" ;;
        lvm-unit) render_lvm_unit "$ROOT" ;;
        *)
            die "unknown renderer '$entry' (see --help)"
            ;;
    esac
}

main() {
    local arg positional=""
    local -a entries=()

    [ "$#" -ge 1 ] || { usage; exit 2; }

    while [ "$#" -gt 0 ]; do
        arg=$1
        case "$arg" in
            --config)
                [ "$#" -ge 2 ] || die "--config needs a value"
                CONFIG_FILE=$2
                shift 2
                ;;
            --device)
                [ "$#" -ge 2 ] || die "--device needs a value"
                DEVICE=$2
                shift 2
                ;;
            --iface)
                [ "$#" -ge 2 ] || die "--iface needs a value"
                IFACE=$2
                shift 2
                ;;
            -h | --help)
                usage
                exit 0
                ;;
            *)
                positional+="${positional:+ }$arg"
                shift
                ;;
        esac
    done

    # Positional form: [config] <root> <entry...>. The config may appear first
    # (the skills write `render-config.sh config/example.noml $ROOT fstab`), or
    # be supplied with --config / $CONFIG_FILE (the env var the skills export).
    if [ -z "$positional" ]; then
        die "missing <root>"
    fi
    # shellcheck disable=SC2086  # deliberate word-splitting of our own space-joined positional list.
    set -- $positional
    # A leading positional that is a regular file is the config.
    if [ -z "$CONFIG_FILE" ] && [ -f "$1" ] && [ "$#" -ge 2 ]; then
        CONFIG_FILE=$1
        shift
    fi
    ROOT=$1
    shift
    # The config file path may also arrive as the exported env var CONFIG_FILE
    # (captured in CFG_ENV before the local CONFIG_FILE was reset).
    if [ -z "$CONFIG_FILE" ] && [ -n "${CFG_ENV:-}" ]; then
        CONFIG_FILE=$CFG_ENV
    fi

    if [ -z "$ROOT" ] || ! [ -d "$ROOT" ]; then
        die "root '$ROOT' is empty or not a directory"
    fi
    if [ "$(realpath "$ROOT")" = "/" ]; then
        die "refusing to operate on the host root '/'"
    fi

    [ -n "$CONFIG_FILE" ] || die "--config FILE is required (or CONFIG_FILE)"
    parse_config "$CONFIG_FILE"
    load_layout

    if [ "$#" -eq 0 ]; then
        die "missing renderer entry (fstab|make.conf|...|all)"
    fi
    for entry in "$@"; do
        entries+=("$entry")
    done

    if [ "${#entries[@]}" -eq 1 ] && [ "${entries[0]}" = "all" ]; then
        entries=(license make.conf binhost fstab hostname hosts timezone kernel dracut lvm-unit nm)
    fi

    # Render each entry; collect failures but keep going (a follow-on render,
    # e.g. binhost after a bad fstab, is still useful) and report at the end.
    for entry in "${entries[@]}"; do
        if render_entry "$entry"; then
            RENDERED+=("$entry")
        else
            FAILED=1
            FAILED_ENTRIES+=("$entry")
            warn "renderer '$entry' failed"
        fi
    done

    if ((FAILED)); then
        die "one or more renderers failed: ${FAILED_ENTRIES[*]} (rendered: ${RENDERED[*]:-none})"
    fi
    log "rendered: ${RENDERED[*]}"
}

main "$@"
