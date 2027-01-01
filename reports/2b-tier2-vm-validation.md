# Tier-2 VM validation — unit 2b (S3 `30-base` + S7 `70-bootable`)

- **Date:** 2026-12-12
- **Harness:** `gentoo-bootstrap/vm-harness` (rootless QEMU/KVM, OVMF UEFI)
- **Config:** `/root/configs/vm-lvm.noml` (rendered from `config/example.noml`; `PRIMARY_DRIVE=/dev/nvme0n1`, `ARGPY=/mnt/gentoo`, LVM `vg00` = swap(auto) + root(ext4))
- **Stage3:** `stage3-amd64-systemd-20261206T170153Z.tar.xz` (sha256 `4b1907fd…f70`)
- **Verdict: PASS — all 9 steps passed; `check-decoy` PASS; no regressions.**

## Step-by-step

| # | Step | Command (in-guest) | Result |
|---|------|--------------------|--------|
| 1 | Boot | `vm.sh up --fresh` | **PASS** — blank target, new decoy/NVRAM, ssh up, repo + configs synced |
| 2 | Provision (LVM) | `scripts/provision-disk.sh provision --config /root/configs/vm-lvm.noml --target /dev/nvme0n1` | **PASS** |
| 3 | Stage3-fetch | `scripts/stage3-fetch.sh /mnt/gentoo /mnt/cache/stage3-…20261206T170153Z.tar.xz 4b1907fd…` | **PASS** |
| 4 | S3 (30-base) | `chroot-phase.sh begin/exec…/end` (sync, profile, locale) | **PASS** |
| 5 | S7 (70-bootable) | `chroot-phase.sh begin/exec…/end` + `render-config.sh dracut` | **PASS** |
| 6 | Idempotence re-run | full S3 + S7 second pass | **PASS** |
| 7 | Clean mounts | `scripts/clean-mounts.sh /mnt/gentoo` | **PASS** |
| 8 | Decoy | `vm.sh check-decoy` | **PASS** (exit 0) |
| 9 | Power off | `vm.sh down` | **PASS** |

### 2. Provision — end state

