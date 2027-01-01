#!/usr/bin/env bash
# Recorded form-B tests for render-config.sh: render every file into a fresh
# root and assert the exact bytes the Rust reference produces.
#
# Run as root (the root dir may need a mkdir under a privileged parent).
set -uo pipefail
S="$(cd "$(dirname "$0")" && pwd)/render-config.sh"
T="${TMPROOT:-/tmp/opencode/rc-test}"
T2="${TMPROOT:-/tmp/opencode/rc-test}-lvm"
FAILED=0
fail() { printf 'FAIL: %s\n' "$*"; FAILED=1; }
pass() { printf ' ok  %s\n' "$*"; }

rm -rf "$T" "$T2"
mkdir -p "$T" "$T2"
CFG="$T/test.noml"
cat > "$CFG" <<'X'
PRIMARY_DRIVE = "/dev/sda"
HOSTNAME = "example-host"
TIMEZONE = "UTC"
binhost_url = "https://distfiles.gentoo.org/releases/amd64/binpackages/23.0/x86-64/"
binpkg_v2 = false
binpkg_v3 = false
[NETWORK]
INTERFACE = "eth0"
DHCP = true
[[PARTITIONS]]
label = "efi"
uuid = "a1b2c3d4-e5f6-4a5b-8c9d-0e1f2a3b4c5d"
type = "efi"
filesystem = "vfat"

[[PARTITIONS]]
label = "swap"
uuid = "b2c3d4e5-f6a7-4b6c-9d8e-1f2a3b4c5d6e"
type = "linux"
filesystem = "swap"

[[PARTITIONS]]
label = "root"
uuid = "c3d4e5f6-a7b8-4c7d-ae8f-2a3b4c5d6e7f"
type = "linux"
filesystem = "ext4"
X

bash -n "$S" || fail "syntax"

r() { bash "$S" --config "$CFG" "$T" "$@" >/dev/null 2>&1; }

echo "== fstab (flat: device paths, root UUID-keyed when probed)"
r fstab || fail "fstab"
[ -f "$T/etc/fstab" ] || fail "fstab exists"
grep -q $'/dev/sda1\t/efi\tvfat\tumask=0\t0\t2' "$T/etc/fstab" || fail "fstab efi line"
grep -q $'/dev/sda2\tnone\tswap\tsw\t0\t0' "$T/etc/fstab" || fail "fstab swap line"
grep -q $'/dev/sda3\t/\text4\tdefaults\t0\t1' "$T/etc/fstab" || fail "fstab root line"
pass "fstab"

echo "== fstab (LVM gate: a missing VG must not write an fstab)"
# verify_lvs + the device-node stat gate (lvm.rs:322-374, lib.rs:321-335):
# a missing/renamed LV must not produce an fstab pointing at a non-existent
# device (no boot).
CFG_LVM="$T/lvm.noml"
cat > "$CFG_LVM" <<'X'
PRIMARY_DRIVE = "/dev/sda"
HOSTNAME = "example-host"
TIMEZONE = "UTC"
[LVM]
volume_group = "no-such-vg-test"
swap_lv = "swap"
root_lv = "root"
root_filesystem = "ext4"
[[PARTITIONS]]
label = "efi"
uuid = "a1b2c3d4-e5f6-4a5b-8c9d-0e1f2a3b4c5d"
type = "efi"
filesystem = "vfat"

[[PARTITIONS]]
label = "lvm"
uuid = "d4e5f6a7-b8c9-4d8e-bf90-3b4c5d6e7f80"
type = "linux"
filesystem = "none"
X
if bash "$S" --config "$CFG_LVM" "$T2" fstab >/dev/null 2>&1; then
    fail "fstab must fail the LVM gate when the VG is absent"
fi
[ -f "$T2/etc/fstab" ] && fail "no fstab may be written when the LV gate fails"
pass "fstab LVM gate"

