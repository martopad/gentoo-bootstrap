# S7 — Bootable (GRUB / dracut root / EFI)

Stage `70-bootable`. **In-chroot** (the bootloader commands run inside
`$ROOT`; the ESP/vfat checks read the host-visible ESP). Makes the target
bootable: pins the installkernel USE flags, writes the flat-target dracut
`root=` conf, asserts the ESP/EFI prerequisites, installs GRUB to the ESP,
regenerates the boot menu, and leaves a Portage hook that repeats the GRUB
install after later GRUB updates. Ports the Rust
`InstallationPhase::BootableSystem` phase (`orchestrator.rs:488-543`); the hook
is an addition (plan §7 item 13).

Variables (from the config `FILE`): `$ROOT` = `ARGPY`, `$DEV` =
`PRIMARY_DRIVE`, `$VG` = `[LVM].volume_group` (LVM layout only), and
`$EFI_DEV` = the ESP partition path (`get_partition_path($DEV, efi_num)`,
`orchestrator.rs:528-534` — the layout checks in S0 fix `efi` as the first
partition; `nvme`/`loop`/`mmcblk` devices use the `p<N>` suffix,
`lib.rs:75-81`).

## 1. Preconditions

- S5/S6 passed: the kernel images, `/boot/grub`, and the ESP mount exist
  (`$ROOT/efi`). GRUB is being installed at the end of the chain — the kernel
  batch already ran (`orchestrator.rs:507-510`).
- Running as root on the target (plan §0).
- x86_64 UEFI firmware, Secure Boot off, ESP `vfat` (asserted in S0; re-asserted
  by the A checks below).
- `$ROOT/efi` is mounted **before** the grub step (the `begin` ESP mount —
  `orchestrator.rs:621-660`). Without it, `grub-install --efi-directory=/efi`
  writes into the root filesystem, not the ESP.

## 2. Idempotence form + probe

| Sub-step | Form | Probe |
|---|---|---|
| installkernel use-flags re-write | **C — guarded** | trimmed-line dedup against `$ROOT/etc/portage/package.use` (folded from the `package.use/` files when it is a directory): append each of the two lines only if no trimmed line already equals it (`make_conf.rs:312`, directory fold `make_conf.rs:281-304`). |
| flat dracut `root=` conf | **B — convergent write** (flat layout only) | none — always (re)rendered. **Do not** add a "skip if `conf.conf` exists" probe: the Rust re-writes it every run (`orchestrator.rs:516`, `kernel.rs:164-187`) and a stale `root=` points at the wrong device → no boot. |
| GRUB cmdline (`/etc/default/grub`) | **B — convergent write** (after `sys-boot/grub` emerge, before `grub-mkconfig`) | none — always (re)rendered via `render-config.sh … grub-cmdline`: `GRUB_CMDLINE_LINUX_DEFAULT="quiet splash"`, `GRUB_CMDLINE_LINUX="rd.lvm.vg=$VG"` on LVM (`""` on flat). GRUB's `10_linux` never reads `/etc/kernel/cmdline`; it emits `root=` itself (`/dev/mapper/<vg>-<root_lv>` for an LVM root). Do **not** render this before the GRUB emerge: the package owns `/etc/default/grub` under CONFIG_PROTECT, so an earlier copy only becomes a `._cfg0000_` file. |
| ESP-is-vfat | **A — fact** | `lsblk -f "$EFI_DEV" -n -o FSTYPE` (host-side) → must print `vfat` (`bootloader.rs:27-38`). |
| in-chroot EFI check | **A — fact** | `test -d /sys/firmware/efi/efivars` inside the chroot (`bootloader.rs:41-48`). |
| `@bootstrap` registration | **C — guarded** | `scripts/bootstrap-set.sh`: an atom is appended to `$ROOT/etc/portage/sets/bootstrap`, and `@bootstrap` to `$ROOT/var/lib/portage/world_sets`, only when no trimmed line already equals it (plan §7 item 12). Runs **before** the emerge, every run. |
| GRUB package emerge | converge (not A/B/C) | none — `emerge --oneshot` re-merges convergently; the set keeps it selected. |
| `grub-install` + `EFI/BOOT/bootx64.efi` fallback | **B — convergent write** | none — `grub-install` is idempotent (rewrites the image + NVRAM entry) and the fallback copy always re-copies `grubx64.efi` (`bootloader.rs:96-118`). |
| `grub-mkconfig` | **B — convergent write** | none — regenerate the boot menu every run (`bootloader.rs:121-124`). |
| GRUB refresh hook (`/etc/portage/bashrc`) | **B — convergent write** | none for the installer's own file — always (re)rendered via `render-config.sh … grub-refresh`. A `bashrc` the installer did not write is refused, not overwritten: the owner may keep other hooks in it. |

