# gentoo-bootstrap

A Gentoo/systemd/GRUB installer, migrated from the Rust reference
implementation (`server-setup-live`) into **agent-agnostic markdown skills**
plus a small set of **deterministic helper scripts**, executed by an AI agent.
Guiding principle: **idempotence**.

- **Source (reference implementation):** `../server-setup-live` (Rust — the
  active installer).
- **Target:** this repo — `skills/` + `scripts/` + `config/`.

The Rust app is a sequence of `decide → execute → verify` loops. The migration
keeps that loop and splits it by nature:

- **The skills (AI inference)** externalize the *decision* logic: which
  stage/step, skip-or-run (per idempotence form), interpreting long `emerge`
  output, error recovery, orchestration.
- **The scripts (deterministic)** preserve the *precision* command sequences:
  disk provisioning, chroot lifecycle, config rendering, mount cleanup, stage3
  fetch.

The AI decides *when*; the script does *how*.

> **Scope assumption:** the workflow runs **natively on the target machine, as
> root** — every host-side probe (`blkid`, `lvs`, `stat`, `/proc/meminfo`,
> `/proc/mounts`) assumes this. Hardware precondition: x86_64 UEFI firmware,
> ESP formatted `vfat`, **Secure Boot off** (the GRUB image is unsigned).
> `00-preflight` asserts these before any disk work.

## Why idempotence is the load-bearing wall

An AI driver is interruptible, resumable, and non-deterministic — it re-runs
steps on resume/retry. If every step is safe to re-run, AI mistakes become
*recoverable* instead of *corrupting*. So this repo (a) preserves every
idempotence gate the Rust app had, and (b) adds guards where the Rust app was
missing them.

## Safety model

> **The AI decides, the scripts execute, idempotence makes mistakes
> recoverable, and destructive ops require explicit confirmation.**

### The three idempotence forms (not one "skip-if-done")

Each sub-step declares **which form** applies; the "probe → skip" logic applies
**only** to form A.

| Form | End-state is… | Strategy | Re-running is… |
|---|---|---|---|
| **A — skip-gate** | a *fact* | probe the fact; **skip** if present | harmful or wasteful |
| **B — convergent write** | *exact content* | **always (re)write** to desired content | always safe (converges) |
| **C — guarded mutation** | "*X* is present" | check for X; **add only if absent** | safe when guarded |

- **A examples:** stage3 marker (`$ROOT/etc/portage/make.conf`); kernel-batch
  vdb dirs (`/var/db/pkg/sys-kernel/*`); VG existence (`lvm vgdisplay`);
  disk attach-vs-wipe.
- **B examples:** `/etc/hostname`; `/etc/hosts`; **`/etc/fstab`** (from probed
  UUID/PARTUUID); binhost INI; NM keyfile; `grub.cfg`; `/etc/timezone` +
  `/etc/localtime`; dracut conf; kernel cmdline.
- **C examples:** make.conf keys (verify-or-append); `lvm.conf
  use_lvmpolld=1`; PAM `nullok` (check-before-edit).

> **Anti-pattern to avoid:** applying form-A "skip if file exists" to a
> form-B file. A "skip if exists" probe on `/etc/fstab` would keep a stale
> fstab with the wrong UUID/PARTUUID → **no boot**. Form-B files are always
> (re)rendered — and all form-B writes are atomic (`.tmp` + `rename`), so a
> crashed render never leaves a half-written `fstab`/keyfile.

### The destructive path: `provision-disk.sh provision`

`provision` is the **only disk-data-destroying** path in this repo, and it is
gated — never blind:

1. **Device-identity gate** — assert `$TARGET_DEV` == configured
   `PRIMARY_DRIVE` **exactly** (a wrong-disk wipe is unrecoverable).
2. **Probe** existing partitions/content (`sgdisk --print` / `blkid`).
3. **Populated-refusal** — if the drive is populated → **refuse** unless
   explicit `--force`.
4. **`--force`** — echo the exact device, require confirmation, then run the
   forced `wipe_old` (best-effort `swapoff <vg>/swap` + probe-gated
   `vgremove -f` / `pvremove`) before re-provisioning.

Destructive confirmation is **two layers**: the script asserts device identity
and refuses populated drives; the *agent* asks the user for `--force` before
invoking it.

The other subcommand, `attach`, is **mount-only** (no provisioning):
`vgchange -ay` (idempotent), `udevadm settle`, verify LVs, `blkid` probes,
idempotent swap activation, then host-mount root → `$ROOT` + ESP →
`$ROOT/efi`. It is the form-A "already done" case.

### Other state-mutating ops (noted, no confirmation)