- `nvme0n1p1` vfat 1G → mounted `/mnt/gentoo/efi`; `nvme0n1p2` LVM2_member
- `lvs`: `vg00/swap` 8G (auto-sized from the guest's 8G RAM), `vg00/root` 31G ext4
- `findmnt`: `/mnt/gentoo` ← `/dev/mapper/vg00-root` (ext4), `/mnt/gentoo/efi` ← `/dev/nvme0n1p1` (vfat)

### 3. Stage3-fetch — end state

- sha256 verified, extracted with `--xattrs-include --numeric-owner`
- Marker present: `/mnt/gentoo/etc/portage/make.conf` (507 B, the stage file)

### 4. S3 — commands and end state

- `begin`: all 5 health-gate checks passed. On the fresh tree the gate auto-synced
  the portage tree (webrsync, bounded 1800 s); ESP detected host-owned → not
  re-mounted, no ownership marker.
- `exec emerge-webrsync` → exit 0 ("Fetching most recent snapshot …").
- `exec ls -d /var/db/repos/gentoo` → present.
- `exec eselect profile set default/linux/amd64/23.0/systemd` → exit 0.
- Locale: host-side awk line-replace of `/etc/locale.gen` (target
  `en_US.UTF-8 UTF-8`, base `en_US`), `exec locale-gen` (compiled 2 locales),
  `eselect locale list` → `en_US.UTF-8` at index 4 → `exec eselect locale set 4`
  ("Setting LANG to en_US.UTF-8"), `exec env-update` after the eselect set.
- `end`: all tracked pgroups killed; LIFO unmount efi(skipped, host-owned)/run/sys/proc/dev.

End state:
- **(a) portage tree synced:** `/var/db/repos/gentoo` populated ✓
- **(b) profile set:** `readlink etc/portage/make.profile` →
  `../../var/db/repos/gentoo/profiles/default/linux/amd64/23.0/systemd`
  (contains `systemd`, major.minor 23.0 matches the stage) ✓
- **(c) locale configured:** `locale.gen` line 99 = `en_US.UTF-8 UTF-8` exactly
  once (no commented en_US siblings); `locale -a` lists `en_US.utf8`; LANG set
  via eselect index 4; `env-update` ran after the eselect set ✓
- Stage stub dir `/etc/portage/profile` still present ✓

### 5. S7 — commands and end state

- `begin`: 5/5 health-gate checks passed (tree present → no auto-sync).
- installkernel use-flags (form C, trimmed-line dedup + directory-form fold):
  stage3 shipped `/etc/portage/package.use` as an **empty directory** — the fold
  branch ran, removed it, and wrote the single file:
  ```
  sys-kernel/installkernel grub
  sys-kernel/installkernel dracut
  ```
  **(d) flags present, no duplicates** ✓
- `render-config.sh --config … /mnt/gentoo dracut`:
  `conf.conf` = `kernel_cmdline="root=/dev/vg00/root"`;
  `99-server-setup.conf` = portable pin (`hostonly="no"`,
  `add_dracutmodules+=" lvm "`) — **(e) dracut confs written** ✓
- ESP-is-vfat (host-side): `lsblk -f /dev/nvme0n1p1 -n -o FSTYPE` → `vfat` ✓
- In-chroot EFI check: `test -d /sys/firmware/efi/efivars` → exit 0 ✓
- `exec emerge --getbinpkg --verbose sys-boot/grub` → exit 0 (source build —
  no `binrepos.conf` in this unit, S4 out of scope).
- `exec grub-install --target=x86_64-efi --efi-directory=/efi --bootloader-id=GRUB`
  → exit 0.
- `exec mkdir -p /efi/EFI/BOOT && cp /efi/EFI/GRUB/grubx64.efi /efi/EFI/BOOT/bootx64.efi` → exit 0.
- `exec grub-mkconfig -o /boot/grub/grub.cfg` → exit 0.
- `end`: clean LIFO teardown; host-owned ESP left mounted.

End state:
- **(f) EFI images under `/efi/EFI`, NOT the root fs:**
  `/mnt/gentoo/efi/EFI/GRUB/grubx64.efi` (196608 B),
  `/mnt/gentoo/efi/EFI/BOOT/bootx64.efi` (196608 B);
  `/mnt/gentoo/EFI` does not exist ✓
- **(g) `grub.cfg` written:** `/mnt/gentoo/boot/grub/grub.cfg` (4505 B) ✓
- ESP still mounted after the phase (`findmnt /mnt/gentoo/efi`) ✓

### 6. Idempotence re-run (second pass of S3 + S7)

- `package.use`: exactly 2 lines, one per flag — **no duplicate use-flags lines** ✓
- `locale.gen`: exactly **one** target line (line 99) ✓
- `grub.cfg`: **byte-stable** — sha256 `f2d3ad18b102ae8b5f3a687ec799be639b62b39241219e6e808c1b056b6999e1`
  before and after the re-run ✓
- EFI tree unchanged: only `EFI/BOOT/bootx64.efi` + `EFI/GRUB/grubx64.efi` ✓

### 7. clean-mounts

- All `umount` failures (clean state) as expected; post-check: `mountpoint`
  negative for efi/dev/proc/sys/run/root; 0 `gentoo` entries in `/proc/mounts` ✓

### 8. check-decoy (safety-critical)

- `[vm-harness] check-decoy: PASS (decoy disk unchanged)`, exit 0 ✓

### 9. Power off

- `vm.sh down` → `VM stopped`, exit 0 ✓

## Notes / deviations from the brief (none change the outcome)

1. **grub-install form.** The brief paraphrases the command as
   `grub-install --root-directory="$ROOT" --efi-directory=/efi …` (host-side
   form). The skill's exact form is in-chroot
   `grub-install --target=x86_64-efi --efi-directory=/efi --bootloader-id=GRUB`;
   a `--root-directory` inside the chroot would reference a nonexistent path
   (chroot root is `/`). The skill's form was executed; the asserted end-state
   (images under `/efi/EFI`, none on the root fs) is identical.
2. **Dracut render on the LVM layout.** `70-bootable.md` §4.2 says the dracut
   render is the flat arm only (LVM: skip — `/etc/kernel/cmdline` from S5 is the
   boot path; S5 is out of scope for this unit). The brief explicitly listed
   `render-config.sh dracut` as a step, and the skill itself notes an LVM run is
   "idempotent, harmless", so it was executed as a renderer check. `conf.conf`
   was written with `root=/dev/vg00/root`.
3. **`package.use` directory-form fold** was exercised for real: stage3 ships an
   empty `package.use/` directory; the fold branch removed it and produced the
   single-file form.
4. `grub.cfg` has no menu entries (no kernel installed — S5 out of scope); the
   unit-2b assertion is that the file is written and byte-stable across re-runs,
   which holds.
