#!/usr/bin/env bash
#
# fetch-assets.sh — download and verify what the VM harness boots and installs.
#
#   * the Gentoo amd64 minimal install ISO (the same live environment the real
#     install runs from, see server-setup-live/HANDBOOK.md §2);
#   * the stage3-amd64-systemd tarball (served to the guest read-only at
#     /mnt/cache, so configs can point IMAGE at a local path);
#   * the ISO's kernel + initramfs + kernel command line, extracted for direct
#     kernel boot (lets vm.sh add console=ttyS0 and the ssh overlay).
#
# Both downloads are verified with the Gentoo release key
# (/usr/share/openpgp-keys/gentoo-release.asc) and the DIGESTS sha512.
#
# Usage: fetch-assets.sh [--refresh]
#   --refresh   re-resolve "latest" even if assets already exist.

# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
refuse_root
need curl gpg sha512sum sha256sum xorriso

REFRESH=0
[ "${1:-}" = "--refresh" ] && REFRESH=1

AUTOBUILDS="$GB_MIRROR/releases/amd64/autobuilds"
RELEASE_KEY=${GB_RELEASE_KEY:-/usr/share/openpgp-keys/gentoo-release.asc}
mkdir -p "$ASSETS"

if [ -f "$ASSETS/assets.env" ] && [ "$REFRESH" -eq 0 ]; then
    log "assets already present ($ASSETS/assets.env); use --refresh to re-fetch"
    exit 0
fi

GNUPGHOME=$(mktemp -d)
export GNUPGHOME
trap 'rm -rf "$GNUPGHOME"' EXIT
[ -f "$RELEASE_KEY" ] || die "Gentoo release key not found at $RELEASE_KEY (sec-keys/openpgp-keys-gentoo-release)"
gpg -q --import "$RELEASE_KEY" 2>/dev/null

# latest_path FLAVOUR PATTERN -> "<timestamp>/<file>" from latest-*.txt
latest_path() {
    curl -fsS "$AUTOBUILDS/latest-$1.txt" | awk -v p="$2" '$1 ~ p {print $1; exit}'
}

# fetch_verified REL_PATH -> downloads into $ASSETS, verifies .asc + DIGESTS
fetch_verified() {
    local rel=$1 file
    file=$(basename "$rel")
    if [ ! -f "$ASSETS/$file" ]; then
        log "downloading $file"
        curl -fL --retry 3 -o "$ASSETS/$file.part" "$AUTOBUILDS/$rel"
        mv "$ASSETS/$file.part" "$ASSETS/$file"
    fi
    curl -fsS -o "$ASSETS/$file.asc" "$AUTOBUILDS/$rel.asc"
    curl -fsS -o "$ASSETS/$file.DIGESTS" "$AUTOBUILDS/$rel.DIGESTS"
    gpg -q --verify "$ASSETS/$file.asc" "$ASSETS/$file" 2>/dev/null \
        || die "OpenPGP signature check failed for $file"
    gpg -q --verify "$ASSETS/$file.DIGESTS" 2>/dev/null \
        || die "OpenPGP signature check failed for $file.DIGESTS"
    local want got
    want=$(awk -v f="$file" '/SHA512 HASH/{h=1; next} h && $2 == f {print $1; exit}' "$ASSETS/$file.DIGESTS")
    [ -n "$want" ] || die "no SHA512 for $file in DIGESTS"
    got=$(sha512sum "$ASSETS/$file" | awk '{print $1}')
    [ "$want" = "$got" ] || die "SHA512 mismatch for $file"
    log "verified $file (OpenPGP + SHA512)"
}

ISO_REL=$(latest_path install-amd64-minimal '[.]iso$')
STAGE3_REL=$(latest_path stage3-amd64-systemd '[.]tar[.]xz$')
[ -n "$ISO_REL" ] && [ -n "$STAGE3_REL" ] || die "could not resolve latest ISO/stage3"

fetch_verified "$ISO_REL"
fetch_verified "$STAGE3_REL"
ISO=$(basename "$ISO_REL")
STAGE3=$(basename "$STAGE3_REL")
STAGE3_SHA256=$(sha256sum "$ASSETS/$STAGE3" | awk '{print $1}')

# ---- extract kernel, initramfs and the kernel command line from the ISO.
BOOT="$ASSETS/boot-${ISO%.iso}"
if [ ! -f "$BOOT/cmdline" ]; then
    rm -rf "$BOOT"
    mkdir -p "$BOOT"
    xorriso -osirrox on -indev "$ASSETS/$ISO" \
        -extract /boot/grub/grub.cfg "$BOOT/grub.cfg" 2>/dev/null
    # First menu entry: "linux <kernel> <args...>" and "initrd <initramfs>".
    kpath=$(awk '$1 == "linux" {print $2; exit}' "$BOOT/grub.cfg")
    ipath=$(awk '$1 == "initrd" {print $2; exit}' "$BOOT/grub.cfg")
    kargs=$(awk '$1 == "linux" {$1 = ""; $2 = ""; sub(/^ +/, ""); print; exit}' "$BOOT/grub.cfg")
    [ -n "$kpath" ] && [ -n "$ipath" ] || die "could not parse kernel/initrd from the ISO grub.cfg"
    xorriso -osirrox on -indev "$ASSETS/$ISO" \
        -extract "$kpath" "$BOOT/kernel" \
        -extract "$ipath" "$BOOT/initramfs" 2>/dev/null
    chmod u+w "$BOOT"/*
    printf '%s\n' "$kargs" >"$BOOT/cmdline"
    log "extracted $kpath + $ipath; cmdline: $kargs"
fi

cat >"$ASSETS/assets.env" <<EOF
# written by fetch-assets.sh on $(date -u +%Y-%m-%dT%H:%M:%SZ)
ISO=$ISO
STAGE3=$STAGE3
STAGE3_SHA256=$STAGE3_SHA256
BOOT=$BOOT
EOF
log "assets ready in $ASSETS"
