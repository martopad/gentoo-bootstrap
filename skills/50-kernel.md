# S5 — Kernel (installkernel flags / cmdline / dracut pin / batch)

Stage `50-kernel`. **In-chroot** (the emerge + initramfs commands run inside
`$ROOT`; the portage-file writes are host-side). Pins the `installkernel` USE
flags, writes the LVM kernel cmdline, pins portable initramfs builds, runs the
kernel-batch emerge (skipped when the vdb says it already ran), and self-heals
the initramfs's LVM userland. Ports the Rust
`InstallationPhase::KernelPrerequisite` phase (`orchestrator.rs:331-394`).

Variables (from the config `FILE`): `$ROOT` = `ARGPY`, `$VG` =
`[LVM].volume_group` (LVM layout only), `$ROOT_LV` = `[LVM].root_lv` (LVM
layout only).

## 1. Preconditions

- S4 passed: the binary host is active (the binhost INI + `getuto` keyring +
  the early `@world` update already ran, so this batch gains binpkg access —
  `orchestrator.rs:332-334`).
- Running as root on the target (plan §0).
- Root mounted at `$ROOT` (S1).
- LVM layout: the VG is active on the host — the `kernel` render probes the
  root LV's fs UUID (`blkid`), and the self-heal inspects the built
  initramfs.

## 2. Idempotence form + probe

