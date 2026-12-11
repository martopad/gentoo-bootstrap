# S1 — Disk (provision / attach)

Stage `10-disk`. **Host-side** (no chroot). Provisions the target disk
(destructive, gated) or attaches an already-provisioned one (mount-only).

Variables (from the config `FILE`): `$DEV` = `PRIMARY_DRIVE`, `$ROOT` =
`ARGPY`, `$VG` = `[LVM].volume_group` (LVM layout only).

## 1. Preconditions

- S0 passed: config valid, running as root (see `00-preflight`).
- `$ROOT` (`ARGPY`) exists as a directory on the host.
- `$DEV` is a real block device (`[ -b "$DEV" ]`).

## 2. Idempotence form + probe

`provision-disk.sh` — **A**: attach if the VG/partitions exist, else gated
provision (plan §5). Probes:

- **LVM:** `lvm vgdisplay "$VG"` — exit 0 = the volume group exists.
- **Both layouts:** `sgdisk --print "$DEV"` — reports existing partitions; a
  blank disk (no GPT) fails and is read as "no partitions".
- (The script re-probes with a stricter superset — `blkid`, `lsblk` — before
  any destructive op; the agent's probe only picks the subcommand.)

## 3. Setup

N/A — host-side stage, no chroot.

## 4. Action

1. **Probe (A: fact).**
   - LVM layout: `lvm vgdisplay "$VG"`.
   - Both layouts: `sgdisk --print "$DEV"` (partition count).
2. **Attach (A: the "already done" case).** If the VG (LVM) or the expected
   partitions (flat) exist →
   ```sh
   provision-disk.sh attach --config FILE --target DEV
   ```
   Mount-only — no partitioning, no mkfs, no `--force` (the script rejects
   `--force` on `attach`): `vgchange -ay` (idempotent) → `udevadm settle` →
   verify LVs (`lvs`) → `blkid` probes → idempotent swap activation → host
   mounts root → `$ROOT` + ESP → `$ROOT/efi`.
3. **Provision (A: gated destructive path).** If the VG/partitions are
   absent →
   ```sh
   provision-disk.sh provision --config FILE --target DEV
   ```
   `--target DEV` is **required** and must equal the config's `PRIMARY_DRIVE`
   exactly — the script asserts device identity before any destructive op.
   - Disk probes **empty** → run without `--force`.
   - Disk probes **populated** (partitions/content present — a previous
     partial provisioning, or a drive being deliberately wiped) →
     **two-layer destructive confirmation** below: ask the user for `--force`,
     then run
     ```sh
     provision-disk.sh provision --config FILE --target DEV --force
     ```

### Two-layer destructive confirmation

`provision` is the **only disk-data-destroying path** in this repo (plan §6).
Two layers, both must pass — never blind:

1. **Layer 1 — the script (deterministic).**
   - Device-identity assert: `--target` == config `PRIMARY_DRIVE`, exact
     string; must be a block device. A wrong-disk wipe is unrecoverable.
   - Populated-refusal: probe `sgdisk --print` / `blkid` / `lsblk`; if
     populated → refuse without `--force`.
   - On `--force`: echo the exact device path and require it **typed back**
     on stdin; then run the forced `wipe_old` (best-effort
     `swapoff $VG/$swap_lv` + probe-gated `vgremove -f` / `pvremove`) before
     re-provisioning.
2. **Layer 2 — the agent (you).** Before invoking `provision` with `--force`
   on a populated disk:
   - State the **exact device path** (`$DEV`) and that **all partitions and
     content on it will be destroyed**.
   - Ask the user for explicit confirmation. Pass `--force` **only** if the
     user consents — never infer consent, never pass it silently, never "try
     it and see".
   - Confirm with the user that `$DEV` is the intended drive. (The script's
     identity gate compares against the *config* — if `PRIMARY_DRIVE` in the
     config is wrong, both layers pass and the wrong disk is wiped; the
     config check belongs to the user, not to the script.)

The user declines → stop. Do not run `provision --force`.

**Partial-provisioning edge case:** if `attach` fails because partitions exist
but the VG is missing (a crashed provisioning left the disk half-done), the
disk is *populated* — go through the two-layer confirmation above and re-run
`provision --force` to re-provision from scratch.

## 5. Verify

- **Root mounted at `$ROOT`:** `findmnt "$ROOT"` shows a mount.
- **ESP mounted at `$ROOT/efi`:** `findmnt "$ROOT/efi"` shows a mount.
- **LVM layout only:** VG active — `lvm vgdisplay "$VG"` succeeds and
  `lvm lvs "$VG"` lists both the swap and root LVs.
- (Informational) swap active: `swapon --show`.

A failed verify = **inspect, do not abort** (plan §3/§8).

## 6. Teardown + on-failure

**Teardown:** N/A — host-side stage, no chroot to tear down.
**On-failure** (plan §8): a failed *command* → stop, report, escalate.
`provision-disk.sh` exiting non-zero means the disk state is unknown —
inspect it (`sgdisk --print "$DEV"`, `lvm vgdisplay "$VG"`, `/proc/mounts`)
before re-running anything; on resume, S0's `clean-mounts.sh` recovers any
partial mounts. A failed *verify* → inspect.