State-mutating ops that are **not** disk-data-destroying are idempotent-safe
and need no confirmation, but are noted: `eclean-dist`/`eclean-pkg` (delete
distfiles/packages), `passwd -d root` (clears the root password), `swapoff`
(runtime), and the GRUB UEFI NVRAM entry rewrite (a host-firmware side
effect, not data-destructive).

### Failure model

- **Command failure** (non-zero exit from a script/command): stop, report,
  escalate. Do not silently continue.
- **Verify failure** (post-check mismatch): warn + record; inspect before
  proceeding — do not abort the run.
- **Interruption** (SIGINT/SIGTERM): `chroot-phase.sh end` kills the active
  chroot process group; `clean-mounts.sh` recovers stale mounts on resume.

`clean-mounts.sh` runs **first, on every resume**. All in-chroot work goes
through `chroot-phase.sh` (lifecycle + health gate + process-group kill), and
every `chroot-phase.sh exec` is bounded by a timeout so a hung `emerge` is
killable.

## Repo layout

```
gentoo-bootstrap/
├── README.md                    # this file
├── MIGRATION-PLAN.md            # the full migration plan
├── skills/                      # agent-agnostic markdown, one per stage
│   ├── 00-preflight.md          # S0: root check, config validate, clean-mounts
│   ├── 10-disk.md               # S1: disk provisioning / attach
│   ├── 20-stage3.md             # S2: stage3 fetch (marker-gated), clock sync
│   ├── 30-base.md               # S3: portage sync, profile, locale
│   ├── 40-system.md             # S4: hostname/hosts/fstab/make.conf/binhost…
│   ├── 50-kernel.md             # S5: kernel + initramfs (LVM self-heal)
│   ├── 60-access.md             # S6: SSH, gettys, PAM, machine-id
│   ├── 70-bootable.md           # S7: grub-install + grub-mkconfig + refresh hook
│   └── 80-final.md              # S8: gentoolkit, LVM boot-activation, NM
├── scripts/                     # deterministic helpers (the safety floor)
│   ├── provision-disk.sh        # provision (destructive, gated) + attach (mount-only)
│   ├── chroot-phase.sh          # per-phase chroot setup / health gate / teardown
│   ├── render-config.sh         # fstab/make.conf/binhost/NM from config + probes
│   ├── clean-mounts.sh          # detach stale mounts incl. pseudo submounts
│   ├── stage3-fetch.sh          # download + sha256 verify + extract (marker-gated)
│   └── bootstrap-set.sh         # record a batch's packages in the @bootstrap set
├── config/
│   └── example.noml             # config-as-data the skills read
└── vm-harness/                  # rootless QEMU/KVM test bed (see vm-harness/README.md)
    ├── fetch-assets.sh          # download + verify the install ISO and stage3
    ├── vm.sh                    # boot/ssh/snapshot/verify the test VMs
    └── lib.sh                   # shared settings
```

Every skill follows a uniform 6-section contract: **Preconditions →
Idempotence form + probe → Setup → Action → Verify → Teardown + on-failure**.
See `MIGRATION-PLAN.md` §3–5 for the full contract and the stage → skill map
with the idempotence form per sub-step.

## Configuration

`config/example.noml` is config-as-data: the skills (AI) and scripts
(deterministic helpers) read it. Field names mirror the Rust reference
implementation (`server-setup-live/src/config.rs`) one-to-one. Syntax is NOML
(TOML-like): top-level scalars are UPPERCASE, optional per-run keys are
lowercase, tables are `[TABLE]` sections, partition entries are
`[[PARTITIONS]]`.

### Fields