echo "== make.conf form C (stage content preserved, keys appended once)"
mkdir -p "$T/etc/portage"
printf 'CHOST="x86_64-pc-linux-gnu"\nACCEPT_LICENSE="*"\n' > "$T/etc/portage/make.conf"
r make.conf || fail "make.conf"
grep -q 'GRUB_PLATFORMS="efi-64"' "$T/etc/portage/make.conf" || fail "GRUB_PLATFORMS"
# shellcheck disable=SC2016  # matching the literal ${FEATURES} text in make.conf
grep -q 'FEATURES="${FEATURES} getbinpkg binpkg-request-signature"' "$T/etc/portage/make.conf" || fail "FEATURES"
grep -q '^CHOST="x86_64-pc-linux-gnu"$' "$T/etc/portage/make.conf" || fail "CHOST preserved"
! grep -q '^ACCEPT_LICENSE=' "$T/etc/portage/make.conf" || fail "stale ACCEPT_LICENSE cleared"
r make.conf || fail "make.conf re-run"
n=$(grep -c 'GRUB_PLATFORMS="efi-64"' "$T/etc/portage/make.conf")
[ "$n" -eq 1 ] || fail "GRUB_PLATFORMS appended once ($n)"
pass "make.conf"

echo "== make.conf (empty existing file: no leading blank line)"
: > "$T/etc/portage/make.conf"
r make.conf || fail "make.conf (empty existing)"
[ -n "$(head -n 1 "$T/etc/portage/make.conf")" ] \
    || fail "make.conf empty-existing: leading blank line"
grep -q '^GRUB_PLATFORMS="efi-64"$' "$T/etc/portage/make.conf" || fail "make.conf empty-existing: GRUB_PLATFORMS"
# shellcheck disable=SC2016  # matching the literal ${FEATURES} text in make.conf
grep -q '^FEATURES="${FEATURES} getbinpkg binpkg-request-signature"$' "$T/etc/portage/make.conf" || fail "make.conf empty-existing: FEATURES"
pass "make.conf (empty existing)"

echo "== binhost (sync-uri from config, no hardcoded distfiles path)"
r binhost || fail "binhost"
grep -q '^sync-uri = https://distfiles.gentoo.org/releases/amd64/binpackages/23.0/x86-64/$' "$T/etc/portage/binrepos.conf" || fail "sync-uri"
grep -q '^\[gentoo\]$' "$T/etc/portage/binrepos.conf" || fail "gentoo section"
pass "binhost"

echo "== binhost (v2/v3 URLs derived from binhost_url)"
CFGV="$T/v23.noml"
sed -e 's/^binpkg_v2 = .*/binpkg_v2 = true/' -e 's/^binpkg_v3 = .*/binpkg_v3 = true/' "$CFG" > "$CFGV"
bash "$S" --config "$CFGV" "$T" binhost >/dev/null 2>&1 || fail "binhost v2/v3"
grep -q '^\[gentoo-x86-64-v2\]$' "$T/etc/portage/binrepos.conf" || fail "v2 section"
grep -q '^sync-uri = https://distfiles.gentoo.org/releases/amd64/binpackages/23.0/x86-64-v2/$' "$T/etc/portage/binrepos.conf" || fail "v2 sync-uri"
grep -q '^\[gentoo-x86-64-v3\]$' "$T/etc/portage/binrepos.conf" || fail "v3 section"
grep -q '^sync-uri = https://distfiles.gentoo.org/releases/amd64/binpackages/23.0/x86-64-v3/$' "$T/etc/portage/binrepos.conf" || fail "v3 sync-uri"
pass "binhost (v2/v3 derivation)"

echo "== nm ethernet (mode 0600, no [wifi])"
r nm || fail "nm"
f="$T/etc/NetworkManager/system-connections/eth0-ethernet.ini"
[ -f "$f" ] || fail "nm file"
[ "$(stat -c '%a' "$f")" = "600" ] || fail "nm mode"
grep -q '^type=ethernet$' "$f" || fail "nm type"
! grep -q '\[wifi\]' "$f" || fail "nm no wifi"
grep -q '^method=auto$' "$f" || fail "nm dhcp"
pass "nm"

