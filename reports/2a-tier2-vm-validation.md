# Tier-2 VM Validation — Unit 2a: `chroot-phase.sh` + `render-config.sh` (LVM)

Date: 2026-12-12 · Harness: rootless QEMU/KVM (Gentoo minimal ISO 20261206, OVMF/UEFI)
Target: `/dev/nvme0n1` (40G, nvme) · Decoy: `/dev/vda` (1G) · Config: rendered `vm-lvm.noml` (PRIMARY_DRIVE=/dev/nvme0n1)

## Verdict

**2 showstopper-class bugs found (plus 1 silent-failure pattern). Health gate cannot pass; binhost INI never written while the script reports success. All other end-states verified correct. Decoy untouched (PASS).**

| # | Step | Result |
|---|------|--------|
| 1 | `vm.sh up --fresh`, SSH reachable | PASS |
| 2 | scripts+config in VM, required tools | PASS (harness `up --fresh` auto-syncs repo→/root/gentoo-bootstrap, configs→/root/configs; all Slice-1 tool deps present; stage3 chroot supplies emerge/locale-gen/systemctl) |
| 3 | `provision-disk.sh provision` (LVM) | PASS |
| 4 | `stage3-fetch.sh` | PASS |
| 5 | `chroot-phase.sh begin` — 5-check health gate | **FAIL (bug 1, deterministic)** |
| 6 | `exec` ok + timeout | PASS (mechanics) — diagnostics lost (bug 2) |
| 7 | `chroot-phase.sh end` | PASS |
| 8 | `render-config.sh all` — exact bytes | **10/11 PASS; binhost INI missing (bugs 3a+3b)** |
| 9 | Idempotence re-run (begin+end) | PASS (same deterministic gate failure) |
| 10 | `clean-mounts.sh` | PASS |
| 11 | `check-decoy` | **PASS (safety-critical)** |
| 12 | `vm.sh down` | PASS |

## Step detail

### 1–2. Boot + sync — PASS
`vm.sh up --fresh`: fresh 40G target, fresh decoy + canary hash, ISO boot under UEFI, SSH on port 2222. Harness auto-synced repo and rendered configs (the `vm.sh sync` path — the scp step is harness-native). In-guest tool check: bash, blkid, lvs, sgdisk, mkfs.ext4, mkfs.vfat, mount, umount, chroot, ping, df, free, eselect, grub-install, grub-mkconfig, sha256sum, tar, wget, python3, timeout, udevadm all present. `emerge`/`locale-gen`/`systemctl`/`dracut` absent on the live ISO — as expected; they exist in the stage3 tree (chroot) and are Slice 3–4 work. `setpriv` absent → exec wrapper uses the `timeout` path (correct, primary).

### 3. Provision (LVM) — PASS
```
provision-disk: device identity: target='/dev/nvme0n1' config PRIMARY_DRIVE='/dev/nvme0n1'
… sgdisk GPT, pvcreate /dev/nvme0n1p2, vgcreate vg00, lvcreate swap (8G auto from 16G RAM), root (31G ext4)
provision-disk: root_fs_uuid=719507f9-3a3e-4e16-9c73-45b7780c4305
provision-disk: efi_partuuid=a1b2c3d4-e5f6-4a5b-8c9d-0e1f2a3b4c5d
provision-disk: mounted root /dev/vg00/root -> /mnt/gentoo and ESP /dev/nvme0n1p1 -> /mnt/gentoo/efi   (exit 0)
```
End state: `nvme0n1p1` 1G vfat PARTUUID=a1b2c3d4… (config), `nvme0n1p2` 39G LVM2 PARTUUID=b2c3d4e5… (config), `vg00/swap` 8G + `vg00/root` 31G active, root+ESP mounted, swap on. Decoy untouched.

### 4. stage3-fetch — PASS
Checksum verified against pinned sha256, extracted into `/mnt/gentoo`. Marker `/mnt/gentoo/etc/portage/make.conf` present (507B stage make.conf).

### 5. `begin` — FAIL (bug 1)
```
chroot-phase: mounted dev/proc/sys/run at /mnt/gentoo/{dev,proc,sys,run}
chroot-phase: ESP already mounted … host-owned; end will not unmount it
chroot-phase: health gate 1/5: DNS resolution (ping -c1 -W2 google.com)          ← PASS
chroot-phase: health gate 2/5: portage tree (/var/db/repos/gentoo)              ← auto-sync via webrsync PASS
chroot-phase: health gate 3/5: eselect profile list                             ← PASS
chroot-phase: health gate 4/5: disk space on / (min_root_free_gb=5)
chroot-phase: ERROR: Environment Health Gate failed: Invalid disk space output (orchestrator.rs:720-724)
BEGIN_EXIT=1
```
Check 2 auto-sync worked (stage ships **no** portage tree — `var/db/repos` empty; webrsync populated it).
Checks 1,2,3 pass. **Check 4 fails deterministically — root cause below (bug 1).** Check 5 (memory) is unreachable.
The `df` probe itself is fine: standalone `exec -- df -Pk / | awk 'NR==2 {print $4}'` → `28128412`, rc 0.

