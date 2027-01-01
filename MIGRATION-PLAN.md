# gentoo-bootstrap — Migration Plan

Migrate `server-setup-live` (a Rust Gentoo/systemd/GRUB installer) into a set of
**agent-agnostic markdown skills** plus a small number of **deterministic helper
scripts**, executed by an AI agent. Guiding principle: **idempotence**.

- **Source (reference implementation):** `../server-setup-live` (Rust — the active installer).
- **Target:** this repo — `skills/` + `scripts/` + `config/`.
- The skills externalize the Rust *decision* logic; the scripts preserve the Rust
  *precision* command sequences.

---

## 0. Scope & load-bearing assumption

> **The workflow runs natively on the target machine, as root.**
> Every host-side probe (`blkid`, `lvs`, `stat`, `/proc/meminfo`, `/proc/mounts`)
> assumes this. If the flow is ever driven remotely from an install host, every
> "host-side" probe changes meaning. **This plan does not cover the remote case.**
>
> **Hardware precondition:** x86_64 UEFI firmware, ESP formatted `vfat`, and
> **Secure Boot off** (the GRUB image is unsigned, `bootloader.rs:110-112`). The
> `00-preflight` skill must assert these before any disk work.

The Rust app is a sequence of `decide → execute → verify` loops. The migration:
- **AI inference (the skills):** which stage/step, skip-or-run (per idempotence
  form), interpreting long `emerge` output, error recovery, orchestration.
- **Deterministic (the scripts):** precision command sequences — disk
  provisioning, chroot lifecycle, config rendering, mount cleanup, stage3 fetch.
  The AI decides *when*; the script does *how*.

**Why idempotence is the load-bearing wall:** an AI driver is interruptible,
resumable, and non-deterministic — it re-runs steps on resume/retry. If every step
is safe to re-run, AI mistakes become *recoverable* instead of *corrupting*. So the
migration (a) preserves every existing idempotence gate, and (b) adds guards where
the Rust app was missing them.

---

## 1. Idempotence: three forms (not one "skip-if-done")

The central correction. Each sub-step declares **which form** applies; the
"probe → skip" logic applies **only** to form A.

| Form | End-state is… | Strategy | Re-running is… |
|---|---|---|---|
| **A — skip-gate** | a *fact* | probe the fact; **skip** if present | harmful or wasteful |
| **B — convergent write** | *exact content* | **always (re)write** to desired content | always safe (converges) |
| **C — guarded mutation** | "*X* is present" | check for X; **add only if absent** | safe when guarded |

Examples per form (from the Rust source):
- **A:** stage3 marker (`{root}/etc/portage/make.conf`); kernel-batch vdb dirs
  (`/var/db/pkg/sys-kernel/*`); VG existence (`lvm vgdisplay`); disk attach-vs-wipe.
- **B:** `/etc/hostname`; `/etc/hosts`; **`/etc/fstab`** (from probed
  UUID/PARTUUID); binhost INI; NM keyfile; `grub.cfg`; `/etc/timezone` +
  `/etc/localtime`; dracut conf; kernel cmdline; `lvm-activate-<vg>.service`;
  `package.license`.
- **C:** make.conf keys (verify-or-append); `lvm.conf use_lvmpolld=1`;
  PAM `nullok` (check-before-edit).

> **Anti-pattern to avoid:** applying form-A "skip if file exists" to a form-B
> file. A "skip if exists" probe on `/etc/fstab` would keep a stale fstab with the
> wrong UUID/PARTUUID → **no boot**. Form-B files are always (re)rendered.

---

## 2. Target repo layout

```
gentoo-bootstrap/
├── README.md                    # overview + safety model + how to run
├── MIGRATION-PLAN.md            # this document
├── skills/                      # agent-agnostic markdown, one per stage
│   ├── 00-preflight.md
│   ├── 10-disk.md
│   ├── 20-stage3.md
│   ├── 30-base.md
│   ├── 40-system.md
│   ├── 50-kernel.md
│   ├── 60-access.md
│   ├── 70-bootable.md
│   └── 80-final.md
├── scripts/                     # deterministic helpers (the safety floor)
│   ├── provision-disk.sh        # provision (destructive, gated) + attach (mount-only)
│   ├── chroot-phase.sh          # per-phase chroot setup / health gate / teardown
│   ├── render-config.sh         # fstab/make.conf/binhost/NM from config + probes
│   ├── clean-mounts.sh          # detach stale mounts incl. pseudo submounts
│   └── stage3-fetch.sh          # download + sha256 verify + extract (marker-gated)
└── config/
    └── example.noml             # config-as-data the skills read
```