echo "== nm wifi (\${VAR} references expanded from the environment)"
CFGW="$T/wifi.noml"
cat > "$CFGW" <<'X'
PRIMARY_DRIVE = "/dev/sda"
HOSTNAME = "example-host"
TIMEZONE = "UTC"
[NETWORK]
INTERFACE = "wlan0"
DHCP = true
SSID = "${WIFI_SSID}"
PASSWORD = "${WIFI_PSK}"
[[PARTITIONS]]
label = "efi"
uuid = "a1b2c3d4-e5f6-4a5b-8c9d-0e1f2a3b4c5d"
type = "efi"
filesystem = "vfat"
X
WIFI_SSID=TestNet WIFI_PSK=secret123 bash "$S" --config "$CFGW" "$T" nm >/dev/null 2>&1 \
    || fail "nm wifi (env expansion)"
fw="$T/etc/NetworkManager/system-connections/wlan0-wifi.ini"
[ -f "$fw" ] || fail "nm wifi file"
[ "$(stat -c '%a' "$fw")" = "600" ] || fail "nm wifi mode"
grep -q '^ssid=TestNet$' "$fw" || fail "ssid expanded from env"
grep -q '^psk=secret123$' "$fw" || fail "psk expanded from env"
if WIFI_SSID=TestNet bash "$S" --config "$CFGW" "$T" nm >/dev/null 2>&1; then
    fail "an unset \${WIFI_PSK} must be fatal (a literal in the keyfile breaks Wi-Fi)"
fi
pass "nm wifi (env expansion)"

echo "== hostname/hosts"
r hostname hosts || fail "host wrt"
grep -qx 'example-host' "$T/etc/hostname" || fail "hostname"
grep -qx '127.0.0.1  example-host localhost' "$T/etc/hosts" || fail "hosts 127"
grep -qx '::1        example-host localhost' "$T/etc/hosts" || fail "hosts v6"
pass "hostname/hosts"

echo "== timezone (file + chroot-internal localtime symlink)"
mkdir -p "$T/usr/share/zoneinfo"
printf 'tzdata\n' > "$T/usr/share/zoneinfo/UTC"
r timezone || fail "timezone"
grep -qx 'UTC' "$T/etc/timezone" || fail "timezone"
[ "$(readlink "$T/etc/localtime")" = "/usr/share/zoneinfo/UTC" ] \
    || fail "localtime symlink target (got: $(readlink "$T/etc/localtime" 2>/dev/null))"
[ -e "$T/etc/localtime" ] || fail "localtime symlink must resolve inside the root"
pass "timezone"

echo "== kernel cmdline (flat root device)"
r kernel || fail "kernel"
[ "$(cat "$T/etc/kernel/cmdline")" = "quiet splash root=/dev/sda3" ] || fail "cmdline"
[ "$(readlink "$T/etc/cmdline.d/00-installkernel.conf")" = "/etc/kernel/cmdline" ] || fail "cmdline.d symlink"
pass "kernel"

echo "== grub-cmdline (flat: quiet splash, empty GRUB_CMDLINE_LINUX, comments kept)"
# Before grub is emerged /etc/default/grub does not exist: fail instead of
# pre-creating it (the grub package owns it under CONFIG_PROTECT).
if bash "$S" --config "$CFG" "$T" grub-cmdline >/dev/null 2>&1; then
    fail "grub-cmdline must fail when /etc/default/grub is absent"
fi
[ -e "$T/etc/default/grub" ] && fail "grub-cmdline must not create /etc/default/grub"
mkdir -p "$T/etc/default"
cat > "$T/etc/default/grub" <<'X'
# comment kept
GRUB_DISTRIBUTOR="Gentoo"
#GRUB_CMDLINE_LINUX_DEFAULT=""
#GRUB_CMDLINE_LINUX=""
GRUB_DISABLE_LINUX_PARTUUID=false
X
r grub-cmdline || fail "grub-cmdline flat"
grep -qx 'GRUB_CMDLINE_LINUX_DEFAULT="quiet splash"' "$T/etc/default/grub" \
    || fail "grub flat: GRUB_CMDLINE_LINUX_DEFAULT"