### 6. `exec` — PASS (mechanics), diagnostics lost (bug 2)
- `exec -- emerge --version`: rc 0, output `Portage 3.0.83 (python 3.14.10-final-0, default/linux/amd64/23.0/systemd, gcc-16, glibc-2.43-r4, 6.18.65 x86_64)` — correct chroot execution, pgid tracked.
- `exec -- sleep 3600 --timeout 5`: elapsed 5s, rc 1, no surviving `sleep 3600` — timeout fired, group killed.
- **Discrepancy:** the expected stderr `WARNING: bounded command timed out after 5s` and the `die` message are absent. Root cause: bug 2 (stderr persistently redirected to /dev/null from line `exec 3<&- 2>/dev/null` onward — proven with file-based markers; the shell is alive, just silent. Exit codes are correct.)

### 7. `end` — PASS
```
chroot-phase: killing 21 tracked process group(s) from /mnt/gentoo/.chroot-phase.pids
chroot-phase: SIGTERM -> process group …(×21, dead groups no-op)
chroot-phase: tracked groups killed; removed /mnt/gentoo/.chroot-phase.pids
chroot-phase: unmounting in LIFO order (efi, run, sys, proc, dev)
chroot-phase: ESP at /mnt/gentoo/efi is host-owned (no ownership marker); leaving it mounted
chroot-phase: /mnt/gentoo/{run,sys,proc,dev} unmounted
chroot-phase: END complete   (exit 0)
```
End state: dev/proc/sys/run not mounted; ESP mounted (host-owned by provision — correct per design); pidfile gone; no sleep processes.

### 8. `render-config.sh all` — 10/11 PASS, binhost FAIL
Byte-exact verification (`cat -A`) of each rendered file:

| File | Result |
|------|--------|
| `/etc/fstab` | PASS — device-key form: `/dev/nvme0n1p1→/efi vfat umask=0077,tz=UTC 0 2`, `/dev/vg00/swap→none swap sw 0 0`, `/dev/vg00/root→/ ext4 defaults,noatime 0 1` (tabs, trailing NL correct) |
| `/etc/portage/make.conf` | PASS — stage content preserved; `GRUB_PLATFORMS="efi-64"`, `FEATURES="${FEATURES} getbinpkg binpkg-request-signature"`, `USE="${USE} dist-kernel networkmanager"` appended once |
| `/etc/portage/binrepos.conf` | **FAIL — file never written; stage's DIRECTORY left in place (bugs 3a+3b)** |
| `/etc/hostname` | PASS — `gb-vm-test` |
| `/etc/hosts` | PASS — `127.0.0.1  gb-vm-test localhost` / `::1        gb-vm-test localhost` |
| `/etc/timezone` + `/etc/localtime` | PASS — `UTC`; symlink → `/usr/share/zoneinfo/UTC` |
| `/etc/kernel/cmdline` + `/etc/cmdline.d/00-installkernel.conf` | PASS — `quiet splash rd.lvm.vg=vg00 root=UUID=719507f9-3a3e-4e16-9c73-45b7780c4305` (UUID matches blkid); symlink correct |
| `/etc/dracut.conf.d/conf.conf` | PASS — `kernel_cmdline="root=/dev/vg00/root"` |
| `/etc/dracut.conf.d/99-server-setup.conf` | PASS — hostonly="no", `add_dracutmodules+=" lvm "` |
| `/etc/portage/package.license` | PASS — `sys-kernel/linux-firmware linux-fw-redistributable` |
| `/etc/systemd/system/lvm-activate-vg00.service` | PASS — exact unit (TimeoutStartSec=90, `ExecStart=/sbin/lvm vgchange -ay vg00`, WantedBy=sysinit.target) |
| `/etc/NetworkManager/system-connections/enp0s3-ethernet.ini` | PASS — mode **0600**; `[connection] id=enp0s3-ethernet type=ethernet`, `[ipv4] method=auto` |

