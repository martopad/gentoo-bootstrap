# Tier-2 VM validation — unit 2a re-run (post-fix)

Date: 2026-12-11 23:14–23:20 UTC · VM booted 23:14:23 · harness `vm-harness/` · config `vm-lvm.noml`
Purpose: confirm the 3 fixes from the first run (`reports/2a-tier2-vm-validation.md`) + no regressions.

**Verdict: ALL PASS — all 3 bugs verified fixed, no regressions, decoy intact.**

## Step results

| # | Step | Command | End state | Result |
|---|------|---------|-----------|--------|
| 1 | Boot | `vm.sh up --fresh` | installer VM up, ssh on 2222, repo+configs synced | PASS |
| 2 | Provision (LVM) | `provision-disk.sh provision --config /root/configs/vm-lvm.noml --target /dev/nvme0n1` | GPT: p1 vfat 1G (`/mnt/gentoo/efi`), p2 LVM2 39G; VG `vg00`: root 31G ext4 + swap 8G (active, SWAP on); both mounted | PASS |
| 3 | Stage3-fetch | `stage3-fetch.sh /mnt/gentoo /mnt/cache/stage3-amd64-systemd-20261206T170153Z.tar.xz 4b1907fd…` | checksum verified, extracted, marker present (`/mnt/gentoo/etc/portage/make.conf`); note stage3 ships `etc/portage/binrepos.conf/` **as a directory** (bug-3 precondition confirmed) | PASS |
| 4 | chroot begin | `chroot-phase.sh begin /mnt/gentoo --config …/vm-lvm.noml` | **all 5 health-gate checks pass** (see below) | PASS |
| 5 | exec timeout | `chroot-phase.sh exec /mnt/gentoo -- sleep 3600 --timeout 5` | timeout fired (exit 124), `WARNING: bounded command timed out` on **stderr** (see below); script `die`s by design (line 858) | PASS |
| 6 | chroot end | `chroot-phase.sh end /mnt/gentoo --config …/vm-lvm.noml` | 8 tracked groups SIGTERM'd, LIFO unmount (run/sys/proc/dev), pidfile removed, host-owned ESP left mounted, exit 0 | PASS |
| 7 | render-config | `render-config.sh --config …/vm-lvm.noml /mnt/gentoo all` | `binrepos.conf` is a **file** (546 B) with correct sync-uri (see below); all 11 rendered files verified (see regression table) | PASS |
| 8 | Idempotence re-run | `begin` + `end` again | health gate passes again (5/5), no duplicate mounts (mount table clean after end; only host-owned ESP remains), exit 0 both | PASS |
| 9 | clean-mounts | `clean-mounts.sh /mnt/gentoo` | no stale mounts: ESP + root LV detached (see note below), exit 0 | PASS |
| 10 | check-decoy | `vm.sh check-decoy` | **PASS** (decoy disk unchanged), exit 0 | PASS |
| 11 | Power off | `vm.sh down` | VM stopped, exit 0 | PASS |

## Bug 1 (FATAL) — health gate stdout pollution: FIXED

`chroot-phase.sh begin` output, checks 4 and 5 (previously FATAL) now pass:

```
chroot-phase: health gate 1/5: DNS resolution (ping -c1 -W2 google.com)
chroot-phase: health gate 2/5: portage tree (/var/db/repos/gentoo)
chroot-phase: portage tree missing; syncing (emerge-webrsync, fallback emerge --sync, timeout 1800s) (portage.rs:21-45)
chroot-phase: portage tree present after sync
chroot-phase: health gate 3/5: eselect profile list
chroot-phase: health gate 4/5: disk space on / (min_root_free_gb=5)
chroot-phase: health gate 5/5: memory on the target (min 1024 MB)
chroot-phase: health gate passed (DNS, portage tree, profile, disk space, memory)
chroot-phase: phase ready: /mnt/gentoo
```

All 5/5 checks pass. The `tracked process group` log is now on stderr (visible in step 5 stderr capture, not mixed into the probe channel).

## Bug 2 — silent stderr drop: FIXED

`exec … -- sleep 3600 --timeout 5`, stderr captured to a file:

```
--- stderr ---
chroot-phase: WARNING: no config file (--config absent)
chroot-phase: WARNING: tracked process group 4980 -> /mnt/gentoo/.chroot-phase.pids
chroot-phase: WARNING: bounded command timed out after 5s (exit 124)
chroot-phase: ERROR: exec timed out or was killed after 5s (exit 124); run chroot-phase.sh end to reclaim the mount
```