The form-A checks are **assertions, not skips**: they abort the stage on a bad
fact. They never replace a form-B write.

## 3. Setup

```sh
scripts/chroot-phase.sh begin "$ROOT" --config FILE
```

Ports the Rust run-phase preamble (`orchestrator.rs:600-746`): DNS copy
(`orchestrator.rs:614`), `dev`/`proc`/`sys`/`run` mounts (`orchestrator.rs:615`),
the ESP mount at `$ROOT/efi` when not already mounted
(`orchestrator.rs:621-660`), and the 5-check health gate
(`orchestrator.rs:662-746`). The ESP mount is a **precondition for
grub-install** — `begin` creates `$ROOT/efi` and mounts `$EFI_DEV` there when
the host path is not already mounted (`orchestrator.rs:637-659`). If the ESP
mount raises, the health gate does not shield `grub-install`; treat a missing
`$ROOT/efi` mount as a command failure (section 6), not something to ignore.

If the ESP device is not supplied to `begin` (no `--config` file, or the
config lacks `PRIMARY_DRIVE`), pass it explicitly: the phase needs `$EFI_DEV`
mounted at `$ROOT/efi`:

```sh
scripts/chroot-phase.sh begin "$ROOT" --esp "$EFI_DEV"
```

## 4. Action

All commands run inside the chroot via `chroot-phase.sh exec "$ROOT" -- '<cmd>'`
(unless noted host-side). The `installkernel` USE-flag line is a host-side file
write (`$ROOT/etc/portage/package.use`, `kernel.rs:73-87`).

1. **installkernel use-flags re-write (C: guarded dedup-append).** Every phase
   that writes the installkernel flags writes **both** lines, so the file never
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
   (`make_conf.rs:281-304`). This is an already-populated file from S5, so the
   guarded append is the correct form. Write the file atomically (`.tmp` +
   `rename`, a migration value-add, plan §7 item 8, `MIGRATION-PLAN.md:270`):

   ```sh
   pkg_use="$ROOT/etc/portage/package.use"
   tmp="$pkg_use.tmp"
   # directory form: fold the stage-shipped files into the single file first
   # (package.use is line-oriented, so concatenation is equivalent;
   # make_conf.rs:281-304), then remove the directory
   if [ -d "$pkg_use" ]; then
     ( cd "$pkg_use" && cat -- * ) > "$tmp" || : > "$tmp"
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
   # atomic publish (plan §7 item 8, MIGRATION-PLAN.md:270)
   mv "$tmp" "$pkg_use"
   ```

