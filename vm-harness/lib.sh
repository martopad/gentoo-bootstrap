# shellcheck shell=bash
#
# lib.sh — shared settings and helpers for the gentoo-bootstrap VM harness.
# Sourced by fetch-assets.sh and vm.sh; never executed directly.
#
# Everything here runs as an ordinary user: no sudo, no root. The only
# privileged resource used is /dev/kvm (world-accessible on the dev host).

set -euo pipefail

HARNESS_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_DIR=$(cd "$HARNESS_DIR/.." && pwd)

# ---------------------------------------------------------------- settings
# All overridable from the environment.
GB_VM_STATE=${GB_VM_STATE:-/var/tmp/gentoo-bootstrap-vm}   # not /tmp: tmpfs
GB_VM_MEM=${GB_VM_MEM:-8G}
GB_VM_CPUS=${GB_VM_CPUS:-8}
GB_VM_SSH_PORT=${GB_VM_SSH_PORT:-2222}          # installer (live ISO) VM
GB_VM_TARGET_SSH_PORT=${GB_VM_TARGET_SSH_PORT:-2223}  # booted target VM
GB_VM_TARGET_SIZE=${GB_VM_TARGET_SIZE:-40G}
GB_VM_TARGET_BUS=${GB_VM_TARGET_BUS:-nvme}      # nvme -> /dev/nvme0n1, sata -> /dev/sda
GB_VM_DECOY_SIZE=${GB_VM_DECOY_SIZE:-1G}
GB_VM_ACCEL=${GB_VM_ACCEL:-kvm}            # tcg = no KVM (very slow; harness self-test only)
GB_MIRROR=${GB_MIRROR:-https://distfiles.gentoo.org}

ASSETS="$GB_VM_STATE/assets"     # downloaded ISO/stage3 + extracted boot files
KEYDIR="$GB_VM_STATE/key"        # harness ssh keypair (installer + target)
RUN="$GB_VM_STATE/run"           # per-run state: disks, NVRAM, pid, logs
SNAPS="$GB_VM_STATE/snapshots"   # offline target-disk snapshots

SSH_KEY="$KEYDIR/id_ed25519"

# Fixed guest-side facts the configs and docs rely on.
GUEST_REPO=/root/gentoo-bootstrap   # where `vm.sh sync` puts the repo
GUEST_CACHE=/mnt/cache              # 9p mount of $ASSETS (read-only)
GUEST_NIC_ADDR=0x3                  # PCI slot of the NIC -> enp0s3 in the target
                                    # (nvme 0x4, decoy 0x5, rng 0x6: all pinned)

# ---------------------------------------------------------------- helpers
log()  { printf '[vm-harness] %s\n' "$*" >&2; }
warn() { printf '[vm-harness] WARNING: %s\n' "$*" >&2; }
die()  { printf '[vm-harness] ERROR: %s\n' "$*" >&2; exit 1; }

need() {
    local c
    for c in "$@"; do
        command -v "$c" >/dev/null 2>&1 || die "missing command: $c (emerge @virtualization?)"
    done
}

# Refuse to run as root: the whole point of the harness is that nothing
# touches the host as root.
refuse_root() {
    [ "$(id -u)" -ne 0 ] || die "run the VM harness as an ordinary user, not root"
}

# OVMF (UEFI) firmware from sys-firmware/edk2-bin (pulled in by qemu).
# Prints "CODE VARS" paths for the non-Secure-Boot 4M build.
find_ovmf() {
    local d code vars
    for d in /usr/share/edk2/OvmfX64 /usr/share/edk2-ovmf/x64 /usr/share/edk2-ovmf \
             /usr/share/edk2/ovmf /usr/share/OVMF /usr/share/qemu; do
        for code in "$d/OVMF_CODE.4m.fd" "$d/OVMF_CODE_4M.fd" "$d/OVMF_CODE.fd" \
                    "$d/edk2-x86_64-code.fd"; do
            [ -f "$code" ] || continue
            for vars in "${code/CODE/VARS}" "$d/OVMF_VARS.4m.fd" "$d/OVMF_VARS_4M.fd" \
                        "$d/OVMF_VARS.fd" "$d/edk2-i386-vars.fd"; do
                if [ -f "$vars" ]; then
                    printf '%s %s\n' "$code" "$vars"
                    return 0
                fi
            done
        done
    done
    die "OVMF firmware not found (is sys-firmware/edk2-bin installed?)"
}

ensure_key() {
    if [ ! -f "$SSH_KEY" ]; then
        mkdir -p "$KEYDIR"
        chmod 700 "$KEYDIR"
        ssh-keygen -q -t ed25519 -N '' -C gentoo-bootstrap-vm-harness -f "$SSH_KEY"
        log "generated harness ssh key $SSH_KEY"
    fi
}

# ssh options for a throwaway guest: host keys change on every boot.
ssh_opts() {
    printf '%s\n' -i "$SSH_KEY" -o IdentitiesOnly=yes \
        -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o LogLevel=ERROR -o ConnectTimeout=5 -o ServerAliveInterval=15
}

# wait_ssh PORT TIMEOUT_SECONDS
wait_ssh() {
    local port=$1 timeout=$2 start
    start=$(date +%s)
    local -a opts
    mapfile -t opts < <(ssh_opts)
    until ssh "${opts[@]}" -p "$port" root@127.0.0.1 true 2>/dev/null; do
        if [ $(( $(date +%s) - start )) -ge "$timeout" ]; then
            return 1
        fi
        sleep 3
    done
}

# Names of the assets fetch-assets.sh recorded.
asset_var() {
    local f="$ASSETS/assets.env"
    [ -f "$f" ] || die "no assets yet: run ./fetch-assets.sh first"
    # shellcheck disable=SC1090
    ( . "$f"; eval "printf '%s' \"\${$1}\"" )
}

target_dev() {
    case "$GB_VM_TARGET_BUS" in
        nvme) printf '/dev/nvme0n1' ;;
        sata) printf '/dev/sda' ;;
        *) die "GB_VM_TARGET_BUS must be nvme or sata (got $GB_VM_TARGET_BUS)" ;;
    esac
}

# run_qemu ARGS... — start qemu-system-x86_64 with KVM.
# Installing app-emulation/qemu adds /lib/udev/rules.d/65-kvm.rules, which
# makes /dev/kvm 0660 root:kvm, so the user must be in the kvm group. Right
# after `gpasswd -a $USER kvm` the running session does not have the group
# yet; `sg kvm` picks it up without a re-login.
run_qemu() {
    if [ "$GB_VM_ACCEL" != kvm ] || { [ -r /dev/kvm ] && [ -w /dev/kvm ]; }; then
        qemu-system-x86_64 "$@"
    elif id -nG "$(id -un)" | tr ' ' '\n' | grep -qx kvm \
         || getent group kvm | cut -d: -f4 | tr ',' '\n' | grep -qx "$(id -un)"; then
        sg kvm -c "$(printf '%q ' qemu-system-x86_64 "$@")"
    else
        die "no access to /dev/kvm: add yourself to the kvm group (sudo gpasswd -a $(id -un) kvm)"
    fi
}