| Field | Where | Meaning |
|---|---|---|
| `INJECTED` | core | Opaque value the caller injects; required, passed through, not interpreted. |
| `IMAGE` | core | Stage3 image: a local path or an http(s) URL. A pinned build — the fetch script verifies its sha256 (do **not** adopt "latest autobuild"). |
| `ARGPY` | core | Where the target root is mounted on the host (`$ROOT`). |
| `PRIMARY_DRIVE` | core | The device to provision. The only destructive path asserts **this** exact device identity before wiping; a populated drive is refused unless `--force`. For tiered testing, point it at a loop device (e.g. `/dev/loop0`). |
| `PROFILE` | core | A real `eselect` profile path (e.g. `default/linux/amd64/23.0/systemd`); legacy sentinels `stable` / `default` are rejected. Its major.minor must match the stage's. |
| `TIMEZONE` | core | Target timezone (e.g. `UTC`). |
| `HOSTNAME` | core | Target hostname. |
| `SSH_PUBLIC_KEY` | core | The single SSH public key deployed for access (S6). |
| `global_timeout` | per-run (optional) | Global timeout (seconds) for in-chroot commands; every `chroot-phase.sh exec` is bounded. |
| `package_timeouts` | per-run (optional) | Per-package timeout overrides (seconds). |
| `INTERFACE` | `[NETWORK]` | Interface name. A `wl*` name = wifi, anything else = ethernet; the name also picks the NM keyfile name. The profile is not bound to the device name. |
| `DHCP` | `[NETWORK]` | `true` for DHCP. For a static IP, set `false` and fill in `IP` / `GATEWAY` / `DNS`. |
| `IP`, `GATEWAY`, `DNS` | `[NETWORK]` | Static addressing (a static `IP` carries its CIDR prefix, e.g. `192.168.1.10/24`). |
| `SSID`, `PASSWORD` | `[NETWORK]` | WiFi. `PASSWORD` may reference an env var (e.g. `"${WIFI_PSK}"`). For an **open** network, **delete** the lines — a present-but-empty value fails validation, it is not "no password". |
| `WIRELESS_BACKEND` | `[NETWORK]` | Only `networkmanager` (or `nm`) is accepted. |
| `label`, `size`, `uuid`, `type`, `filesystem` | `[[PARTITIONS]]` | Partition entries. LVM layout: exactly `[efi, lvm]` in that order (the `lvm` partition is a PV, type code 8e00, no filesystem of its own). Flat layout: `[efi, swap, root]`. |
| `volume_group` | `[LVM]` | Volume group name (e.g. `vg00`). |
| `swap_lv`, `root_lv` | `[LVM]` | Logical volume names. |
| `swap_size` | `[LVM]` | `"auto"` sizes the swap LV from the **install host's** RAM (Handbook §4 table, with a 4 GiB fallback if the probe fails). Use an explicit size (`"4G"`, …) when the drive will boot on a **different** machine. |
| `root_filesystem` | `[LVM]` | Filesystem for the root LV (e.g. `ext4`). |
| `fstab_device_key` | `[LVM]` | `true`: key `/etc/fstab` by `/dev/<vg>/…` device paths (default). `false`: key by `PARTUUID=<guid>` for the ESP and filesystem UUID for root — use `false` when the drive moves between machines. |
| `pv_uuid` | `[LVM]` (optional) | Pin the PV UUID via `pvcreate --uuid`; omit to let LVM generate one. |
| `binhost_url` | binhost | Base URL for the binhost (was hardcoded in the Rust app — now explicit config). The v1/v2/v3 sync-uris for `/etc/portage/binhost.cfg` are derived from it. |
| `binpkg_v2`, `binpkg_v3` | binhost (optional) | Tri-state: ABSENT = auto (decide from the target CPU's capability at install time; detection failure defaults to v1-only), `true` = force on, `false` = force off. Omit both to let the installer pick. |
| `min_root_free_gb` | health gate (optional) | Minimum free space (GiB) on the target root required by the in-chroot Environment Health Gate. Default: 5. |

### Validation rules

Enforced by the skills/scripts, mirroring the Rust validator:

- `PRIMARY_DRIVE` must start with `/dev/`.
- `PROFILE` must be a real `eselect` profile path containing `/`; the legacy
  sentinels `stable` / `default` are rejected.
- Flat layout (no `[LVM]` table) requires an `efi` and a `root` partition;
  only `efi`/`swap`/`root` roles are supported.
- LVM layout (`[LVM]` table present) requires `PARTITIONS` to be exactly
  `[efi, lvm]` in that order.
- A present-but-empty `NETWORK` `SSID` or `PASSWORD` fails validation early
  (populate the value, or delete the line for an open network).

## How to run: tiered verification

Verification is **tiered and cumulative** (like the Rust `--stage`): at each
tier the scripts are *executed* on a throwaway disk — the end-state is
inspected, not text-checked — confirming each form-A probe skips on re-run
and each form-B file converges.

1. **Tier 1 — loop device.** A file-backed disk (`fallocate` → `losetup` →
   `/dev/loopN`) with `PRIMARY_DRIVE` pointed at it. Execution-tests the
   **host-side** scripts: `provision-disk` (provision / attach / `--force` /
   `wipe_old`), `clean-mounts`, `stage3-fetch`. The device-identity gate and
   populated-refusal are *proven*, not just text-checked.
2. **Tier 2 — stage3 chroot on the loop disk.** Extract stage3 into the disk's
   root, mount `dev`/`proc`/`sys`, `chroot` in. Execution-tests
   **`chroot-phase`** (begin/exec/end, health gate, persisted-pgid kill),
   **`render-config`** (fstab / make.conf / binhost / NM), and the
   **in-chroot skills S3–S8**. The parity check against the Rust
   `post_verify` invariants (7 read-only checks: make.conf keys, profile,
   fstab root entry, `grub.cfg` + EFI fallbacks, kernel batch in vdb, NM
   profile, package.license entry) runs here — verify-only, a failed
   invariant is "inspect", not "abort".
3. **Tier 3 — full VM (optional).** A guest OS + virtual disk, adding a real
   (virtual) **boot**. Only if we want to exercise the boot path before real
   hardware; it does *not* replace Tier 4 (real firmware).
4. **Tier 4 — real hardware.** The final step on the actual target machine:
   the UEFI/NVRAM/GRUB boot end-to-end on real firmware. This is where the
   "needs real hardware" items (see `MIGRATION-PLAN.md` §10) are resolved.

### Running tiers 1–3 without host root: the VM harness

Tiers 1–3 need root, and root on the development host can wipe the wrong
disk or rewrite the host's UEFI boot entries. Run them inside the
**[VM harness](vm-harness/README.md)** instead. It is a rootless QEMU/KVM
virtual machine that boots the real Gentoo minimal install ISO under UEFI,
with a blank target disk (`/dev/nvme0n1`) and a decoy disk that must never be
touched. Agents get root only *inside* the VM, over ssh.

```sh
cd vm-harness
./fetch-assets.sh          # once: ISO + stage3, signature-verified
./vm.sh up --fresh         # boot the installer VM (repo + configs copied in)
./vm.sh ssh                # root shell in the live ISO
./vm.sh down && ./vm.sh check-decoy
./vm.sh verify-boot        # boot the installed disk and check it
```

See [`vm-harness/README.md`](vm-harness/README.md) for the full instructions:
prerequisites, every command, per-stage snapshots, resume testing, and what
the VM can't cover.

## After the install: the `@bootstrap` set

Every package the installer emerges (S5-S8) is listed in one Portage user
set, `/etc/portage/sets/bootstrap`, and recorded in
`/var/lib/portage/world_sets` as `@bootstrap`. The batches are emerged
`--oneshot`, so `/var/lib/portage/world` stays empty: the base system is one
named unit instead of 17 loose world entries.

| Stage | Packages in `@bootstrap` |
|---|---|
| S5 kernel | `sys-kernel/linux-firmware`, `sys-kernel/installkernel`, `sys-kernel/gentoo-kernel-bin` |
| S6 access | `app-shells/bash-completion`, `net-misc/chrony`, `net-misc/networkmanager`, `sys-fs/xfsprogs`, `sys-fs/dosfstools`, `sys-fs/lvm2`, `sys-block/io-scheduler-udev-rules`, `sys-apps/arch-chroot`, `app-editors/vim`, `app-editors/nano`, `app-editors/neovim`, `net-misc/openssh` |
| S7 bootable | `sys-boot/grub` |
| S8 final | `app-portage/gentoolkit` |

`@bootstrap` is **temporary**: it only holds the base system until the machine is
configured for its use, and the first line of the set file says so. Whoever
configures the machine next drops it, once their own sets select what the
machine needs (not before: a depclean would then remove the kernel, GRUB and
NetworkManager):

```sh
emerge --ask --noreplace @<your-set> ...   # record your sets (merges only what is missing)
emerge --deselect @bootstrap               # drops the set from world_sets, nothing else
emerge -pc                                 # preview: what nothing selects any more
```

Read the preview before running `emerge --depclean`: every package it lists
is one your sets do not cover (a different kernel, no NetworkManager, …) —
either intended, or a line missing from your sets. Delete
`/etc/portage/sets/bootstrap` too: an unselected set file is just clutter. Install a set with `--noreplace`:
a plain `emerge @set` rebuilds every package in it.

## After the install: GRUB updates

A `sys-boot/grub` update only replaces the package's own files. What the
machine boots from, the two EFI images on the ESP and the modules in
`/boot/grub`, is put there by `grub-install`. So S7 leaves a hook in
`/etc/portage/bashrc` that runs `grub-install` for both images after every
`sys-boot/grub` install. The ESP must be mounted at `/efi`, which it is by
default; otherwise the emerge ends with a warning. The firmware's boot entries
and `grub.cfg` are not touched.

The hook is meant to stay. If you use `/etc/portage/bashrc` for something else,
keep its `post_pkg_postinst` function. Without it, run `grub-install` by hand
after every GRUB update:

```sh
grub-install --target=x86_64-efi --efi-directory=/efi --bootloader-id=GRUB --no-nvram
grub-install --target=x86_64-efi --efi-directory=/efi --removable --no-nvram
```

## Status

Scaffold: this `README.md`, `config/example.noml`, and the `skills/` /
`scripts/` directories. Next, per `MIGRATION-PLAN.md` §9: the deterministic
scripts (the safety floor, `shellcheck` clean), then the skills stage by
stage (S0→S8, every sub-step tagged A/B/C), then the tiered execution
verification above.