2. **Flat dracut `root=` conf (B: convergent, flat layout only).**
   *LVM layout:* nothing — the Rust skips this write
   (`orchestrator.rs:511-513`). **Skip the renderer here.** (The portable
   `99-server-setup.conf` was written in S5 — do not re-render it here.)
   `/etc/kernel/cmdline` (written in S5, `orchestrator.rs:354-355`) is
   consumed by `installkernel`'s `90-loaderentry` (systemd-boot) / UKI, **not
   by GRUB**; GRUB's `10_linux` builds its own `root=` and the non-root
   parameters (`rd.lvm.vg=$VG`, `quiet splash`) come from `/etc/default/grub`
   rendered in step 6 below.
   *Flat layout:* always render `/etc/dracut.conf.d/conf.conf`:
   ```sh
   render-config.sh --config FILE "$ROOT" dracut
   ```
   The renderer writes **both** `conf.conf` and the portable
   `99-server-setup.conf`, each atomically (`render_dracut`,
   `render-config.sh` porting `kernel.rs:164-187` / `kernel.rs:211-241`). The
   exact content is `kernel_cmdline="root=<flat-root-device>"` — a form-B
   file, never skipped. The canonical path is `/etc/dracut.conf.d/conf.conf`
   (`kernel.rs:165`); `orchestrator.rs:516` is the S7 *call site* — the Rust
   writes it **here**, in the bootable phase, not in S5. On a flat target that
   is exactly the Rust's S7 behavior; on LVM the renderer's `99` file would be
   the same content S5 already wrote (idempotent, harmless), so the skill
   calls the renderer only on the flat arm.
3. **ESP-is-vfat (A: fact — assertion).** Host-side — the ESP is visible to
   the host, and the device path must not depend on expansion inside a
   single-quoted chroot command:
   ```sh
   lsblk -f "$EFI_DEV" -n -o FSTYPE
   ```
   (`bootloader.rs:27-38` — the Rust uses the EFI partition argument.) The
   output must be `vfat`. Anything else → **stop** (the ESP is not FAT32;
   `bootloader.rs` returns `EFI partition … must be FAT32 (vfat), found: …`).
   This check runs *before* any write.
4. **in-chroot EFI check (A: fact — assertion).**
   ```sh
   chroot-phase.sh exec "$ROOT" -- 'test -d /sys/firmware/efi/efivars'
   ```
   (`bootloader.rs:41-48`.) Missing → **stop**: the `dev/proc/sys/run` mounts
   are incomplete (efivars are host-visible through the `/sys` mount) and
   `grub-install` cannot write the UEFI boot entry.
5. **GRUB package (B: converge).** The spec's S7 sub-step list names
   `grub-install`/fallback/mkconfig but not the package emerge; the Rust
   installs it in this phase (`orchestrator.rs:536`) right before
   `configure_grub` — a `grub-install` against a tree with no GRUB package
   fails — so it is included as a convergent pre-step, once, adjacent to
   `grub-install` (`orchestrator.rs:536`, `bootloader.rs:77-83`):
   Registered in `@bootstrap` first (C, plan §7 item 12), then emerged
   `--oneshot`:
   ```sh
   scripts/bootstrap-set.sh "$ROOT" sys-boot/grub
   chroot-phase.sh exec "$ROOT" -- 'emerge --oneshot --getbinpkg --verbose sys-boot/grub'
   ```
   (emerge is context-dependent — see section 6; the Rust's
   `PortageManager::install` runs a binary attempt, one retry, then a source
   build — `portage.rs:183-260`.)
6. **GRUB cmdline in `/etc/default/grub` (B: convergent, after the GRUB
   package, before `grub-mkconfig`).** Host-side render:
   ```sh
   render-config.sh --config FILE "$ROOT" grub-cmdline
   ```
   GRUB's `/etc/grub.d/10_linux` does not read `/etc/kernel/cmdline`: it
   selects `LINUX_ROOT_DEVICE=${GRUB_DEVICE}` when the root sits on an LVM
   abstraction (so `root=/dev/mapper/<vg>-<root_lv>` is deliberate) and
   appends `GRUB_CMDLINE_LINUX` + `GRUB_CMDLINE_LINUX_DEFAULT`. The renderer
   converges those two active lines in `/etc/default/grub` (comments and
   other settings preserved, duplicates dropped, atomic write):
   `GRUB_CMDLINE_LINUX_DEFAULT="quiet splash"` and `GRUB_CMDLINE_LINUX=
   "rd.lvm.vg=$VG"` on LVM (`""` on flat). It writes **no** `root=` (GRUB
   already emits one; two `root=` parameters would be ambiguous — the kernel
   keeps the last). This step runs **after** `sys-boot/grub` is emerged
   because that package installs `/etc/default/grub` under CONFIG_PROTECT;
   a file written earlier would be replaced by a `._cfg0000_` copy instead of
   being used.