`WARNING: bounded command timed out after 5s (exit 124)` is present on stderr. The final `die` on timeout is intended design (`chroot-phase.sh:858`).

## Bug 3 (silent failure) — binhost dir clobber: FIXED

`render-config.sh … all` output for binhost:

```
render-config: WARNING: removing existing directory at /mnt/gentoo/etc/portage/binrepos.conf (stage3 drop-in)
render-config: rendered /etc/portage/binrepos.conf (sync-uri=https://distfiles.gentoo.org/releases/amd64/binpackages/23.0/x86-64/, v2=1 v3=1)
```

End state: `binrepos.conf` is a **regular file** (`-rw-r--r-- 546 bytes`), not a directory:

```
[gentoo]
priority = 9959
sync-uri = https://distfiles.gentoo.org/releases/amd64/binpackages/23.0/x86-64/
verify-signature = true
location = /var/cache/binhost/gentoo

[gentoo-x86-64-v2]
priority = 9979
sync-uri = https://distfiles.gentoo.org/releases/amd64/binpackages/23.0/x86-64-v2/
…
[gentoo-x86-64-v3]
priority = 9999
sync-uri = https://distfiles.gentoo.org/releases/amd64/binpackages/23.0/x86-64-v3/
```

`sync-uri` matches `binhost_url = "https://distfiles.gentoo.org/releases/amd64/binpackages/23.0/x86-64/"` in `vm-lvm.noml`; v2/v3 derived URLs correct. Script exit 0, no swallowed die.

## Regression check — all 11 rendered files

| Renderer | File | Verified content |
|---|---|---|
| license | `etc/portage/package.license` | `sys-kernel/linux-firmware linux-fw-redistributable` |
| make.conf | `etc/portage/make.conf` | form C: stage content preserved, keys appended once (`GRUB_PLATFORMS="efi-64"`, `FEATURES … getbinpkg binpkg-request-signature`, `USE … dist-kernel networkmanager`) |
| binhost | `etc/portage/binrepos.conf` | file, correct sync-uri (above) |
| fstab | `etc/fstab` | ESP `/dev/nvme0n1p1 /efi vfat`, `/dev/vg00/swap none swap`, `/dev/vg00/root / ext4` |
| hostname | `etc/hostname` | `gb-vm-test` |
| hosts | `etc/hosts` | `127.0.0.1 gb-vm-test localhost` / `::1 …` |
| timezone | `etc/timezone` + `etc/localtime` | `UTC` + symlink → `/usr/share/zoneinfo/UTC` |
| kernel | `etc/kernel/cmdline` + `etc/cmdline.d/00-installkernel.conf` | `quiet splash rd.lvm.vg=vg00 root=UUID=d5bba2c3-…` (UUID matches provisioned root fs); symlink → `/etc/kernel/cmdline` |
| dracut | `etc/dracut.conf.d/99-server-setup.conf` + `conf.conf` | portable (`hostonly="no"`, `add_dracutmodules+=" lvm "`); `kernel_cmdline="root=/dev/vg00/root"` |
| lvm-unit | `etc/systemd/system/lvm-activate-vg00.service` | oneshot, `vgchange -ay vg00`, WantedBy=sysinit.target |
| nm | `etc/NetworkManager/system-connections/enp0s3-ethernet.ini` | mode 0600, ethernet, ipv4 method=auto |

## Notes (not regressions)

1. **clean-mounts detaches the root LV too.** `clean-mounts.sh` step 3 is `umount -l "$root" || true` (port of lib.rs:205) — it unmounted the provisioner-owned `/mnt/gentoo` mount *and* the leftover ESP, silently (successful `umount` prints nothing; the `umount: … not mounted.` lines in the output are the loop's *second* iterations). The `etc/portage/binrepos.conf` "directory vanishing" after step 9 is expected: the efi dir lived on the root LV. Data integrity confirmed by remounting `/dev/vg00/root` afterwards — all rendered files intact, then re-unmounted clean.
2. **`exec` returns 1 on timeout** via `die` (line 858) — intended: an unfinished bounded command is a failure, and the caller must run `end` to reclaim mounts (step 6 verified the reclaim works).
3. **`render-config.sh` CLI** is `render-config.sh [--config FILE] root <entry|all>` — `all` is a target, not the root (first attempt `all /mnt/gentoo` was rejected with a clear usage error, exit 1; correct invocation succeeded).

## Safety

- `check-decoy`: **PASS** (decoy disk unchanged) — exit 0.
- VM powered off cleanly (`vm.sh down`, exit 0).
