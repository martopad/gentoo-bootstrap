# S4 — System (hostname / hosts / fstab / make.conf / binhost)

Stage `40-system`. **In-chroot** (the portage commands run inside `$ROOT`; the
file renders are host-side writes into the mounted tree). Sets the system
identity (hostname/hosts), renders the boot-critical `/etc/fstab`, appends the
app's make.conf keys, configures the binary package host (INI + `getuto`
keyring + license file), runs the early `@world` update + depclean, optimizes
the CPU flags, and sets the timezone. Ports the Rust
`InstallationPhase::SystemConfiguration` phase (`orchestrator.rs:257-329`).

Variables (from the config `FILE`): `$ROOT` = `ARGPY`, `$HOSTNAME` = `HOSTNAME`,
`$TIMEZONE` = `TIMEZONE`, `$BINHOST_URL` = `binhost_url`,
`$VG` = `[LVM].volume_group` (LVM layout only).

## 1. Preconditions

- S3 passed: the tree is synced, the profile selected and verified, the locale
  generated (see `30-base`).
- Running as root on the target (plan §0).
- Root mounted at `$ROOT` (S1) — the form-B renders are host-side writes into
  the mounted tree.
- LVM layout: the VG is active on the host (`provision-disk attach` left it
  up) — the `fstab` renderer's LVM gate (`lvs` + device-node `stat`) requires
  the LVs to exist (`render-config.sh`, porting `lvm.rs:322-374`).

## 2. Idempotence form + probe

| Sub-step | Form | Probe |
|---|---|---|
| hostname / hosts | **B — convergent write** | none — always (re)rendered via `render-config.sh` (a "skip if exists" on `/etc/hosts` would keep a stale hostname). |
| fstab | **B — convergent write** | none — always (re)rendered from live `blkid` probes. **The dangerous one:** a wrong key = no boot. **Do not** add a "skip if `/etc/fstab` exists" probe — a stale fstab with the wrong UUID/PARTUUID is the classic no-boot (plan §1 anti-pattern). |
| make.conf keys | **C — guarded mutation** | the renderer's verify-or-append: an expansion-form line is appended only if the exact rendered line is absent; a plain key only if the key is not already defined (`make_conf.rs:79-93`). |
| binhost INI | **B — convergent write** | none — always (re)rendered; the v2/v3 sections are config-driven (tri-state, `system_config.rs:659-664`). |
| `getuto` keyring | **B — unconditional** | none — `getuto` re-fetches the binpkg signing key; re-running is safe. |
| package.license | **B — convergent write** | none — always (re)rendered to the exact content (`system_config.rs:78-85`). |
| `@world` update + depclean | converge (not A/B/C) | none — `emerge` is convergent; re-running converges the tree. |
| `cpuid2cpuflags` | **C — guarded mutation** | trimmed-line dedup against `$ROOT/etc/portage/package.use`: the flags are appended only when not already present (`make_conf.rs:306-316`). |
| timezone | **B — convergent write** (preceded by an unconditional `emerge -1 sys-libs/timezone-data`) | none — the tzdata emerge converges (idempotent), then `/etc/timezone` + the `/etc/localtime` symlink are always (re)rendered (`system_config.rs:178-194`). |

There is **no form-A sub-step in S4** — no "skip if exists" probe on any of
these: the "probe → skip" logic applies **only** to form-A sub-steps (plan §1),
and this stage has none.

## 3. Setup

```sh
scripts/chroot-phase.sh begin "$ROOT" --config FILE
```

Ports the Rust run-phase preamble (`orchestrator.rs:600-746`): copies
`/etc/resolv.conf` into the chroot (`orchestrator.rs:614`, dangling-symlink fix
from `chroot.rs:44-60`), mounts `dev`/`proc`/`sys`/`run`
(`orchestrator.rs:615`, `mount.rs:120-169`), mounts the ESP at `$ROOT/efi` when
not already mounted (`orchestrator.rs:621-660`), and runs the **5-check health
gate** (`orchestrator.rs:662-746`): DNS `ping -c1 -W2 google.com`; tree
`ls -d /var/db/repos/gentoo` (auto-sync, bounded 1800 s, `orchestrator.rs:679`);
`eselect profile list`; disk `df -Pk /` ≥ `min_root_free_gb`; memory ≥ 1 GB.

