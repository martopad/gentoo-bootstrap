# S0 — Preflight

Stage `00-preflight`. **Host-side** (no chroot). Runs first — on every run and
on every resume (plan §6: `clean-mounts.sh` first, on every resume).

Inputs: the NOML config file (`FILE`, `config/example.noml` format).
`$ROOT` = the config's `ARGPY` (the host-side mount target of the Gentoo root).

## 1. Preconditions

- Running as **root on the target machine** (the workflow runs natively on the
  target, plan §0 — every host-side probe assumes this).
- **x86_64** architecture.
- **UEFI** firmware (not legacy BIOS).
- ESP formatted **`vfat`** (asserted by the config validation below — the
  `efi` partition's `filesystem` must be `vfat`).
- **Secure Boot off** (the GRUB image is unsigned).
- A valid, readable config file (`FILE`) exists.

## 2. Idempotence form + probe

| Sub-step | Form | Probe |
|---|---|---|
| root check | **A — fact** | `id -u` must print `0` |
| hardware assertion (x86_64 / UEFI / Secure Boot off) | **A — fact** | `uname -m`; `[ -d /sys/firmware/efi ]`; `mokutil --sb-state` |
| config parse + validate | validation (not A/B/C) | read `FILE`; run the checks in Action step 3 |
| stale-mount detection | **A — fact** | probe `/proc/mounts` for `{root}`, `{root}/efi`, `{root}/{dev,proc,sys,run}` |
| stale-mount cleanup | **A — skip-gate** | skip if no stale mounts |

The "probe → skip" logic applies **only** to form-A sub-steps (plan §1).

## 3. Setup

N/A — host-side stage, no chroot.

## 4. Action

1. **Root check (A: fact).** `id -u` → must be `0`. Otherwise stop — every
   script and probe in this repo requires root.
2. **Hardware assertion (A: fact).**
   - `uname -m` → `x86_64`.
   - UEFI: `[ -d /sys/firmware/efi ]` → present (a UEFI boot exposes
     `/sys/firmware/efi`; a BIOS boot does not).
   - Secure Boot: `mokutil --sb-state` (where installed) → reports
     `SecureBoot disabled`. If `mokutil` is unavailable the state cannot be
     probed — ask the user to confirm Secure Boot is off, and record the answer.
   - ESP `vfat`: covered by the config validation below (the `efi` partition's
     `filesystem` must be `vfat`).
   A failed assertion → stop before any disk work (plan §0).
3. **Config parse + validate (validation — not A/B/C).** Read `FILE` (NOML)
   and check, mirroring the Rust validator (`config.rs`):
   - `ARGPY` present and non-empty (this is `$ROOT`).
   - `PRIMARY_DRIVE` starts with `/dev/`.
   - `PROFILE` is a real eselect profile path: contains `/`, is not the legacy
     sentinel `stable` / `default`, matches the
     `default/linux/<arch>/<major.minor>/<flavor>` shape. (S0 can only validate
     the *format* — the check that the profile exists in the stage's
     `profiles/` tree happens in S3, after stage3 is extracted.)
   - `IMAGE` present (the pinned stage3 tarball for S2).
   - Layout consistency: no `[LVM]` table → flat, `[[PARTITIONS]]` is exactly
     `[efi, swap, root]`; `[LVM]` present → exactly `[efi, lvm]` in that order.
   - Every `[[PARTITIONS]]` entry has `label`, `size`, `uuid` (valid UUID),
     `type`, `filesystem`, with a valid role/type/filesystem combination
     (`efi`→`vfat`, `swap`→`swap`, `root`/`data`/`home`→`ext4|xfs|btrfs`,
     `lvm`→`none`); sizes parse (`K/M/G/T` suffixes); size `0` only on the
     last partition.
   - `[LVM]` (when present): `volume_group`, `swap_lv`, `root_lv` (distinct),
     `swap_size` (`auto` or a size ≥ 1 MiB), `root_filesystem`
     (`ext4|xfs|btrfs`), optional `pv_uuid` (valid UUID).
   - `[NETWORK]`: a present-but-empty `SSID` or `PASSWORD` fails validation
     (populate the value, or delete the line for an open network).
   Any validation failure → **stop**: the config is the source of truth for
   the destructive disk path; do not proceed with a malformed config.
4. **Stale-mount detection (A: fact).** Probe `/proc/mounts` for mounts at
   `{root}`, `{root}/efi` and the pseudo submounts `{root}/{dev,proc,sys,run}`
   (left by a crashed previous run):

   ```sh
   awk -v r="$ROOT" '$2 == r || index($2, r "/") == 1' /proc/mounts
   ```

   Any line returned = a stale mount.
5. **Stale-mount cleanup (A: skip-gate).** If step 4 found stale mounts →
   `clean-mounts.sh "$ROOT"`. If it found none → **skip**.
   (`clean-mounts.sh` is also safe on a clean state — every `umount` failure is
   expected and ignored — so it is the resume entry point, plan §6. It
   requires `$ROOT` to be a directory; a stale mount at `$ROOT` guarantees
   that, so the gate is well-formed.)

## 5. Verify

- **Config valid:** every check in Action step 3 passes (`PRIMARY_DRIVE`
  starts with `/dev/`, `PROFILE` is a real eselect path, layout consistent, …).
- **No stale mounts:** the step-4 `/proc/mounts` probe returns nothing for
  `$ROOT` and its submounts.
- **Hardware asserted:** `x86_64` + UEFI + Secure Boot off recorded.

A failed verify = **inspect, do not abort** (plan §3/§8): fix the config or
re-run the probe before moving to S1.

## 6. Teardown + on-failure

**Teardown:** N/A — host-side stage, no chroot to tear down.
**On-failure** (repo-wide failure model, plan §8): a failed *command*
(non-zero exit) → stop, report, escalate; a failed *verify* → warn + record,
inspect before proceeding.