| Sub-step | Form | Probe |
|---|---|---|
| installkernel use-flags | **C — guarded** | trimmed-line dedup against `$ROOT/etc/portage/package.use`: append each of the two lines only if no trimmed line already equals it (`make_conf.rs:306-316`, directory fold `make_conf.rs:281-304`). |
| kernel cmdline | **B — convergent write** (LVM layout only) | none — always (re)rendered via `render-config.sh kernel`. **Do not** add a "skip if `/etc/kernel/cmdline` exists" probe: a stale cmdline points at the wrong `root=` / VG → no boot. |
| dracut portable pin | **B — convergent write** | none — `99-server-setup.conf` is always (re)rendered, **before** the kernel-batch emerge (the merge-time dracut build must already be portable, `kernel.rs:204-207`). |
| `@bootstrap` registration | **C — guarded** | `scripts/bootstrap-set.sh`: an atom is appended to `$ROOT/etc/portage/sets/bootstrap`, and `@bootstrap` to `$ROOT/var/lib/portage/world_sets`, only when no trimmed line already equals it (plan §7 item 12). Runs **before** the emerge, every run. |
| kernel-batch emerge | **A — skip-gate** | the vdb dirs: for each of the three packages, a `var/db/pkg/<cat>/<name>-<ver>/` directory under `$ROOT` (Portage's vdb is written only at merge completion, `orchestrator.rs:15-35`). All three present → **skip** the 15-20 min re-emerge; any missing → emerge. |
| initramfs LVM self-heal | **A — fact (assertion, with a one-shot repair)** (LVM layout only) | `lsinitrd <img> \| grep -c usr/bin/lvm` per image (`kernel.rs:343-361`). Zero → one `dracut --force` rebuild; still zero → **hard fail**. Never a skip: an LVM target whose initramfs lacks `lvm` hangs on first boot (`kernel.rs:243-256`). |

The two form-A sub-steps behave differently: the kernel batch is a **skip
gate** (the vdb fact), the self-heal is an **assertion with a bounded
repair** — it never skips the stage; it repairs or fails.

## 3. Setup

```sh
scripts/chroot-phase.sh begin "$ROOT" --config FILE
```

Ports the Rust run-phase preamble (`orchestrator.rs:600-746`): copies
`/etc/resolv.conf` into the chroot (`orchestrator.rs:614`), mounts
`dev`/`proc`/`sys`/`run` (`orchestrator.rs:615`), mounts the ESP at
`$ROOT/efi` when not already mounted (`orchestrator.rs:621-660`), and runs the
**5-check health gate** (`orchestrator.rs:662-746`).

## 4. Action

Ordering is the Rust's (`orchestrator.rs:345-391`): use-flags → cmdline (LVM)
→ dracut pin → `@bootstrap` registration → batch (skip-gated) → self-heal
(LVM). The file writes always run; only the emerge is gated.

1. **installkernel use-flags (C: guarded dedup-append).** Every phase that
   writes the installkernel flags writes **both** lines, so the file never
   drifts to a single flag (`orchestrator.rs:498-502`, `kernel.rs:80-88`):

   ```
   sys-kernel/installkernel grub
   sys-kernel/installkernel dracut
   ```

   The dedup is a **trimmed-line** comparison — a line counts as present when
   its trimmed form equals the target (`make_conf.rs:312`), not an exact-line
   `grep -Fxq`. And `package.use` may be a **directory** of files (the legacy
   per-topic form a stage may ship): fold its files into the single file first
   (line-oriented, so concatenation is equivalent) and remove the directory
   (`make_conf.rs:281-304`). Write the file atomically (`.tmp` + `rename`,
   plan §7 item 8):

   ```sh
   pkg_use="$ROOT/etc/portage/package.use"
   tmp="$pkg_use.tmp"
   # directory form: fold the stage-shipped files into the single file first
   # (make_conf.rs:281-304), then remove the directory
   if [ -d "$pkg_use" ]; then
     # per-file fold: a plain `cat -- *` glues a file that lacks a trailing
     # newline onto the next file's first line; add the missing newline per
     # file (make_conf.rs:286-299, the `push('\n')` at :291-292)
     : > "$tmp"
     for f in "$pkg_use"/*; do
       [ -f "$f" ] || continue
       cat -- "$f" >> "$tmp"
       [ -n "$(tail -c 1 "$tmp")" ] && echo >> "$tmp"
     done
     rm -rf "$pkg_use"
   else
     cat "$pkg_use" > "$tmp" 2>/dev/null || : > "$tmp"
   fi
   # trimmed-line dedup-append (make_conf.rs:312)
   for line in 'sys-kernel/installkernel grub' 'sys-kernel/installkernel dracut'; do
     if ! awk -v l="$line" '
           { s = $0; sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s) }
           s == l { f = 1; exit }
           END { exit !f }' "$tmp"; then
         printf '%s\n' "$line" >> "$tmp"
     fi
   done
   # atomic publish (plan §7 item 8)
   mv "$tmp" "$pkg_use"
   ```

2. **Kernel cmdline (B: convergent, LVM layout only).**
   *LVM layout:* always render:
   ```sh
   render-config.sh --config FILE "$ROOT" kernel
   ```
   Writes `/etc/kernel/cmdline` = `quiet splash rd.lvm.vg=$VG
   root=UUID=<probed fs uuid>` (device-path `root=` fallback when the UUID
   probe is empty) and the `/etc/cmdline.d/00-installkernel.conf` symlink →
   `/etc/kernel/cmdline` (port of `configure_kernel_cmdline`,
   `kernel.rs:99-157`; the call is **LVM-only** — `orchestrator.rs:354-356`).
   **This file is not read by GRUB**: `installkernel`'s `90-loaderentry`
   (systemd-boot loader entries) and UKI consume it. GRUB's `10_linux` emits
   its own `root=` (`/dev/mapper/<vg>-<root_lv>` when the root is an LVM
   abstraction) and never consults `/etc/kernel/cmdline`; the non-root
   parameters (`quiet splash rd.lvm.vg=$VG`) are fed to GRUB separately in S7
   via `render-config.sh … grub-cmdline` (after `sys-boot/grub` is emerged).
   *Flat layout:* nothing — the boot `root=` lives in the dracut
   `conf.conf` that S7 renders (`orchestrator.rs:511-517`), and GRUB emits
   `root=UUID=…` itself; `grub-cmdline` adds `quiet splash` in S7.
3. **Dracut portable pin (B: convergent).** Always (both layouts),
   **before** the kernel-batch emerge (`orchestrator.rs:358-363`):
   ```sh
   render-config.sh --config FILE "$ROOT" dracut
   ```
   Renders `/etc/dracut.conf.d/99-server-setup.conf` — `hostonly="no"` +
   `add_dracutmodules+=" lvm "` for the LVM layout — port of
   `configure_dracut_portable`, `kernel.rs:211-241`. The pin exists because
   the initramfs is built **inside the install chroot**, where dracut's
   hostonly detection sees the install *host's* device stack — a host-derived
   initramfs ships no `lvm` module and no target storage drivers (the m5ai02
   unbootable first boot, `kernel.rs:189-207`). The renderer also writes
   `conf.conf` (`kernel_cmdline="root=<root device>"`,
   `kernel.rs:164-187`): inert on LVM (the cmdline file carries `root=`) and
   re-rendered convergently by S7 on flat.
4. **LVM use-flag (C: guarded dedup-append, LVM layout only).** The dracut
   pin (step 3) forces `add_dracutmodules+=" lvm"`, which needs
   `sys-fs/lvm2[lvm]` — but `lvm2` is merged as an installkernel dep
   **without** the `lvm` flag (that flag is written in S6, after S5).
   Without this line, the merge-time dracut build fails with
   `Module 'lvm' cannot be installed` (the R1 regression the Tier-2 VM
   validation caught). Write it before the kernel-batch emerge, using the
   same trimmed-line dedup-append as step 1:

   ```sh
   # LVM layout only: ensure sys-fs/lvm2 has the lvm USE flag before the
   # kernel-batch emerge (the dracut pin needs the lvm module in the
   # initramfs; lvm2[lvm] provides it). S6 re-writes the same line
   # idempotently (form C: dedup-append).
   if [ -n "$VG" ]; then
     pkg_use="$ROOT/etc/portage/package.use"
     [ -f "$pkg_use" ] || : > "$pkg_use"
     line='sys-fs/lvm2 lvm'
     if ! awk -v l="$line" '
           { s = $0; sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s) }
           s == l { f = 1; exit }
           END { exit !f }' "$pkg_use"; then
       printf '%s\n' "$line" >> "$pkg_use"
     fi
   fi
   ```

5. **Kernel-batch emerge (A: the vdb skip-gate).**
   *Register (C, always — also when the emerge is skipped):*
   ```sh
   scripts/bootstrap-set.sh "$ROOT" sys-kernel/linux-firmware sys-kernel/installkernel sys-kernel/gentoo-kernel-bin
   ```
   The batch is emerged `--oneshot`: the `@bootstrap` set (plan §7 item 12),
   not the world file, keeps these packages selected.
   *Probe (A: fact):*
   ```sh
   for pkg in sys-kernel/linux-firmware sys-kernel/installkernel \
              sys-kernel/gentoo-kernel-bin; do
     cat=${pkg%%/*}; name=${pkg##*/}
     ls -d "$ROOT"/var/db/pkg/"$cat"/"$name"-*/ 2>/dev/null \
       || echo "missing: $pkg"
   done
   ```
   (`kernel_batch_installed`, `orchestrator.rs:22-35`: the vdb directory is
   written only at merge completion, so a present dir = installed; a
   crashed/partial merge leaves no record, so the batch re-runs — the safe
   direction.)
   *Skip:* all three dirs present → skip the emerge (the case on every
   cumulative re-run after S5, `orchestrator.rs:365-377`).
   *Emerge:* any missing →
   ```sh
   chroot-phase.sh exec "$ROOT" -- 'emerge --oneshot --getbinpkg --verbose sys-kernel/linux-firmware sys-kernel/installkernel sys-kernel/gentoo-kernel-bin'
   ```
   **No `sys-kernel/gentoo-sources`** (a departure from the Rust's
   four-package batch, `orchestrator.rs:337-342`, plan §7 item 11): the
   distribution kernel ships its own prepared tree,
   `/usr/src/linux-<ver>-gentoo-dist-bin`, which `/usr/src/linux` points at
   and which out-of-tree module builds use. A separate `gentoo-sources` is
   a second, unused kernel tree that only costs disk space and update time.
   (emerge is context-dependent — see section 6; the Rust's
   `PortageManager::install` runs a binary attempt, one retry, then a source
   build — `portage.rs:183-260`.)
6. **Initramfs LVM self-heal (A: assertion + one-shot repair, LVM layout only;
   flat layout: skip — no LVM to activate).**
   *Probe:*
   ```sh
   chroot-phase.sh exec "$ROOT" -- 'ls -t /boot/initramfs-*.img 2>/dev/null || true'
   ```
   - No images at all → **command failure**: stop (an LVM target must have an
     initramfs, `kernel.rs:266-270`).
   - For each image, check the LVM userland:
     ```sh
     chroot-phase.sh exec "$ROOT" -- 'lsinitrd <img> 2>/dev/null | grep -c usr/bin/lvm || true'
     ```
     (`kernel.rs:343-361` — any `usr/bin/lvm*` entry means the dracut lvm
     module landed.)
   - Count `0` → rebuild once, governed by the `99-server-setup.conf` pin
     from step 3:
     ```sh
     chroot-phase.sh exec "$ROOT" -- 'dracut --force <img> <kver>'
     ```
     (`<kver>` = the image name minus the `/boot/initramfs-` prefix and the
     `.img` suffix, `kernel.rs:276-280`), then re-probe.
   - Still `0` after the rebuild → **hard fail**: stop and escalate — never
     report success on an unbootable disk (the gap the host-side post-verify
     invariants left open, `kernel.rs:243-256`).

## 5. Verify

Verify-only (warn + record — plan §3/§8); the self-heal's post-rebuild failure
is a command failure (stop boundary), not a verify.

- **installkernel flags:** both trimmed lines present in
  `$ROOT/etc/portage/package.use` (`kernel.rs:542-562` asserts the two-line
  content).
- **LVM layout:** `$ROOT/etc/kernel/cmdline` starts with `quiet splash
  rd.lvm.vg=$VG` and carries `root=UUID=<uuid>` (or the device-path fallback);
  `$ROOT/etc/cmdline.d/00-installkernel.conf` is a symlink to
  `/etc/kernel/cmdline`. This file feeds systemd-boot loader entries / UKI, not
  GRUB — GRUB's parameters are rendered in S7 (`grub-cmdline`). *Flat layout:*
  the cmdline file may be absent — the S7 `conf.conf` is the dracut default,
  while GRUB emits `root=UUID=…` itself and `grub-cmdline` adds `quiet splash`.
- **dracut pin:** `$ROOT/etc/dracut.conf.d/99-server-setup.conf` contains
  `hostonly="no"` (and `add_dracutmodules+=" lvm "` on LVM).
- **`@bootstrap`:** `$ROOT/etc/portage/sets/bootstrap` lists the three
  kernel atoms and `$ROOT/var/lib/portage/world_sets` has `@bootstrap`; the
  world file (`$ROOT/var/lib/portage/world`) names none of them.
- **kernel batch:** the three vdb dirs exist (the form-A fact the skip-gate
  probes; `post_verify.rs` invariant 5, minus `gentoo-sources`).
- **initramfs (LVM only):** every `/boot/initramfs-*.img` returns a non-zero
  `lsinitrd … | grep -c usr/bin/lvm` count.

A failed verify = **inspect, do not abort** (plan §3/§8).

## 6. Teardown + on-failure

**Teardown:** `scripts/chroot-phase.sh end "$ROOT"` — kills every tracked exec
process group (the persisted pidfile, `<root>/.chroot-phase.pids`), then LIFO
unmounts `/efi`, `run`, `sys`, `proc`, `dev` (`chroot.rs:192-211`,
`orchestrator.rs:750-752`). Run it at the end of the stage, and also on
interrupt (SIGINT/SIGTERM, plan §8).

**On-failure** (plan §8):
- A failed *command* — `bootstrap-set.sh`, the emerge, `dracut --force`, a
  `render-config.sh` render, a `begin` health gate → **stop, report, escalate**.
- A failed *form-A assertion* (no initramfs on an LVM target; the lvm module
  missing after the one rebuild) → **stop**: the disk would hang at first boot
  waiting for `/dev/mapper/…`. Do not proceed to S6 with an unbootable
  initramfs.
- **emerge context:** the kernel batch is the Rust's
  binary-first-then-retry-then-source sequence (`portage.rs:183-260`). A
  binary attempt failing twice is a normal fallback, not a stop; a
  source-build failure **is** a stop. `sys-kernel/linux-firmware` is the long
  pole — the config's `package_timeouts` may give it a longer bound
  (`orchestrator.rs:193-205`).
- A failed *verify* → **warn + record, inspect** (`ls` the vdb dirs, re-read
  the cmdline, re-run the `lsinitrd` probe) before moving to S6.
- **Resume:** S0's `clean-mounts.sh` recovers stale mounts; the file writes
  are form B/C, and the batch re-runs only when the vdb probe says a package
  is missing — re-running the stage is safe.