grep -qx 'GRUB_CMDLINE_LINUX=""' "$T/etc/default/grub" \
    || fail "grub flat: GRUB_CMDLINE_LINUX empty"
grep -qx '# comment kept' "$T/etc/default/grub" || fail "grub flat: comment kept"
grep -qx '#GRUB_CMDLINE_LINUX_DEFAULT=""' "$T/etc/default/grub" \
    || fail "grub flat: commented example kept"
r grub-cmdline || fail "grub-cmdline flat re-run"
[ "$(grep -c '^GRUB_CMDLINE_LINUX_DEFAULT=' "$T/etc/default/grub")" -eq 1 ] \
    || fail "grub flat: GRUB_CMDLINE_LINUX_DEFAULT once"
[ "$(grep -c '^GRUB_CMDLINE_LINUX=' "$T/etc/default/grub")" -eq 1 ] \
    || fail "grub flat: GRUB_CMDLINE_LINUX once"
pass "grub-cmdline (flat)"

echo "== grub-cmdline (LVM: rd.lvm.vg, active line replaced, duplicate dropped)"
mkdir -p "$T2/etc/default"
cat > "$T2/etc/default/grub" <<'X'
GRUB_DISTRIBUTOR="Gentoo"
GRUB_CMDLINE_LINUX="stale=1"
GRUB_CMDLINE_LINUX="stale=2"
GRUB_DISABLE_LINUX_PARTUUID=false
X
bash "$S" --config "$CFG_LVM" "$T2" grub-cmdline >/dev/null 2>&1 || fail "grub-cmdline lvm"
grep -qx 'GRUB_CMDLINE_LINUX_DEFAULT="quiet splash"' "$T2/etc/default/grub" \
    || fail "grub lvm: GRUB_CMDLINE_LINUX_DEFAULT"
grep -qx 'GRUB_CMDLINE_LINUX="rd.lvm.vg=no-such-vg-test"' "$T2/etc/default/grub" \
    || fail "grub lvm: rd.lvm.vg"
[ "$(grep -c '^GRUB_CMDLINE_LINUX=' "$T2/etc/default/grub")" -eq 1 ] \
    || fail "grub lvm: duplicate active line dropped"
pass "grub-cmdline (LVM)"

echo "== grub-refresh (Portage hook: grub-install for both EFI images)"
b="$T/etc/portage/bashrc"
r grub-refresh || fail "grub-refresh"
[ "$(stat -c '%a' "$b")" = "644" ] || fail "grub-refresh: mode"
first=$(cat "$b")
r grub-refresh || fail "grub-refresh re-run"
[ "$(cat "$b")" = "$first" ] || fail "grub-refresh: re-run changed the file"
# Call the hook the way Portage does, with stand-ins for the commands it uses.
# hook <category/package> <ESP mounted: 0|1> <grub-install exit code> [ROOT]
hook() {
    # shellcheck disable=SC2016  # expanded by the inner bash
    env CATEGORY="${1%/*}" PN="${1#*/}" MNT="$2" RC="$3" ROOT="${4-/}" bash -c '
        mountpoint() { [ "$*" = "-q /efi" ] && [ "$MNT" = 1 ]; }
        grub-install() { echo "grub-install $*"; return "$RC"; }
        einfo() { :; }
        ewarn() { echo "ewarn: $*"; }
        . "$1"
        post_pkg_postinst' _ "$b"
}
both="grub-install --target=x86_64-efi --efi-directory=/efi --bootloader-id=GRUB --no-nvram
grub-install --target=x86_64-efi --efi-directory=/efi --removable --no-nvram"
out=$(hook sys-boot/grub 1 0) || fail "grub-refresh: hook exit code"
[ "$out" = "$both" ] || fail "grub-refresh: both images refreshed (got: $out)"
out=$(hook app-misc/hello 1 0) && [ -z "$out" ] || fail "grub-refresh: other packages untouched"
out=$(hook sys-boot/grub 1 0 /mnt/other) && [ -z "$out" ] || fail "grub-refresh: another ROOT untouched"
out=$(hook sys-boot/grub 0 0) || fail "grub-refresh: a missing ESP must not fail the emerge"
[[ $out == *"NOT refreshed"* && $out != *grub-install\ --target* ]] \
    || fail "grub-refresh: a missing ESP must warn and not install (got: $out)"
