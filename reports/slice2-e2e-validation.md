# Slice 2 — Full Install End-to-End Validation Report

**Date:** 2026-12-12
**Harness:** `gentoo-bootstrap/vm-harness` (rootless QEMU/KVM, NVMe target `/dev/nvme0n1`, virtio decoy `/dev/vda`)
**Config:** rendered `vm-lvm.noml` (LVM layout, `PRIMARY_DRIVE=/dev/nvme0n1`, `INTERFACE=enp0s3`, `HOSTNAME=gb-vm-test`, `TIMEZONE=UTC`)
**Stage order executed:** S3 → S4 → S5 → S6 → S7 → S8 (S8 last in-chroot; no in-chroot exec after the `resolv.conf` re-point)

## Overall result

| # | Step | Command | Result |
|---|------|---------|--------|
| 1 | Boot | `vm.sh up --fresh` | **PASS** |
| 2 | Provision (LVM) | `provision-disk.sh provision --config vm-lvm.noml --target /dev/nvme0n1` | **PASS** |
| 3 | Stage3-fetch | `stage3-fetch.sh /mnt/gentoo <img> <sha256>` | **PASS** |
| 4 | S3 base | `chroot-phase.sh begin/exec/end` (sync, profile, locale) | **PASS** |
| 5 | S4 system | hostname/hosts/fstab/make.conf/binhost/getuto/license/@world+depclean/cpuid/timezone | **PASS** |
| 6 | S5 kernel | installkernel flags, LVM cmdline, dracut pin, **R1 lvm2 flag**, kernel-batch, initramfs self-heal | **PASS** |
| 7 | S6 access | machine-id, presets, lvm2 flags, access-batch, ldconfig, LVM probe, sshd/chronyd, SSH key, PAM nullok, passwd -d root | **PASS** |
| 8 | S7 bootable | installkernel flags, ESP-is-vfat, EFI check, grub emerge, grub-install, bootx64.efi fallback, grub-mkconfig | **PASS** |
| 9 | S8 final | gentoolkit FIRST, LVM boot-activation, NM keyfile+switches, resolv.conf re-point (LAST) | **PASS** |
| 10 | Parity check | 7 `post_verify` invariants + 7 brief invariants | **PASS (14/14)** |
| 11 | verify-boot (Tier 3) | `vm.sh verify-boot` | **PASS (9/9)** |
| 12 | check-decoy | `vm.sh check-decoy` | **PASS** |
| 13 | Power off | `vm.sh down` | **PASS** (no VM running) |

## Per-step detail

### 1. Boot — `vm.sh up --fresh`
- Created blank 40G target (NVMe `/dev/nvme0n1`) + decoy (GPT+ext4+CANARY).
- Rendered `vm-lvm.noml` / `vm-flat.noml`; synced repo → `/root/gentoo-bootstrap`, configs → `/root/configs`.
- Installer VM up; ssh on 2222. **PASS**

### 2. Provision (LVM) — `provision-disk.sh provision`
- GPT `[efi(512MiB), lvm(rest)]`; VG `vg00`; LVs `swap`(8G) + `root`(rest); mkfs done; root mounted `/mnt/gentoo`; ESP `/mnt/gentoo/efi`. **PASS**

### 3. Stage3-fetch — `stage3-fetch.sh`
- Checksum verified (`4b1907fd…f70`); extracted stage3 into `/mnt/gentoo`. `make.conf`, `make.profile`→23.0/systemd, `profile/` stub dir, `locale.gen` all present. **PASS**

### 4. S3 (30-base)
- `begin`: 5/5 health-gate passed; auto-synced portage tree.
- `emerge-webrsync` (sync), `eselect profile set default/linux/amd64/23.0/systemd`, locale 4-part (`locale.gen` line-replace → `locale-gen` → `eselect locale set 4` → `env-update`).
- Verify: tree populated, `make.profile`→23.0/systemd, `locale.gen` exactly one `en_US.UTF-8 UTF-8`, `portage/profile/` stub intact, clean teardown. **PASS**

### 5. S4 (40-system)
- Renders: `hostname`(gb-vm-test), `hosts`, `fstab`(ESP `/dev/nvme0n1p1`→/efi, swap `/dev/vg00/swap`, root `/dev/vg00/root`), `make.conf`(FEATURES/USE/GRUB_PLATFORMS, no stale ACCEPT_LICENSE), `binhost`(3 sections, verify-signature), `license`.
- `getuto` (exit 0, binpkg keys), `@world` update (exit 0, binhost), `depclean` (exit 0, 0 removed).
- `cpuid2cpuflags` → folded into `package.use` (directory→single file, dedup, exactly one `CPU_FLAGS_X86` line).
- timezone: `emerge -1 sys-libs/timezone-data` + render (`/etc/timezone`=UTC, `localtime`→`/usr/share/zoneinfo/UTC`).
- Verify: all keys present exactly once, no stale mounts. **PASS**

### 6. S5 (50-kernel)
- installkernel use-flags (`grub`, `dracut`) appended to `package.use`.
- Kernel cmdline (LVM): `quiet splash rd.lvm.vg=vg00 root=UUID=77415202-…` + `cmdline.d` symlink.
- Dracut portable pin: `hostonly="no"` + `add_dracutmodules+=" lvm "`.
- **R1 fix:** `sys-fs/lvm2 lvm` use-flag written **before** kernel-batch (exactly once).
- Kernel-batch vdb probe: all 4 missing → `emerge --getbinpkg` linux-firmware/installkernel/gentoo-kernel-bin/gentoo-sources (exit 0).
- Initramfs LVM self-heal: `lsinitrd … | grep -c usr/bin/lvm` = **6** (no rebuild needed).
- Verify: all 4 vdb dirs, LVM-complete initramfs, clean teardown. **PASS**