7. **`grub-install` + `EFI/BOOT/bootx64.efi` fallback (B: convergent write).**
   In-chroot, with the ESP mounted at `/efi` (`bootloader.rs:96-118`):
   ```sh
   chroot-phase.sh exec "$ROOT" -- \
     'grub-install --target=x86_64-efi --efi-directory=/efi --bootloader-id=GRUB'
   chroot-phase.sh exec "$ROOT" -- \
     'mkdir -p /efi/EFI/BOOT && cp /efi/EFI/GRUB/grubx64.efi /efi/EFI/BOOT/bootx64.efi'
   ```
   The fallback copy publishes `/EFI/BOOT/bootx64.efi` so the disk boots on any
   UEFI machine via firmware boot-option scanning — not only via the NVRAM
   entry this host's firmware wrote (`bootloader.rs:104-115`; the Rust labels
   it an O3 portability addition — kept verbatim). The GRUB core's embedded
   prefix (`/boot/grub`) resolves from `/EFI/BOOT` exactly as from
   `/EFI/GRUB`, so the shared `grub.cfg` is still found. Ordering is
   **install → fallback → mkconfig** (the `bootloader.rs` tests assert it).
   The `bootloader-id=GRUB` label is the Rust's; keep it.
8. **`grub-mkconfig` (B: convergent write).**
   ```sh
   chroot-phase.sh exec "$ROOT" -- 'grub-mkconfig -o /boot/grub/grub.cfg'
   ```
   (`bootloader.rs:120-124`.) Regenerates `/boot/grub/grub.cfg` every run.
9. **GRUB refresh hook (B: convergent, last).** Host-side render:
   ```sh
   render-config.sh --config FILE "$ROOT" grub-refresh
   ```
   Step 7 runs `grub-install` once, but the machine will get GRUB updates, and
   a `sys-boot/grub` update only replaces the package's own files
   (`/usr/lib/grub`, the tools). The copies GRUB boots from, the two EFI images
   and the modules in `/boot/grub`, stay at the old version, and
   `installkernel`'s grub flag only regenerates `grub.cfg`. The hook
   (`post_pkg_postinst` in `/etc/portage/bashrc`) repeats `grub-install` for
   `EFI/GRUB` and, with `--removable`, for `EFI/BOOT` after every
   `sys-boot/grub` install. It uses `--no-nvram`, so the firmware's boot
   entries stay as step 7 left them. When `/efi` is not mounted it warns and
   lets the emerge finish.
   Render it here and not earlier (`render-config.sh … all` leaves it out): S5
   can already pull in `sys-boot/grub` through `installkernel`'s grub flag, and
   the hook would then write to an ESP that steps 3 and 4 have not checked.
   When S7 runs again, the hook already fires in step 5. That is harmless:
   step 7 repeats it and adds the NVRAM entry.

## 5. Verify

Verify-only (warn + record — plan §3/§8); the form-A assertions in section 4
are the stop boundary. All post-checks are host-side against `$ROOT` (they do
not need the chroot).

- **GRUB menu + both EFI images present** (`post_verify.rs:121-140`, the
  `BootableSystem` invariant):
  - `[ -f "$ROOT/boot/grub/grub.cfg" ]`
  - `[ -f "$ROOT/efi/EFI/GRUB/grubx64.efi" ]`
  - `[ -f "$ROOT/efi/EFI/BOOT/bootx64.efi" ]`