## 4. Action

Ordering is the Rust's (`orchestrator.rs:277-323`): identity → fstab →
make.conf → binhost (+keyring, +license) → `@world` update → CPU flags →
timezone. The early `@world` runs as soon as the binary host is active,
before the kernel phase (`orchestrator.rs:310-317`).

All in-chroot commands go through `chroot-phase.sh exec "$ROOT" -- '<cmd>'`;
the form-B file renders are host-side calls to `render-config.sh` (the tree is
mounted, so the host path `$ROOT/…` is the chroot's `/…`).

1. **Advisory binhost probe (warn-only — not A/B/C).** Host-side, before the
   phase: for each *enabled* optional vN binhost section, `curl` its base URL
   and, on a **definite** 404/403, log a one-line warning telling the operator
   to set the config flag to false (`system_config.rs:545-582`, called at
   `orchestrator.rs:274`). Advisory only — a transient 5xx / timeout is
   "undetermined" and keeps the section; it never drops a section and never
   fails the stage.
2. **Hostname + hosts (B: convergent).**
   ```sh
   render-config.sh --config FILE "$ROOT" hostname
   render-config.sh --config FILE "$ROOT" hosts
   ```
   Exact content: `/etc/hostname` = `$HOSTNAME` + a trailing newline (a missing
   newline mis-parses in some tools, `system_config.rs:133-141`);
   `/etc/hosts` = the handbook form with both loopback addresses naming
   `$HOSTNAME` + `localhost` (`system_config.rs:153-169`).
3. **fstab (B: convergent — the dangerous one).**
   ```sh
   render-config.sh --config FILE "$ROOT" fstab
   ```
   Rendered from the live `blkid` UUID/PARTUUID probes + the LVM/flat layout
   (`build_fstab_entries`, `system_config.rs:728-816`; `configure_fstab`,
   `system_config.rs:200-229`). LVM layout: ESP at `/efi`
   (`vfat umask=0077,tz=UTC`), the swap LV, the root LV at `/`
   (`defaults,noatime`), keyed by device path — or `PARTUUID=` / `UUID=` when
   `fstab_device_key = false`; flat: per-role entries, root UUID-keyed when
   the probe found a UUID. The renderer gates on the LVM layout first
   (`lvs` + `stat` of both LV device nodes, `lvm.rs:322-374`): a missing or
   renamed LV must not produce an fstab pointing at a non-existent device.
   **A wrong key = no boot** — the render is always atomic (`.tmp` + `rename`)
   and never skipped.
4. **make.conf keys (C: verify-or-append).**
   ```sh
   render-config.sh --config FILE "$ROOT" make.conf
   ```
   The stage's make.conf is preserved; the app's three keys are appended
   (port of `write_make_conf`, `make_conf.rs:123-196`; `set_target_keys`,
   `make_conf.rs:45-49`):
   - `FEATURES="${FEATURES} getbinpkg binpkg-request-signature"` (expansion
     form — appended once; the exact-line dedup skips re-runs)
   - `USE="${USE} dist-kernel networkmanager"` (expansion form, same rule)
   - `GRUB_PLATFORMS="efi-64"` (plain — appended only when the key is not
     already defined, `make_conf.rs:79-93`)

   A stale global `ACCEPT_LICENSE=` line is cleared (the license posture is
   per-package in `package.license`, `make_conf.rs:149-161`).
5. **Binhost INI (B: convergent).**
   ```sh
   render-config.sh --config FILE "$ROOT" binhost
   ```
   The single-file `/etc/portage/binrepos.conf`: the `[gentoo]` section
   (priority 9959, `sync-uri` from `$BINHOST_URL`, `verify-signature = true`,
   `location = /var/cache/binhost/<section>` — each section carries its own
   binpkg cache dir, `system_config.rs:703-711`) always; the optional
   `[gentoo-x86-64-v2]` (9979) / `[gentoo-x86-64-v3]` (9999) sections only
   when their tri-state flag resolves on (absent = auto from the target CPU,
   `system_config.rs:659-664`; port of `render_binrepos_ini`,
   `system_config.rs:675-699`). A stage-shipped `binrepos.conf/` directory is
   replaced by the single file.
6. **`getuto` keyring (B: unconditional).**
   ```sh
   chroot-phase.sh exec "$ROOT" -- 'getuto'
   ```
   Fetches the Gentoo binpkg signing key that the INI's
   `verify-signature = true` requires. Runs **after** the INI write and
   **before** the `@world` update (`system_config.rs:87-98`).
7. **package.license (B: convergent).**
   ```sh
   render-config.sh --config FILE "$ROOT" license
   ```
   Exact content `sys-kernel/linux-firmware linux-fw-redistributable`
   (`system_config.rs:78-85`). Written before the kernel/tool batches so any
   license-mask check passes; an unattended `emerge` hard-fails on a missing
   entry, so a failure here is a command failure (section 6).
8. **`@world` update + depclean (converge).**
   ```sh
   chroot-phase.sh exec "$ROOT" -- 'emerge --update --deep --newuse --getbinpkg @world'
   chroot-phase.sh exec "$ROOT" -- 'emerge --depclean'
   ```
   (`portage.rs:148-175`.) Updates from the binhost where available.
   On a **resumed** run, `world_sets` already holds `@bootstrap` (S5-S8
   record it before each batch, plan §7 item 12): the update converges its
   members too, and the depclean keeps them. The batches are emerged
   `--oneshot`, so the set is the only thing holding them — never remove
   `@bootstrap` from `world_sets` to "clean up" a resume.
9. **`cpuid2cpuflags` (C: dedup-append `package.use`).**
   ```sh
   chroot-phase.sh exec "$ROOT" -- 'emerge -1 app-portage/cpuid2cpuflags'
   ```
   Then capture the flags and fold them into the single
   `/etc/portage/package.use` (port of `optimize_cpu_flags`,
   `system_config.rs:104-119`; `append_package_use_lines`,
   `make_conf.rs:222-324`):
   ```sh
   # cpuid2cpuflags' stdout is relayed through chroot-phase.sh's log(): the
   # wrapper's `chroot-phase: ` lines are printed to stdout (chroot-phase.sh:
   # 101-103), and the exec relay cats the whole phase log back out
   # (chroot-phase.sh:773-775; the exec log lines at :848 and :853). The Rust
   # reads only the tool's stdout (system_config.rs:104-119), so drop the
   # `chroot-phase: ` lines before the dedup-append.
   flags=$(scripts/chroot-phase.sh exec "$ROOT" -- 'cpuid2cpuflags' | grep -v '^chroot-phase: ')
   pkg_use="$ROOT/etc/portage/package.use"
   tmp="$pkg_use.tmp"
   # directory form: fold the stage-shipped files into the single file first
   # (package.use is line-oriented, so concatenation is equivalent;
   # make_conf.rs:281-304), then remove the directory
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
   # trimmed-line dedup-append (make_conf.rs:306-316)
   while IFS= read -r line; do
     [ -n "$(printf '%s' "$line" | tr -d '[:space:]')" ] || continue
     if ! awk -v l="$line" '
           { s = $0; sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s) }
           s == l { f = 1; exit }
           END { exit !f }' "$tmp"; then
         printf '%s\n' "$line" >> "$tmp"
     fi
   done <<< "$flags"
   # atomic publish (plan §7 item 8)
   mv "$tmp" "$pkg_use"
   ```
10. **Timezone (B: convergent; two-part).**
    *a. Timezone data (B: converge).*
    ```sh
    chroot-phase.sh exec "$ROOT" -- 'emerge -1 sys-libs/timezone-data'
    ```
    *b. Render (B: convergent).*
    ```sh
    render-config.sh --config FILE "$ROOT" timezone
    ```
    Writes `/etc/timezone` (`$TIMEZONE` + newline) and the `/etc/localtime`
    symlink → `/usr/share/zoneinfo/$TIMEZONE`, validated to exist in `$ROOT`
    before linking (a dangling `/etc/localtime` breaks `date`; port of
    `setup_timezone`, `system_config.rs:178-194`). The emerge (a) must precede
    the render (b) — the symlink target ships with the package.

## 5. Verify

All post-checks are *verify-only* (warn + record — plan §3/§8); the command
failures above are the stop-and-escalate boundary.

- **Identity:** `cat "$ROOT/etc/hostname"` prints `$HOSTNAME`;
  `$ROOT/etc/hosts` names it on both loopback lines.
- **fstab root entry:** `$ROOT/etc/fstab` has a `/` entry whose device key
  matches the layout (LVM: `/dev/$VG/<root_lv>` or `UUID=<probed>`; flat:
  `UUID=<probed>` or the root partition path) and an `/efi` entry
  (`post_verify.rs` invariant 3; a mismatch = inspect, do not abort).
- **make.conf:** the three app keys are present, the stage's own lines are
  preserved, and each app line appears exactly once (the re-run idempotence
  the Rust's `test_write_make_conf_rerun_is_idempotent` asserts).
- **binhost INI:** `$ROOT/etc/portage/binrepos.conf` is a single file with a
  `[gentoo]` section (`sync-uri` = `$BINHOST_URL`,
  `verify-signature = true`); the v2/v3 sections match the config tri-state.
- **keyring:** `getuto` exited 0, run after the INI write (ordering).
- **package.license:** exact content `sys-kernel/linux-firmware
  linux-fw-redistributable` (`post_verify.rs` invariant 7).
- **CPU flags:** `$ROOT/etc/portage/package.use` carries the
  `cpuid2cpuflags` lines exactly once (trimmed-line dedup).
- **timezone:** `cat "$ROOT/etc/timezone"` = `$TIMEZONE`;
  `[ -e "$ROOT/usr/share/zoneinfo/$TIMEZONE" ]` and
  `readlink "$ROOT/etc/localtime"` = `/usr/share/zoneinfo/$TIMEZONE`.

A failed verify = **inspect, do not abort** (plan §3/§8): re-run the probe,
diff the rendered file, or re-run the sub-step before moving to S5.

## 6. Teardown + on-failure

**Teardown:** `scripts/chroot-phase.sh end "$ROOT"` — kills every tracked exec
process group (the persisted pidfile, `<root>/.chroot-phase.pids`), then LIFO
unmounts `/efi`, `run`, `sys`, `proc`, `dev` (`chroot.rs:192-211`,
`orchestrator.rs:750-752`). Run it at the end of the stage, and also on
interrupt (SIGINT/SIGTERM, plan §8).

**On-failure** (plan §8):
- A failed *command* — a `render-config.sh` renderer (especially `fstab`),
  `getuto`, the `@world` update, `cpuid2cpuflags`, the timezone emerge, a
  `begin` health gate → **stop, report, escalate**. A failed `fstab` render
  (the LVM gate, a missing config key) leaves the previous fstab intact
  (atomic write) — inspect the cause before re-running.
- A failed *verify* (hostname mismatch, fstab key mismatch, a missing
  make.conf key) → **warn + record, inspect** before proceeding. The common
  cause is a config error (`HOSTNAME` / `TIMEZONE` / `binhost_url`) — fix the
  config and re-run the sub-step (form B re-renders; form C re-appends
  guarded).
- **Resume:** S0's `clean-mounts.sh` recovers stale mounts; `begin` re-runs
  the health gate; re-running the whole stage is safe — every sub-step is
  form B or a guarded append (C).