out=$(hook sys-boot/grub 1 1) || fail "grub-refresh: a failing grub-install must not fail the emerge"
[ "$(grep -c '^ewarn: grub-install .* failed' <<< "$out")" -eq 2 ] \
    || fail "grub-refresh: each failing grub-install warns (got: $out)"
# The hook must refresh what S7 installs: same target, ESP and bootloader id.
grep -q 'grub-install --target=x86_64-efi --efi-directory=/efi --bootloader-id=GRUB' \
    "$(dirname "$S")/../skills/70-bootable.md" || fail "grub-refresh: S7 installs with other options"
# A bashrc of the machine's owner is refused and stays as it is.
mkdir -p "$T2/etc/portage"
printf 'pre_src_unpack() { :; }\n' > "$T2/etc/portage/bashrc"
if bash "$S" --config "$CFG_LVM" "$T2" grub-refresh >/dev/null 2>&1; then
    fail "grub-refresh must refuse a bashrc it did not write"
fi
[ "$(cat "$T2/etc/portage/bashrc")" = 'pre_src_unpack() { :; }' ] \
    || fail "grub-refresh: foreign bashrc changed"
pass "grub-refresh"

echo "== all (leaves the two S7 renderers out)"
# Some renderers fail in an empty root (no zoneinfo); the others still run.
mkdir -p "$T/all"
bash "$S" --config "$CFG" "$T/all" all >/dev/null 2>&1
[ -f "$T/all/etc/hostname" ] || fail "all: rendered nothing"
[ -e "$T/all/etc/portage/bashrc" ] && fail "all must leave grub-refresh to S7"
[ -e "$T/all/etc/default/grub" ] && fail "all must leave grub-cmdline to S7"
pass "all"

echo "== lvm-unit (renamed fallback unit, not the udev transient name)"
bash "$S" --config "$CFG_LVM" "$T2" lvm-unit >/dev/null 2>&1 || fail "lvm-unit"
fu="$T2/etc/systemd/system/lvm-boot-activate-no-such-vg-test.service"
[ -f "$fu" ] || fail "lvm-unit: renamed unit file"
[ -e "$T2/etc/systemd/system/lvm-activate-no-such-vg-test.service" ] \
    && fail "lvm-unit: old udev-colliding name must not be written"
grep -qx 'TimeoutStartSec=90' "$fu" || fail "lvm-unit: timeout"
grep -qx 'ExecStart=/sbin/lvm vgchange -ay no-such-vg-test' "$fu" || fail "lvm-unit: exec"
grep -qx 'WantedBy=sysinit.target' "$fu" || fail "lvm-unit: wantedby"
pass "lvm-unit"

echo "== dracut (flat conf + portable 99, both always written)"
r dracut || fail "dracut"
grep -qx 'kernel_cmdline="root=/dev/sda3"' "$T/etc/dracut.conf.d/conf.conf" || fail "dracut root="
grep -qx 'hostonly="no"' "$T/etc/dracut.conf.d/99-server-setup.conf" || fail "dracut portable"
! grep -q 'add_dracutmodules' "$T/etc/dracut.conf.d/99-server-setup.conf" || fail "dracut must not add lvm on flat"
pass "dracut"

echo "== package.license exact"
r license || fail "license"
[ "$(cat "$T/etc/portage/package.license")" = "sys-kernel/linux-firmware linux-fw-redistributable" ] || fail "license"
pass "license"

echo "== atomic write leaves no .tmp"
leftover=$(find "$T" "$T2" -name '*.tmp' 2>/dev/null | wc -l)
[ "$leftover" -eq 0 ] || fail "$leftover leftover .tmp files"
pass "atomic"

echo
[ "$FAILED" -eq 0 ] && echo "ALL PASS" || echo "FAILURES"
exit "$FAILED"