**Binhost failure detail:** stage3 ships `/etc/portage/binrepos.conf` as a **directory** (drop-in dir with the stage's own `gentoo.conf`: priority=1, sync-uri without trailing slash). The renderer's `mv -T binrepos.conf.tmp → binrepos.conf` cannot overwrite a directory → `mv` fails → `die` in `atomic_write_from_stdin` → but the function runs as the **last element of a pipeline (subshell)**, so `exit 1` only kills the subshell; the pipeline failure is then swallowed by the conditional `if render_entry` context (set -e suspended), and `render_binhost` proceeds to `log "rendered …"` + `return 0`. End state: script exits 0, final report lists `binhost` as rendered, **no binhost INI exists**, the config's sync-uri is absent from the target.

### 9. Idempotence (second begin+end) — PASS
Second `begin`: mounts established fresh (no duplicate stacks — exactly 1 root mount, dev/proc/sys/run single), ESP recognized host-owned. Health gate fails at check 4 **again, identically** (bug 1 is deterministic, not state-dependent). Second `end`: kills the 4 tracked gate groups, removes pidfile, LIFO unmount, exit 0. Clean end state.

### 10. `clean-mounts.sh /mnt/gentoo` — PASS
`clean-mounts: /mnt/gentoo is free of stale mounts (efi + dev/proc/sys/run detached, udev settled)`, exit 0, zero mounts under /mnt/gentoo. (Note: takes the root **directory**, not a device — first attempt with `/dev/nvme0n1` correctly rejected, exit 2.)

### 11. `check-decoy` — **PASS**
`[vm-harness] check-decoy: PASS (decoy disk unchanged)` — byte-identical canary. Safety intact.

### 12. `vm.sh down` — PASS (ACPI power-off, clean)

## Bugs

### Bug 1 — FATAL: health-gate stdout pollution (`chroot-phase.sh`, `exec_bounded`)
`log "tracked process group $wrapper_pid -> …"` writes to **stdout** — the channel the health gate captures as the probe value:
```
kb=$(exec_bounded "$root" 30 "df -Pk / | awk 'NR==2 {print $4}'" 2>/dev/null | tr -d '[:space:]')
```
Measured (instrumented copy):
```
DEBUG disk: kb=[chroot-phase:trackedprocessgroup5373->/mnt/gentoo/.chroot-phase.pids28128412]
```
The value can never match `^[0-9]+$` → "Invalid disk space output" → `begin` **always** fails at check 4/5. Memory check 5/5 would fail identically. Fix: route that line to stderr (use `warn`), and update `test-chroot-phase.sh` line 29 — the unit test captures `2>&1` and greps for the line, so it currently **codifies the leak** as expected behavior and cannot catch it.

### Bug 2 — diagnostics silently swallowed (`chroot-phase.sh`, `exec_bounded`, 4 sites)
`exec 3<&- 2>/dev/null || true` (and `4<&-`; plus the two fail-closed sites at the `read`/`printf 'go'` guards) — a bare `exec` with redirections is a **persistent** shell redirection: from that line on, the script's stderr is /dev/null for the rest of its life. Proven with file-based markers (MARK-A visible on stderr before the close; MARK-B/C only appear when written to a file). Effect: the timeout `WARNING`, the `die "exec timed out or was killed…"` message, and any later diagnostics vanish; exit codes remain correct (124→die→1). Fix: drop the `2>/dev/null` (closing an open fd cannot fail), or guard without the persistent redirection.

### Bug 3 — render-config: binhost INI silently not written (`render-config.sh`)
Two compounding defects:
- **3a (data):** the target reality is that stage3 ships `/etc/portage/binrepos.conf` as a directory (drop-in convention, with the stage's own `gentoo.conf`). The renderer's atomic `mv -T` cannot replace a directory → the write fails. The renderer must explicitly handle an existing directory (decide semantics: replace, or write into the drop-in dir — the Rust reference's behavior here needs checking).
- **3b (error handling, general):** `atomic_write_from_stdin` is invoked as the last element of a pipeline in every renderer (`{ … } | atomic_write_from_stdin …`), i.e. in a subshell. Its `die`/`exit 1` only terminates the subshell; the pipeline's non-zero status is then invisible to `set -e` inside the conditional `if render_entry` branch — so **any** atomic-write failure in any renderer is converted into a success report. The "collect failures, non-zero exit" policy is unreachable for write failures. Fix: check the pipeline status (`{ … } | atomic_write_from_stdin … || return 1`) or restructure so the writer isn't in a subshell.

## Discrepancies vs expected end-state (summary)
1. `begin` end-state: health gate never completes (check 4 always fails) — bug 1.
2. `exec` timeout: no warning/die messages on stderr — bug 2 (behavior/exit codes correct).
3. `render-config all`: claims success; `/etc/portage/binrepos.conf` is the untouched stage directory, no INI with the config's sync-uri — bugs 3a+3b.

Everything else (provision layout, stage3, exec mechanics, pgid tracking, end's group-kill + LIFO unmount + host-owned-ESP semantics, idempotence, clean-mounts, all other rendered bytes incl. NM keyfile 0600, decoy integrity) matches the expected end-state.

## Artifacts
- VM state: powered off; target disk (provisioned, rendered) preserved at `/var/tmp/gentoo-bootstrap-vm/run/target.qcow2`; decoy verified.
- Instrumented copies (guest, /tmp): `cp-trace.sh` (kb/mb debug), `cp-mark*.sh` (fd-close markers) — used to prove bugs 1 and 2; not part of the repo.
