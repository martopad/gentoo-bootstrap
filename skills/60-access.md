# S6 — Access (systemd init / services / SSH / PAM)

Stage `60-access`. **In-chroot** (all the work runs inside `$ROOT`; the
`package.use` write is a host-side file operation). Initializes systemd
(machine-id + presets), pins the `lvm2` USE flag, runs the access-batch
emerge, rebuilds the linker cache, probes the target's LVM activation,
enables the access services (SSH, chrony, the serial gettys), deploys the SSH
key, and configures passwordless TTY login. Ports the Rust
`InstallationPhase::AccessAndInit` phase (`orchestrator.rs:396-486`).

Variables (from the config `FILE`): `$ROOT` = `ARGPY`, `$SSH_KEY` =
`SSH_PUBLIC_KEY`, `$VG` = `[LVM].volume_group` (LVM layout only). The
`serial_gettys` config key (a space- or comma-separated list of TTY names —
the migration value-add, plan §7 item 10; the Rust hardcodes
`getty@ttyS0.service` / `getty@ttyS1.service`, `orchestrator.rs:472-473`) is
read from `FILE` in step 7; absent/empty → no serial gettys.

## 1. Preconditions

- S5 passed: the kernel batch is installed (or skipped by the vdb probe), the
  initramfs is LVM-complete.
- Running as root on the target (plan §0).
- Root mounted at `$ROOT` (S1).
- `serial_gettys` semantics: absent or empty → **no** serial gettys are
  enabled (the operator decides; the Rust's hardcoded `ttyS0`/`ttyS1` pair is
  gone).

## 2. Idempotence form + probe