- **installkernel flags both present:** the trimmed-line dedup probe finds both
  lines in `$ROOT/etc/portage/package.use` (`make_conf.rs:312`; the
  `kernel.rs:542-562` test asserts the two-line content).
- **Flat layout only:** `$ROOT/etc/dracut.conf.d/conf.conf` content is
  `kernel_cmdline="root=<flat-root-device>"` — read it back and compare against
  the config-derived device (`render_dracut` / `kernel.rs:164-187`).
  *LVM layout:* the file may be absent/unchanged.
- **GRUB cmdline (`/etc/default/grub` + generated menu):**
  - `$ROOT/etc/default/grub` has exactly one active
    `GRUB_CMDLINE_LINUX_DEFAULT="quiet splash"` line and one active
    `GRUB_CMDLINE_LINUX=` line: `"rd.lvm.vg=$VG"` on LVM, `""` on flat.
  - `$ROOT/boot/grub/grub.cfg`'s `linux` lines carry GRUB's own `root=`
    (`root=/dev/mapper/<vg>-<root_lv>` on LVM, `root=UUID=…` on flat)
    followed by `rd.lvm.vg=$VG` (LVM) and `quiet splash` on normal entries.
  - `/etc/kernel/cmdline` is **not** GRUB's input (it is for systemd-boot
    loader entries / UKI); do not expect its `root=UUID` in `grub.cfg`.
- **GRUB refresh hook:** `$ROOT/etc/portage/bashrc` starts with
  `# Written by gentoo-bootstrap` and defines `post_pkg_postinst` for
  `sys-boot/grub`, with the `--efi-directory` and `--bootloader-id` of step 7.
- **`@bootstrap`:** the set file lists `sys-boot/grub`; the world file does
  not.
- **ESP still mounted:** `findmnt "$ROOT/efi"` shows the ESP.

A failed verify = **inspect, do not abort** (plan §3/§8).

## 6. Teardown + on-failure

**Teardown:** `scripts/chroot-phase.sh end "$ROOT"` — kill every tracked exec
process group, then LIFO unmount `/efi`, `run`, `sys`, `proc`, `dev`
(`chroot.rs:192-211`, `orchestrator.rs:750-752`). ESP-ownership rule: `end`
unmounts the ESP **only if `begin` mounted it** (the
`<root>/.chroot-phase.efi-ours` marker); a host-owned ESP from
`provision-disk attach` is left mounted, so a later stage or host-side verify
can read it.

**On-failure** (plan §8):
- A failed *command* (`bootstrap-set.sh`, `emerge sys-boot/grub`, `grub-install`, the fallback
  `cp`, `grub-mkconfig`, a `begin` ESP mount / health gate) → **stop, report,
  escalate**. Note: a re-run of `grub-install` **rewrites the UEFI NVRAM boot
  entry** — a host-firmware side effect, not data-destructive but not a
  free-steer either (plan §6); it is idempotent.
- A failed form-A *assertion* (ESP not `vfat`, `/sys/firmware/efi/efivars`
  absent) → **stop**: fix the ESP (S1) or the chroot `sys` mount (`begin`) —
  never proceed to the GRUB writes against a non-vfat ESP or an unmounted EFI.
- `grub-refresh` refuses an existing `/etc/portage/bashrc` → the machine boots
  without the hook, so this does not block S8. Merge `post_pkg_postinst` into
  that file by hand, or report it.
- **emerge context:** GRUB is installed via the Rust's
  binary-first-then-retry-then-source sequence (`portage.rs:183-260`). A
  binary attempt failing twice is a normal fallback, not a stop; a source-build
  failure **is** a stop.
- A failed *verify* → **warn + record, inspect** (`findmnt`, a `ls` of the
  ESP's `EFI/` dirs, re-read `grub.cfg`) before moving to S8.
- **Resume:** S0's `clean-mounts.sh` recovers stale mounts; every sub-step is
  form B or a guarded append, so re-running the stage is safe. The GRUB NVRAM
  entry rewrite repeats harmlessly.