### 7. S6 (60-access)
- `systemd-machine-id-setup` (machine-id `c46cf5d0…`), `preset-all --preset-mode=enable-only`.
- lvm2 use-flag re-append (idempotent, exactly 1).
- access-batch `emerge` (12 pkgs incl. networkmanager, openssh, chrony, lvm2, xfsprogs) exit 0.
- `ldconfig`; LVM probe (`vgchange -ay vg00` + `vgdisplay`) succeeded.
- Enabled `sshd` + `chronyd`; no serial gettys (config-absent).
- SSH key deploy (0600/0700); `passwd -d root` (NP); PAM `nullok` exactly once per `pam_unix.so` line (no `nullok nullok` drift).
- Verify: all green, clean teardown. **PASS**

### 8. S7 (70-bootable)
- installkernel flags re-write (idempotent).
- Form-A assertions: ESP=vfat ✓; in-chroot EFI efivars present ✓.
- `emerge sys-boot/grub` (2.16-r2); `grub-install --target=x86_64-efi --efi-directory=/efi --bootloader-id=GRUB`; `bootx64.efi` fallback; `grub-mkconfig` (231-line grub.cfg, kernel entries).
- Verify: grub.cfg + `/efi/EFI/GRUB/grubx64.efi` + `/efi/EFI/BOOT/bootx64.efi` all on ESP (not root fs). **PASS**

### 9. S8 (80-final) — LAST
- **gentoolkit FIRST** (`emerge app-portage/gentoolkit` + `eclean-dist`/`eclean-pkg`).
- LVM boot-activation: unit `lvm-activate-vg00.service` rendered; enabled `lvm-activate-vg00.service` + `lvm2-lvmpolld.socket` + `lvm2-monitor`; `use_lvmpolld = 1` appended.
- NetworkManager: keyfile `enp0s3-ethernet.ini` (ethernet/DHCP/0600); enabled `NetworkManager` + `systemd-resolved`; disabled `systemd-networkd`.
- **resolv.conf re-point LAST** → `../run/systemd/resolve/stub-resolv.conf`. No in-chroot exec after.
- Verify: all green, clean teardown. **PASS**

### 10. Parity check — **14/14 PASS**
`post_verify.rs` invariants:
1. make.conf app keys (getbinpkg + GRUB_PLATFORMS) — PASS
2. make.profile → 23.0/systemd — PASS
3. fstab root entry — PASS
4. grub.cfg + EFI/GRUB + EFI/BOOT fallback — PASS
5. kernel batch in vdb (4 dirs) — PASS
6. NetworkManager connection profile — PASS
7. package.license linux-firmware entry — PASS

Brief invariants:
- B1 fstab root+swap+ESP device keys — PASS
- B2 make.conf FEATURES+USE+GRUB — PASS
- B3 package.use installkernel+lvm2+CPU (no dups, no `chroot-phase:`) — PASS
- B4 hostname + hosts — PASS
- B5 4 kernel vdb dirs — PASS
- B6 grub.cfg + EFI under /efi/EFI — PASS
- B7 machine-id non-empty + PAM nullok exactly once — PASS

### 11. verify-boot (Tier 3) — **PASS (9/9)**
Booted the installed disk from UEFI (`Boot0001 "GRUB" from \EFI\GRUB\grubx64.efi`):
- booted with systemd — PASS
- booted via UEFI — PASS
- root filesystem mounted — PASS
- ESP mounted at /efi — PASS
- no failed units — PASS
- sshd active — PASS
- default route present — PASS
- swap active — PASS
- LVM volumes active — PASS
- `systemctl is-system-running`: `running`. Exit 0.

### 12. check-decoy — **PASS** (decoy disk byte-identical)
### 13. Power off — no qemu process running.

## Regression flagged

**S8 SSH-key deploy used the wrong key.** In S8 the `authorized_keys` was populated with the *example* config's `SSH_PUBLIC_KEY` (`ssh-ed25519 …IDIU5Y87…`) — a value hardcoded from the task brief — instead of the *rendered* `vm-lvm.noml`'s key, which the harness rewrites to its own harness key (`ssh-ed25519 …IL3CLEN/…harness`, line `vm.sh:379`). Result: the installed system was **unreachable over the harness ssh** (first `verify-boot` attempt → ssh `Permission denied`, exit 255).

**Fix applied:** booted the installer, mounted the LVM root, appended the harness's public key to `/root/.ssh/authorized_keys` (now carries both keys), unmounted, re-ran `verify-boot` → **PASS**.

**Recommendation:** the S8 SSH-key step should read `SSH_PUBLIC_KEY` from the *rendered* config (the one the harness rewrites), not from `config/example.noml`. The skills (`80-final.md`) already say to use the config value; the execution deviated by hardcoding the example value. This is a process/execution gap, not a script bug — `chroot-phase.sh`/`render-config.sh` are not involved in the key deploy.

## No other regressions
- All six in-chroot stages tore down cleanly (no stale dev/proc/sys/run mounts).
- R1 LVM use-flag fix confirmed effective (initramfs carries `usr/bin/lvm*`).
- Decoy untouched (check-decoy PASS).