| Sub-step | Form | Probe |
|---|---|---|
| `systemd-machine-id-setup` | **B — unconditional** | none. The tool is **already idempotent** (it only writes `/etc/machine-id` when it is empty) — **do not** add a form-A "skip if `/etc/machine-id` exists" probe (plan §7 item 1: the earlier guard idea is dropped). |
| `preset-all --preset-mode=enable-only` | **B — unconditional** | none — presets re-apply (enable-only: the target is a fresh install, so the preset set only ever adds, `system_config.rs:240-244`). |
| lvm2 use-flags | **C — guarded** | trimmed-line dedup against `$ROOT/etc/portage/package.use` (`sys-fs/lvm2 lvm`; `make_conf.rs:306-316`), written **before** the batch emerges `sys-fs/lvm2` (`portage.rs:274-279`). |
| `@bootstrap` registration | **C — guarded** | `scripts/bootstrap-set.sh`: an atom is appended to `$ROOT/etc/portage/sets/bootstrap`, and `@bootstrap` to `$ROOT/var/lib/portage/world_sets`, only when no trimmed line already equals it (plan §7 item 12). Runs **before** the emerge, every run. |
| access-batch emerge | converge (not A/B/C) | none — `emerge` is convergent; a re-run merges only what is missing. |
| `ldconfig` | **B — unconditional** | none — the cache rebuild is always safe, and necessary here: the cache can be stale relative to the just-merged binaries (observed at S6, `orchestrator.rs:448-462`). |
| `probe_lvm_activation` | **A — fact (verify-only assertion, WARN)** (LVM layout only) | `lvm vgchange -ay $VG && lvm vgdisplay $VG` inside the chroot (`orchestrator.rs:47-60`). A failure is a **warning**, never an abort — it predicts the first-boot LVM stall that S8's boot-activation hardens against. **Not a skip gate.** |
| enable sshd / chronyd / gettys | **B — unconditional** | none — `systemctl enable` is idempotent (re-enabling an enabled unit is a no-op). The gettys are **config-driven** from `serial_gettys` (value-add over the Rust's hardcoded `ttyS0`/`ttyS1`). |
| SSH key deploy | **C — guarded** | append-if-absent: the configured key is appended to `/root/.ssh/authorized_keys` only when no trimmed line already equals it (`credential_manager.rs:43-65`). |
| PAM `nullok` | **C — check-before-edit** (value-add) | for each of the three PAM files that exists: edit only when a `pam_unix.so` line **lacks** `nullok`. The Rust's unguarded `sed -i` re-runs append `nullok` again → `nullok nullok` drift (`credential_manager.rs:97-107`); the guard makes the step idempotent. |
| `passwd -d root` | **B — unconditional** | none — clearing an already-cleared password is a no-op. Destructive-adjacent (clears the root password) — plan §6. |

The form-A sub-step is a **verify-only assertion** (warn + record), not a
skip gate: it never skips or aborts the stage (plan §3/§8).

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

Ordering is the Rust's (`orchestrator.rs:430-481`): systemd init → lvm2
flags → `@bootstrap` registration → batch → `ldconfig` → LVM probe → service enables → SSH key →
passwordless TTY.

All in-chroot commands go through `chroot-phase.sh exec "$ROOT" -- '<cmd>'`;
the `package.use` write is host-side.

1. **`systemd-machine-id-setup` (B: unconditional — no guard).**
   ```sh
   chroot-phase.sh exec "$ROOT" -- 'systemd-machine-id-setup'
   ```
   (`system_config.rs:236-238`.) Already idempotent: it only writes
   `/etc/machine-id` when it is empty. **Do not** add a form-A "skip if
   `/etc/machine-id` exists" probe — the tool is the guard.
2. **Presets (B: unconditional).**
   ```sh
   chroot-phase.sh exec "$ROOT" -- 'systemctl preset-all --preset-mode=enable-only'
   ```
   (`system_config.rs:240-244`.)
3. **lvm2 use-flags (C: guarded dedup-append, host-side).** Written **before**
   the batch emerges `sys-fs/lvm2` (HANDBOOK.md §9: the target's LVM userland
   needs the `lvm` USE flag, `portage.rs:274-279`):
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
   line='sys-fs/lvm2 lvm'
   if ! awk -v l="$line" '
         { s = $0; sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s) }
         s == l { f = 1; exit }
         END { exit !f }' "$tmp"; then
     printf '%s\n' "$line" >> "$tmp"
   fi
   mv "$tmp" "$pkg_use"
   ```
4. **Access-batch emerge (converge).** Register the batch in `@bootstrap`
   first (C, plan §7 item 12), then emerge it `--oneshot` — the set, not the
   world file, keeps the packages selected:
   ```sh
   scripts/bootstrap-set.sh "$ROOT" app-shells/bash-completion net-misc/chrony net-misc/networkmanager sys-fs/xfsprogs sys-fs/dosfstools sys-fs/lvm2 sys-block/io-scheduler-udev-rules sys-apps/arch-chroot app-editors/vim app-editors/nano app-editors/neovim net-misc/openssh
   chroot-phase.sh exec "$ROOT" -- 'emerge --oneshot --getbinpkg --verbose app-shells/bash-completion net-misc/chrony net-misc/networkmanager sys-fs/xfsprogs sys-fs/dosfstools sys-fs/lvm2 sys-block/io-scheduler-udev-rules sys-apps/arch-chroot app-editors/vim app-editors/nano app-editors/neovim net-misc/openssh'
   ```
   The 12-package list is the Rust's verbatim
   (`orchestrator.rs:406-426`). This batch is where the target first does
   real source builds (the official binhost has no binary matching the
   `networkmanager` USE override, so NM and its deps build from source) —
   hence step 5.
5. **`ldconfig` (B: unconditional).**
   ```sh
   chroot-phase.sh exec "$ROOT" -- 'ldconfig'
   ```
   P0-H hardening: the tree's `/etc/ld.so.cache` can be stale relative to the
   just-merged binaries (observed at S6: the runtime linker failed to find
   `libexpat.so.1`, breaking every python/glib build tool, while
   `ldconfig -p` still listed it — only a rebuild repaired it,
   `orchestrator.rs:448-462`).
6. **`probe_lvm_activation` (A: verify-only assertion, WARN — LVM layout only;
   flat: skip, the Rust's `None` arm is a no-op,
   `orchestrator.rs:47-50`).**
   ```sh
   chroot-phase.sh exec "$ROOT" -- "lvm vgchange -ay $VG && lvm vgdisplay $VG"
   ```
   Exercises the exact tooling the first-boot udev applet path
   (`69-dm-lvm.rules` → `lvm vgchange -aay`) depends on. **Failure is a
   warning, not a stop** — record it and continue; the post-boot story is
   bounded by S8's `lvm-boot-activate-$VG` oneshot (90 s) + the documented
   un-stick procedure (kill a wedged `lvm`/`lvmpolld`, or
   `lvm vgchange -ay` from a console, `orchestrator.rs:42-45`).
7. **Enable sshd / chronyd / serial gettys (B: unconditional `systemctl
   enable`).**
   ```sh
   chroot-phase.sh exec "$ROOT" -- 'systemctl enable sshd'
   chroot-phase.sh exec "$ROOT" -- 'systemctl enable chronyd.service'
   ```
   (`orchestrator.rs:470-471`.) Then the **config-driven** gettys — read the
   TTY list from the config's `serial_gettys` and enable one unit per TTY
   (value-add over the Rust's hardcoded `getty@ttyS0.service` /
   `getty@ttyS1.service`, `orchestrator.rs:472-473`):
   ```sh
   # read the optional top-level serial_gettys key from the config (the same
   # awk NOML subset render-config.sh uses); a quoted value's quotes are
   # stripped and commas become spaces (B's concrete reader)
   ttys=$(awk '/^[[:space:]]*serial_gettys[[:space:]]*=/ {
       sub(/^[^=]*=[[:space:]]*/, ""); sub(/[[:space:]]*#.*$/, "");
       gsub(/"/, ""); gsub(/,/, " "); print; exit }' FILE || true)
   for tty in $ttys; do
     chroot-phase.sh exec "$ROOT" -- "systemctl enable getty@$tty.service"
   done
   ```
   `serial_gettys` absent or empty → `ttys` is empty → the loop enables
   nothing (no serial gettys).
8. **SSH key deploy (C: append-if-absent).** Host-side file writes (the chroot
   shares the host's mount namespace) + one chroot command, port of
   `deploy_ssh_keys`, `credential_manager.rs:21-80`:
   ```sh
   install -d -m 700 "$ROOT/root/.ssh"
   auth="$ROOT/root/.ssh/authorized_keys"
   key=$(printf '%s' "$SSH_KEY" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')   # leading/trailing trim only (internal spaces preserved) — the Rust's public_key.trim() (credential_manager.rs:46); the trimmed-line compare is :48
   tmp="$auth.tmp"
   cat "$auth" > "$tmp" 2>/dev/null || : > "$tmp"
   # append-if-absent: a trimmed-line match counts the key as present
   # (credential_manager.rs:43-49); one key per line — close a missing
   # trailing newline before appending (:55-61)
   if ! awk -v l="$key" '
         { s = $0; sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s) }
         s == l { f = 1; exit }
         END { exit !f }' "$tmp"; then
     [ -s "$tmp" ] && [ "$(tail -c1 "$tmp")" != "" ] && printf '\n' >> "$tmp"
     printf '%s\n' "$key" >> "$tmp"
   fi
   mv "$tmp" "$auth"
   chmod 600 "$auth"
   chroot-phase.sh exec "$ROOT" -- 'systemctl enable sshd'
   ```
   No truncate on re-runs: an out-of-band key added between runs survives,
   and the configured key is never doubled (`credential_manager.rs:156-194`
   asserts both). The final `systemctl enable sshd` is the Rust's own
   (`credential_manager.rs:77`) — idempotent with step 7.
9. **Passwordless TTY login (B + C; the Rust's `configure_passwordless_tty`,
   `credential_manager.rs:86-110`).**
   *a. `passwd -d root` (B: unconditional — destructive-adjacent, plan §6).*
   ```sh
   chroot-phase.sh exec "$ROOT" -- 'passwd -d root'
   ```
   *b. PAM `nullok` (C: check-before-edit, per line — the migration value-add
   over the Rust's unguarded `sed -i`, `credential_manager.rs:97-107`).* For
   each of the three PAM files **that exists**, add `nullok` **only to the
   `pam_unix.so` lines that lack it** — the Rust's bare
   `sed -i '/pam_unix.so/s/pam_unix.so/pam_unix.so nullok/'` edits **every**
   `pam_unix.so` line, so re-runs drift it to `nullok nullok` (a line that
   already carries `nullok` is left alone by the per-line address below):
   ```sh
   for f in /etc/pam.d/login /etc/pam.d/system-auth /etc/pam.d/common-auth; do
     p="$ROOT$f"
     [ -f "$p" ] || continue                       # the Rust ignores missing files (credential_manager.rs:105)
     # per-line gate (B): edit only when some pam_unix.so line lacks nullok
     if awk '/pam_unix\.so/ && !/nullok/ { hit=1 } END { exit !hit }' "$p"; then
       # per-line sed (B): add nullok only to the pam_unix.so lines lacking it
       chroot-phase.sh exec "$ROOT" -- "sed -i '/pam_unix\.so/ {/nullok/! s/pam_unix\.so/pam_unix.so nullok/}' $f"
     fi
   done
   ```

## 5. Verify

Verify-only (warn + record — plan §3/§8); the command failures above are the
stop-and-escalate boundary.

- **machine-id:** `[ -s "$ROOT/etc/machine-id" ]` (a non-empty file).
- **presets:** `systemctl preset-all --preset-mode=enable-only` ran
  (section 4 order) — the presets are the enable-set baseline.
- **lvm2 flag:** `sys-fs/lvm2 lvm` present (trimmed) in
  `$ROOT/etc/portage/package.use`.
- **`@bootstrap`:** the set file lists the 12 access atoms after S5's
  three; the world file names none of them.
- **access batch:** the 12 packages' vdb dirs exist under
  `$ROOT/var/db/pkg/` (spot-check `sys-fs/lvm2`, `net-misc/openssh`,
  `net-misc/networkmanager`).
- **LVM probe:** `lvm vgchange -ay $VG && lvm vgdisplay $VG` succeeds in the
  chroot — if it does not, the recorded WARN stands (first-boot activation
  may stall; S8 bounds it).
- **services:** `chroot-phase.sh exec "$ROOT" -- 'systemctl is-enabled sshd
  chronyd.service'` reports `enabled` for both, and each `getty@<tty>.service`
  from `serial_gettys` reports `enabled` (offline `is-enabled` reads the
  symlinks — no systemd running needed).
- **SSH key:** `$ROOT/root/.ssh/authorized_keys` contains the configured key
  **exactly once** (trimmed-line), mode 0600; `$ROOT/root/.ssh` mode 0700.
- **PAM:** each existing PAM file's `pam_unix.so` line carries `nullok`
  **exactly once** — `grep 'pam_unix.so' "$ROOT/etc/pam.d/login"` must not
  show `nullok nullok` (the drift the guard prevents).
- **root password:** `chroot-phase.sh exec "$ROOT" -- 'passwd -S root'`
  reports no password set.

A failed verify = **inspect, do not abort** (plan §3/§8).

## 6. Teardown + on-failure

**Teardown:** `scripts/chroot-phase.sh end "$ROOT"` — kills every tracked exec
process group (the persisted pidfile, `<root>/.chroot-phase.pids`), then LIFO
unmounts `/efi`, `run`, `sys`, `proc`, `dev` (`chroot.rs:192-211`,
`orchestrator.rs:750-752`). Run it at the end of the stage, and also on
interrupt (SIGINT/SIGTERM, plan §8).

**On-failure** (plan §8):
- A failed *command* — `bootstrap-set.sh`, the access-batch emerge, `ldconfig`, a `systemctl
  enable`, `passwd -d root`, a `begin` health gate → **stop, report,
  escalate**.
- A failed *form-A probe* (`probe_lvm_activation`) → **WARN + record only** —
  never a stop; S8's boot-activation hardening is the bounded post-boot
  answer.
- **emerge context:** the access batch is the Rust's
  binary-first-then-retry-then-source sequence (`portage.rs:183-260`). A
  binary attempt failing twice is a normal fallback (expected for
  `networkmanager` — no matching binary), not a stop; a source-build
  failure **is** a stop.
- A failed *verify* (a key duplicated, a PAM line drifted, a service not
  enabled) → **warn + record, inspect** before moving to S7: re-read
  `authorized_keys`, `grep nullok` the PAM files, `systemctl is-enabled` the
  units.
- **Resume:** S0's `clean-mounts.sh` recovers stale mounts; every sub-step is
  form B, a guarded append (C), or a converge — re-running the stage is
  safe. The PAM guard and the SSH append-if-absent are what make the
  re-run safe.