---

## 3. The skill contract (uniform 6-section structure)

Every skill is one pipeline stage with these sections:

1. **Preconditions** — what must be true before this stage (e.g. "disk mounted at
   `$ROOT`", "running as root on the target").
2. **Idempotence form + probe** — which of A/B/C each sub-step is; the exact probe
   command for form-A sub-steps.
3. **Setup** — for in-chroot stages: `scripts/chroot-phase.sh begin $ROOT`
   (mounts `dev`/`proc`/`sys`/`run` + `/efi`, copies DNS, runs the health gate).
4. **Action** — the work: inline commands (simple + idempotent) or `scripts/*.sh`
   (precision / dangerous). Each sub-step tagged **A / B / C**.
5. **Verify** — post-check (read the file back / probe the fact). A failed verify =
   **inspect, do not abort** (matches the Rust `post_verify` verify-only posture).
6. **Teardown + on-failure** — for in-chroot stages: `scripts/chroot-phase.sh end
   $ROOT` (LIFO unmount + process-group kill). A failed **command** (distinct from a
   failed verify) = **stop and escalate**.

---

## 4. Deterministic scripts (the safety floor)

### `provision-disk.sh` — S1 disk provisioning (destructive) + attach
Port from `partitioner.rs` / `lvm.rs` / `fs_provisioner.rs` / `disk.rs`.
**Two subcommands** — the Rust has separate `run_lvm_sequence` (`lib.rs:239`) and
`attach_lvm` (`lib.rs:451-536`). A form-A "skip S1" must still leave `$ROOT`
mounted, or later chroot phases mount `dev/proc/sys/run` onto the live medium's
directory:
- `provision` — the destructive path (gate below).
- `attach` — **mount-only**, no provisioning: `vgchange -ay` (idempotent),
  `udevadm settle`, verify LVs (`lvs`), `blkid` probes, idempotent
  `activate_swap`, then host-mount root → `$ROOT` + ESP → `$ROOT/efi`. Used when
  the disk is already provisioned (the form-A "already done" case).

**Gate for `provision` (stronger than "disk-empty + yes"):**
1. Assert `$TARGET_DEV` == configured `PRIMARY_DRIVE` **exactly** (device identity —
   a wrong-disk wipe is unrecoverable).
2. Probe existing partitions/content (`sgdisk --print` / `blkid`).
3. If populated → **refuse** unless explicit `--force`.
4. On `--force`, echo the exact device and require confirmation, then run the
   forced `wipe_old` (best-effort `swapoff <vg>/swap` + probe-gated
   `vgremove -f` / `pvremove`, `lvm.rs:88-137`) before re-provisioning.

`provision` body: `sgdisk` batch (LVM) or `fdisk` script (flat) → LVM
`pv/vg/lvcreate` → `mkfs` (vfat ESP, swap, root ext4/xfs/btrfs) → swap activation →
`blkid` probes → host mounts.

### `chroot-phase.sh` — per-phase chroot lifecycle (S3–S8)
Port from `chroot.rs` / `orchestrator.rs::run_phase`. Subcommands:
- `begin <root>` — `cp --dereference /etc/resolv.conf <root>/etc/`; mount `dev`
  (rbind + `--make-rslave`), `proc`, `sys` (rbind + `--make-rslave`), `run`
  (bind + `--make-slave`); mount ESP at `<root>/efi` if not already mounted;
  **health gate (5 checks, each aborts `run_phase` — `orchestrator.rs:664-746`)**:
  `ping -c1 -W2 google.com`; `ls -d <root>/var/db/repos/gentoo` (auto-`emerge
  --sync` if missing); `eselect profile list`; **disk space** (`df -Pk /` ≥
  `min_root_free_gb`); **memory** (`free -m` ≥ 1 GB).
- `exec <root> -- <cmd>` — `chroot <root> /bin/bash -c "<cmd>"` with
  `PR_SET_PDEATHSIG`; **appends the child's process-group id to a pidfile**
  (`<root>/.chroot-phase.pids`, one pgid per line) so a later `end` can find
  *every* group started this phase.
- `end <root>` — **read the pidfile and `kill(-pgid)` every tracked group** (the
  Rust kills an *accumulated* pid list, `chroot.rs:192-211`, not just the latest),
  then LIFO unmount `/efi`, `run`, `sys`, `proc`, `dev`. The Rust guarantee is the
  in-process `ACTIVE_PGID` + `signal_guard` (`signal_guard.rs`); because
  `begin`/`exec`/`end` are *separate invocations*, the pgids must be **persisted**
  to the pidfile — otherwise `end` cannot kill an `emerge` group started by an
  earlier `exec`. *(A single-pgid pidfile loses earlier `exec` groups in the same
  phase — tracking all of them is a migration value-add.)*

**Bounded timeouts:** every `exec` takes a timeout (port the Rust
`global_timeout` / `package_timeouts` `config.rs` plumbing; the health-gate sync
uses `Some(1800)`, `orchestrator.rs:679`). A hung `emerge` must be killable — the
Rust `timeout` wrapper + process-group kill is the model.

### `render-config.sh` — exact-file rendering (S4, S8)
Port from `system_config.rs` / `kernel.rs` / `bootloader.rs`. Renders **form-B**
files to exact bytes from config + live probes:
- `/etc/fstab` from `blkid` UUID/PARTUUID + LVM/flat layout *(the dangerous one —
  a wrong key = no boot)*.
- `/etc/portage/make.conf` keys *(form C: verify-or-append)*.
- binhost INI (`sync-uri` + optional v2/v3) — **currently hardcoded
  `distfiles.gentoo.org/.../23.0/x86-64/`; make it explicit config**.
- NM keyfile (`{iface}-{ethernet,wifi}.ini`, mode 0600; wifi vs ethernet by `wl*`
  prefix).
- `/etc/hostname`, `/etc/hosts`, `/etc/timezone` + `/etc/localtime`.
- kernel cmdline / dracut conf.
- **`/etc/portage/package.license`** (exact content, `system_config.rs:78-85`).
- **`/etc/systemd/system/lvm-activate-<vg>.service`** (the LVM boot-activation
  oneshot unit, `system_config.rs:296-317`).

The AI decides *when* to render; the script produces exact bytes. **All form-B file
writes are atomic** — write to a `.tmp` then `rename` into place. *(The Rust only
does this for make.conf + the NM keyfile, `make_conf.rs:175-193` /
`system_config.rs:438,515`; the other form-B files are plain `fs::write`/
`File::create`+`write_all`, so a crashed write **can** leave a half-written
`fstab`. Making **all** form-B writes atomic is a migration value-add, not a Rust
behavior.)*

### `clean-mounts.sh` — stale-mount cleanup (S0, and on every resume)
Port from `lib.rs::force_unmount_previous_mounts`, **extended**: unmount
`{root}/efi` (loop until it fails) → detach the `dev`/`proc`/`sys`/`run` pseudo
submounts → unmount `{root}` → `udevadm settle`. (The Rust loop only handles
`efi` + `root`; the pseudo submounts need explicit detach — *unverified whether
`umount -l` detaches nested submounts; test on a real target*.)

### `stage3-fetch.sh` — S2 stage3 (form A: marker-gated)
Port from `stage3.rs`. If `{root}/etc/portage/make.conf` exists → **skip** (form A).
Else fetch + sha256 verify + `tar -xpf` into `<root>`:
- `IMAGE` may be an **http/https URL or a local path** (`stage3.rs:90`) — handle both.
- Up to 3 attempts; on a checksum mismatch, **delete the partial download and
  retry** (the Rust wipes the bad file before re-fetching, `stage3.rs:83-155`).
- Keep the pinned `IMAGE` + checksum (do **not** adopt the legacy "latest autobuild").

---

## 5. Stage → skill map (idempotence form per sub-step)

| Stage | Skill | Key sub-steps (form) |
|---|---|---|
| S0 | `00-preflight` | root check; config parse + validate; `clean-mounts` if stale mounts (A) |
| S1 | `10-disk` | `provision-disk.sh` (A: attach if VG/partitions exist, else gated provision) |
| S2 | `20-stage3` | `stage3-fetch.sh` (A: marker); clock sync (timedatectl/chronyd/sntp/ntpdate, warn-only) |
| S3 | `30-base` | portage sync (B: unconditional re-sync — the repo-dir skip lives only in the `chroot-phase` health gate); profile set + verify (B); locale (B: `locale.gen` line-replace + `locale-gen` + `eselect` + `env-update`) |
| S4 | `40-system` | hostname/hosts (B); fstab (B, via `render-config`); make.conf (C); binhost INI (B); `getuto` keyring (B: unconditional); package.license (B); `@world` update + depclean (converge); `cpuid2cpuflags` (C: dedup-append `package.use`); timezone (B) |
| S5 | `50-kernel` | installkernel use-flags (C); kernel cmdline (B, LVM only); dracut portable pin (B: `99-server-setup.conf`); `@bootstrap` registration (C) + kernel-batch emerge `--oneshot` (A: vdb dirs); initramfs LVM self-heal |
| S6 | `60-access` | **`systemd-machine-id-setup` (already idempotent — no guard needed)**; `preset-all --preset-mode=enable-only`; lvm2 use-flags (C); `@bootstrap` registration (C) + access-batch emerge `--oneshot` (converge); `ldconfig`; `probe_lvm_activation` (A: verify-only, WARN); enable sshd/chronyd + serial gettys (B: unconditional `systemctl enable`; gettys **config-driven** — a value-add over the Rust's hardcoded `ttyS0/ttyS1`); SSH key deploy (C: append-if-absent); PAM `nullok` (C: check-before-edit — a value-add; the Rust's `sed` drifts); `passwd -d root` |
| S7 | `70-bootable` | installkernel use-flags re-write (C); **flat dracut `root=` conf (B, via `render-config` — the Rust writes it here, `orchestrator.rs:516`, not in S5)**; ESP-is-vfat check (A); in-chroot EFI check (A); `@bootstrap` registration (C) + GRUB emerge `--oneshot`; `grub-install` + `EFI/BOOT/bootx64.efi` fallback (B); `grub-mkconfig` (B); GRUB refresh hook (B, via `render-config`) |
| S8 | `80-final` | **gentoolkit maintenance FIRST (`@bootstrap` registration C, then B: unconditional converge — the *ordering* "FIRST" is the hard constraint, not a skip-gate)** → LVM boot-activation (B: 4 parts — oneshot unit + `lvm2-lvmpolld.socket` + `lvm2-monitor` + `use_lvmpolld` C) → NM keyfile (B, via `render-config`) + `systemctl disable systemd-networkd` + enable NM + `systemd-resolved` + re-point `resolv.conf` |

> **S8 ordering is a hard constraint, not a style choice.** `configure_network_manager`
> re-points in-chroot `/etc/resolv.conf` at the (not-yet-running) `systemd-resolved`
> stub, which **breaks in-chroot DNS for any later in-chroot exec**. So S8 must be the
> last in-chroot stage, and gentoolkit maintenance must precede it. An AI flow that
> reorders these hits dangling-symlink DNS failures.

---

## 6. Safety model

- **The AI decides, the scripts execute, idempotence makes mistakes recoverable,
  destructive ops require explicit confirmation.**
- `provision-disk.sh provision` is the only **disk-data-destroying** path:
  device-identity assert + populated-refusal + `--force` + exact-device
  confirmation. Never blind. Other state-mutating ops are idempotent-safe and need
  no confirmation, but are noted: `eclean-dist`/`eclean-pkg` (delete
  distfiles/packages), `passwd -d root` (clears the root password), `swapoff`
  (runtime), and the GRUB UEFI NVRAM entry rewrite (a host-firmware side effect,
  not data-destructive).
- Every skill ends in a **Verify**. Failed verify = inspect (don't abort). Failed
  command = stop + escalate.
- `clean-mounts.sh` first, on every resume.
- All in-chroot work goes through `chroot-phase.sh` (lifecycle + health gate +
  process-group kill).

---

## 7. Explicit corrections to the Rust app (value-adds)

1. **PAM `nullok`** — check-before-edit (Rust re-appends on every run, drifting to
   `nullok nullok …`). *(The earlier "machine-id guard" idea is dropped —
   `systemd-machine-id-setup` is already idempotent.)*
2. **`clean-mounts`** detaches the pseudo submounts (Rust's loop is incomplete).
3. **S8 ordering preserved:** gentoolkit maintenance before the NM DNS re-point.
4. **fstab / binhost / NM rendered deterministically** (not by inference).
5. **binhost URL + `binpkg_v2/v3` host-CPU tri-state** made explicit config
   (currently hardcoded; host-CPU-dependent, wrong if install host ≠ boot host).
6. **`stage3-fetch` checksum uses the absolute archive path** — the Rust's
   relative `$filename` is a latent defect: `sha256sum -c` resolves a relative
   name against the process CWD, so verification fails from any CWD other than
   the temp dir (and the Rust's `CommandRunner` never sets `current_dir`).
7. **`clean-mounts` and `stage3-fetch` guard against an empty / non-directory /
   host-root ROOT** — the Rust is called in-process with a known-good root; the
   standalone scripts must not let an empty/mis-specified ROOT expand
   `"$root/$pseudo"` to the host's own `/dev`/`/proc`/`/sys`/`/run`
   (clean-mounts) or extract the stage3 tree into `/` (stage3-fetch).
8. **All form-B writes atomic** — the Rust only atomically writes make.conf + the
   NM keyfile; the rest are plain `fs::write`/`File::create`+`write_all` (a crashed
   write can leave a half-written `fstab`). The migration makes **all** form-B
   writes atomic (`.tmp`+`rename`).
9. **`chroot-phase` tracks every exec pgid** — the Rust kills an accumulated pid
   list (`chroot.rs:192-211`); a single-pgid pidfile would lose earlier `exec`
   groups in the same phase. The migration persists **all** exec pgids to
   `<root>/.chroot-phase.pids`.
10. **Serial gettys config-driven** — the Rust hardcodes `getty@ttyS0`/`ttyS1`
    (`orchestrator.rs:472-473`); the migration adds a `serial_gettys` config field
    so the TTYs are operator-set (empty = no serial gettys).
11. **No `gentoo-sources` in the kernel batch** — the Rust emerges it next to
    `gentoo-kernel-bin` (`orchestrator.rs:337-342`, checked by `post_verify.rs`
    invariant 5). The distribution kernel ships its own prepared tree
    (`/usr/src/linux-<ver>-gentoo-dist-bin`, the `/usr/src/linux` target), so
    the batch, its vdb skip-gate and the verify are three packages.
12. **The installed packages form a `@bootstrap` set; the world file stays
    empty** — the Rust emerges bare atoms (`portage.rs:183-260`), which
    Portage records one by one in `/var/lib/portage/world`. Before each batch
    (S5 kernel, S6 access, S7 grub, S8 gentoolkit), `bootstrap-set.sh`
    appends the batch's atoms to `/etc/portage/sets/bootstrap` and
    `@bootstrap` to `world_sets` (form C); the batch is then emerged
    `--oneshot`. The base system is one named unit the owner can later hand
    over to their own sets (`emerge --deselect @bootstrap`). The script
    writes `world_sets` itself, before the merge, rather than running
    `emerge @bootstrap`: each stage keeps emerging exactly its own batch, as
    the Rust does (`emerge @bootstrap` in S6 would also merge any missing S5
    member), and a batch interrupted half-way is already selected when a
    resumed S4 depclean runs. `--oneshot` without the set would be wrong —
    that depclean would remove the finished batches.
13. **GRUB stays current after the install** — the Rust runs `grub-install`
    once (`bootloader.rs:96-118`) and nothing on the installed system repeats
    it, so a later `sys-boot/grub` update never reaches the EFI images and the
    modules in `/boot/grub`. S7 renders a `post_pkg_postinst` hook into
    `/etc/portage/bashrc` (`render-config.sh grub-refresh`) that runs
    `grub-install` for both images after every `sys-boot/grub` install. It has
    to be that file: `package.env` entries only take `KEY=value` lines. A
    `bashrc` the installer did not write is refused, not overwritten.

---

## 8. Failure model (explicit)

- **Command failure** (non-zero exit from a script/command): stop, report,
  escalate. Do not silently continue.
- **Verify failure** (post-check mismatch): warn + record (matches Rust
  `post_verify` verify-only); inspect before proceeding — do not abort the run.
- **Interruption** (SIGINT/SIGTERM): `chroot-phase.sh end` kills the active chroot
  process group; `clean-mounts.sh` recovers stale mounts on resume.

---

## 9. Build / phasing

1. **Scaffold** the repo: `README` (safety model), `config/example.noml`, dirs.
2. **Scripts first** (the safety floor): `clean-mounts.sh`, `chroot-phase.sh`,
   `render-config.sh`, `stage3-fetch.sh`, `provision-disk.sh`. Port command
   sequences verbatim from the Rust source; `shellcheck` clean.
3. **Skills**, stage by stage (S0→S8), each with the 6-section contract, every
   sub-step tagged A/B/C.
4. **Execution verification on a test disk (tiered), per stage** (cumulative, like
   the Rust `--stage`), confirming each form-A probe skips on re-run and each form-B
   file converges. The scripts are *executed* on a throwaway disk — the end-state is
   inspected, not text-checked:
   - **Tier 1 — loop device.** A file-backed disk (`fallocate` → `losetup` →
     `/dev/loopN`) with `PRIMARY_DRIVE` pointed at it. Execution-tests the
     **host-side** scripts: `provision-disk` (provision / attach / `--force` /
     `wipe_old`), `clean-mounts`, `stage3-fetch`. The device-identity gate and
     populated-refusal are *proven*, not just text-checked.
   - **Tier 2 — stage3 chroot on the loop disk.** Extract stage3 into the disk's
     root, mount `dev`/`proc`/`sys`, `chroot` in. Execution-tests **`chroot-phase`**
     (begin/exec/end, health gate, persisted-pgid kill), **`render-config`**
     (fstab / make.conf / binhost / NM), and the **in-chroot skills S3–S8**.
   - **Tier 3 — full VM (optional).** A guest OS + virtual disk, adding a real
     (virtual) **boot**. Only if we want to exercise the boot path before real
     hardware; it does *not* replace Tier 4 (real firmware).
5. **Parity check** against the Rust `post_verify` invariants (7 read-only checks,
   `post_verify.rs:36-199`): (1) make.conf keys present; (2) `make.profile` →
   configured profile; (3) fstab root entry; (4) `grub.cfg` + EFI fallbacks;
   (5) kernel batch in vdb; (6) NM connection profile; (7) package.license entry.
   Run on the Tier-2 chroot. Verify-only — a failed invariant is "inspect," not
   "abort."
6. **Real-hardware integration (Tier 4).** The final step on the actual target
   machine: the UEFI/NVRAM/GRUB boot end-to-end on real firmware. This is where the
   "needs real hardware" items in §10 are resolved.

---

## 10. Unverified — what the test disk resolves vs. what needs real hardware

**Resolved on the test disk:**
- **Tier 1 (loop device):** whether `umount -l` detaches nested pseudo submounts
  (run `clean-mounts` on the loop disk, inspect `/proc/mounts`).
- **Tier 2 (stage3 chroot):** in-chroot D-Bus / `systemd-machine-id-setup` behavior
  on a real (chrooted) system.

**Resolved by inspection (no target needed):**
- `BINHOST_V2_BASE` / `BINHOST_V3_BASE` constants (`system_config.rs:541,543`) —
  confirm against the live binhost before hardcoding in `render-config.sh`.

**Still needs real hardware (Tier 4):**
- The UEFI/NVRAM/GRUB boot end-to-end on real firmware — a VM's virtual firmware
  is not the target motherboard; this is the final integration step (§9.6).

---

## 11. Decisions

- **Skill format:** agent-agnostic markdown (resolved).
- **Config:** keep `.noml`/TOML as data the skills read (avoids re-inventing config).
- **Destructive confirmation:** two layers — the script asserts device identity +
  populated-refusal; the *agent* asks the user for `--force` before invoking.
- **Scope (recommended):** a vertical slice first — S0–S2 (preflight + disk +
  stage3, all host-side) to validate the model — then the in-chroot phases S3–S8.
