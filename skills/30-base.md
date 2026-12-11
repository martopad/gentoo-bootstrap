# S3 — Base (portage sync / profile / locale)

Stage `30-base`. **In-chroot** (all the work runs inside `$ROOT`). Synchronizes
the portage tree, selects the configured profile and verifies it against the
stage, then configures the locale. Ports the Rust `InstallationPhase::BaseSetup`
phase (`orchestrator.rs:229-255`).

Variables (from the config `FILE`): `$ROOT` = `ARGPY`, `$PROFILE` = `PROFILE`,
`$LOCALE` = the target locale string. The Rust hardcodes `en_US.UTF-8 UTF-8`
(`orchestrator.rs:249`) and the config has no locale key, so `$LOCALE` is
exactly that hardcoded value — keep the full `en_US.UTF-8 UTF-8` form (the
base/eselect derivation in section 4 relies on it) until the config gains a
`LOCALE` key.

## 1. Preconditions

- S2 passed: the stage3 tree is extracted (**root mounted at `$ROOT`**, ESP at
  `$ROOT/efi`).
- Running as root on the target (plan §0).
- `$PROFILE` is a real eselect profile path (`default/linux/<arch>/<major.minor>/<variant>`,
  e.g. `default/linux/amd64/23.0/systemd`) — S0 validated the *format*; that it
  exists under the repo's `profiles/` is confirmed here (`eselect profile list`).
  The stage's profile major.minor must match `$PROFILE`'s (the verify below
  enforces this — align `PROFILE` with the stage, not the other way round).
- Network reachability for the sync (already asserted by the `begin` health
  gate — `ping -c1 -W2 google.com`, `orchestrator.rs:662-669`).

## 2. Idempotence form + probe

| Sub-step | Form | Probe |
|---|---|---|
| portage sync | **B — unconditional** | none. There is **no** skip-gate here: the repo-dir existence check lives only in the `chroot-phase.sh begin` health gate (`ls -d $ROOT/var/db/repos/gentoo`, auto-`emerge --sync` if missing, `orchestrator.rs:671-693`). Re-syncing an existing tree is safe (a fresh snapshot, `portage.rs:21-45`). **Do not add a "skip if `/var/db/repos/gentoo` exists" probe.** |
| profile set + verify | **B — unconditional** | none. `eselect profile set` rewrites the `make.profile` symlink; the verification is the post-check (section 5), not a skip. |
| locale | **B — unconditional** | none. `locale.gen` is re-rendered (line-replace), `locale-gen` re-runs, `eselect locale set` reapplies, `env-update` regenerates. The stage's `etc/portage/profile` *directory* is left alone (see the note in section 4). |

There is **no form-A sub-step in S3** — no "skip if exists" probe on any of
these: the "probe → skip" logic applies **only** to form-A sub-steps (plan §1),
and this stage has none.

## 3. Setup

```sh
scripts/chroot-phase.sh begin "$ROOT" --config FILE
```

Ports the Rust per-phase preamble (`orchestrator.rs:600-746`): copies
`/etc/resolv.conf` into the chroot (`orchestrator.rs:614`, dangling-symlink fix
from `chroot.rs:44-60`), mounts `dev`/`proc`/`sys`/`run`
(`orchestrator.rs:615`, `mount.rs:120-169`), mounts the ESP at `$ROOT/efi` when
not already mounted (`orchestrator.rs:621-660`), and runs the **5-check health
gate** (`orchestrator.rs:662-746`): DNS `ping -c1 -W2 google.com`; tree
`ls -d /var/db/repos/gentoo` (auto-sync, bounded 1800 s, `orchestrator.rs:679`);
`eselect profile list`; disk `df -Pk /` ≥ `min_root_free_gb`; memory ≥ 1 GB.

The health gate is what makes the S3 sync (form B) safe on a resume: on a fresh
stage3 tree the repo dir is absent and `begin` syncs it once *before* the
Action runs; on an already-synced tree the gate passes and the Action re-syncs
to a fresh snapshot.

## 4. Action

All commands run inside the chroot via the script:
`chroot-phase.sh exec "$ROOT" -- '<cmd>' [--config FILE]` (bounded by
`global_timeout`, process-group tracked; `orchestrator.rs:613-614` /
`chroot.rs:135-157`).

1. **Portage sync (B: unconditional converge).**
   ```sh
   chroot-phase.sh exec "$ROOT" -- 'emerge-webrsync'
   ```
   If that fails, fall back to `emerge --sync`
   (`portage.rs:21-45`; the fallback is taken when `emerge-webrsync` is
   absent) — the skill keeps the Rust's webrsync-first / `emerge --sync`
   fallback rather than mandating one of the two:
   ```sh
   chroot-phase.sh exec "$ROOT" -- 'emerge --sync'
   ```
   After success, confirm the tree is populated — `ls -d /var/db/repos/gentoo`
   inside the chroot (`portage.rs:37-42`; a failure here is a command failure:
   stop, do not proceed).
   *Timeout:* the Rust's `global_timeout` path is `t1` (`orchestrator.rs:234`,
   `portage.rs:21`); the health-gate auto-sync inside `begin` is hard-bounded
   at 1800 s (`orchestrator.rs:679`, `chroot-phase.sh:95`).
2. **Profile set + verify (B: unconditional).**
   ```sh
   chroot-phase.sh exec "$ROOT" -- "eselect profile set $PROFILE"
   ```
   (`orchestrator.rs:246`, `portage.rs:77-79`.) The verify (section 5) reads
   the target's `make.profile` back host-side.
   *Do not delete `$ROOT/etc/portage/profile`.* That is the stage's per-repo
   profile-overlay *directory* (holding an empty `package.use.force/`), not the
   selection file. `eselect profile set` manages the **`make.profile` symlink**
   beside it; the stub directory survives (`portage.rs:56-59`, the regression
   test `test_set_and_verify_profile_keeps_stage_stub_directory`). Clearing it
   would delete a legitimate system directory.
3. **Locale (B: unconditional; four-part sequence).**
   *a. `locale.gen` line-replace (host-side write).* Port of
   `localization.rs:59-109`:
   - Read `$ROOT/etc/locale.gen`.
   - For each line, strip leading `#`/whitespace and keep lines that **do not**
     name the target locale. Match either the exact target (`$LOCALE`, e.g.
     `en_US.UTF-8 UTF-8`) or its **base** locale (`en_US`, followed by
     whitespace or `.`): such lines are replaced by the **target locale line**.
   - If none matched, append the target line.
   - Write the result back (atomic: `.tmp` + `rename` — a migration value-add,
     plan §7 item 8, `MIGRATION-PLAN.md:270`; the Rust is a plain `fs::write`,
     `localization.rs:105`).

   The render (`locale.gen` is form B — **always re-rendered**, never skipped).
   Match **all** lines whose base locale is the target's (`localization.rs:79-97`
   also drops a stale same-base encoding, e.g. a commented
   `# en_US.ISO-8859-1 ISO-8859-1` when the target is `en_US.UTF-8 UTF-8`),
   then append the target line if nothing matched. The transform is
   **convergent**: the target line is printed **exactly once** (not once per
   matching line) — which is what the Verify in section 5 asserts. The spec
   lists `locale.gen` line-replace as an inline Action step; no script in
   `scripts/` renders it (none does today), so the awk render below is the
   deterministic substitute — `render-config.sh` is for the file renders it
   owns (S4/S7/S8) and does **not** touch `locale.gen`.

   ```sh
   # target line, e.g. "en_US.UTF-8 UTF-8"; base = first token split on . or space
   tmp="$ROOT/etc/locale.gen.tmp"
   base=${LOCALE%%[ .]*}
   awk -v line="$LOCALE" -v base="$base" '
     { t=$0; sub(/^[[:space:]]*#?[[:space:]]*/, "", t) }
     !($0 ~ /^[[:space:]]*$/) && (t==line || t==base || index(t, line)==1 \
        || (index(t, base)==1 && (length(t)==length(base) || substr(t,length(base)+1,1)==" " || substr(t,length(base)+1,1)=="."))) \
       { if (!found) print line; found=1; next }
     { print }
     END { if (!found) print line }
   ' "$ROOT/etc/locale.gen" > "$tmp" && mv "$tmp" "$ROOT/etc/locale.gen"
   ```

   The resulting file must contain the target line **exactly once**, with no
   commented copy of it. (The Rust replaces *every* matching line with the
   target — `localization.rs:92-97` — so a same-base sibling would yield a
   duplicate target line; printing it once is the convergent form.)

   *b. `locale-gen` (in-chroot).* `chroot-phase.sh exec "$ROOT" -- 'locale-gen'`
   (`localization.rs:111-113`).
   *c. `eselect locale set`.* `localization.rs:44-46` removes the ` UTF-8`
   suffix for the eselect value, then `EselectHelper::set_value("locale", value)`
   (`eselect.rs:71-91`) **lists the options and sets by index** — the eselect
   locale option name differs from the `locale.gen` line:
   ```sh
   chroot-phase.sh exec "$ROOT" -- 'eselect locale list'
   chroot-phase.sh exec "$ROOT" -- 'eselect locale set <N>'
   ```
   where `<N>` is the index of the listing whose value equals the target locale
   with the ` UTF-8` suffix removed (e.g. `en_US.UTF-8` for
   `en_US.UTF-8 UTF-8`). If the value is absent from the listing → **command
   failure**: stop and escalate (the `locale-gen` step did not produce it).
   *d. `env-update`.* `chroot-phase.sh exec "$ROOT" -- 'env-update'`
   (`localization.rs:132-134`). It regenerates the `/etc/env.d`-derived profile
   environment and **persists** the eselect locale write. It must run
   **after** the eselect set (the `localization.rs` tests assert the
   `eselect set < env-update < locale -a` ordering). The Rust also omits
   `source /etc/profile` — every chroot command is a fresh `bash -c`, so
   nothing to re-source (`localization.rs:125-131`).

## 5. Verify

All post-checks are *verify-only* (warn + record — plan §3/§8); the command
failures above are the stop-and-escalate boundary.

- **Tree populated:** `ls -d "$ROOT/var/db/repos/gentoo"` succeeds
  (`portage.rs:37-42`).
- **Profile selected + matches the stage** (host-side read of the selection,
  `portage.rs:87-139` via `read_selected_profile`, `portage.rs:309-338`):
  - Read the selection: `readlink "$ROOT/etc/portage/make.profile"` when it is
    a symlink — take the text after the last `profiles/` in the target (a
    dangling relative target is fine; the *target string* names the profile);
    if it is a plain file instead (the legacy form), read its content.
  - Require **both**:
    - the selected profile **contains `systemd`** (`portage.rs:100-106`), and
    - its `default/linux/<arch>/<major.minor>` version **equals** the
      `major.minor` of `$PROFILE` (`portage.rs:108-136`; when neither side
      carries a version segment — only the `default/linux` hierarchy does —
      there is nothing to compare, `portage.rs:346-353`; a one-sided version is
      a mismatch and is named as such).
  - A missing `make.profile` → profile verification fails (record; S2's tree
    is incomplete).
- **Locale generated + selected + persisted:**
  - `chroot-phase.sh exec "$ROOT" -- 'locale -a'` lists the target locale.
    Match on the **base** locale case-insensitively (the encoding suffix
    varies: `.utf8` vs `.UTF-8`), `localization.rs:136-155` — e.g. an
    `en_US.utf8` line satisfies `en_US.UTF-8 UTF-8`.
  - `$ROOT/etc/locale.gen` contains the target line **exactly once** and no
    commented copy of it.
  - `env-update` ran after the eselect set (section 4 order).
- `$ROOT/etc/portage/profile` (the stage's stub directory) still exists —
  *verify it was not deleted* (an inspect-not-abort check).

A failed verify = **inspect, do not abort** (plan §3/§8): re-run the probe,
diff the rendered file, or re-run the sub-step before moving to S4.

## 6. Teardown + on-failure

**Teardown:** `scripts/chroot-phase.sh end "$ROOT"` — kills every tracked exec
process group (the persisted pidfile, `<root>/.chroot-phase.pids`), then LIFO
unmounts `/efi`, `run`, `sys`, `proc`, `dev` (`chroot.rs:192-211`,
`orchestrator.rs:750-752`). Run it at the end of the stage, and also on
interrupt (SIGINT/SIGTERM, plan §8).

**On-failure** (plan §8):
- A failed *command* — `begin` health gate, `emerge-webrsync`/`emerge --sync`,
  `eselect profile set`, `locale-gen`, `eselect locale set`, `env-update`,
  non-zero exit → **stop, report, escalate**. Do not run later S3 steps
  against a tree whose sync or profile failed.
- A failed *verify* (profile mismatch, locale not in `locale -a`) → **warn +
  record, inspect** before proceeding. The common cause is a config/stage
  mismatch (`$PROFILE` major.minor ≠ the stage's) or a locale name absent from
  `eselect locale list`; fix the config and re-run the verify probe.
- **Resume:** S0's `clean-mounts.sh` recovers stale mounts; `begin` re-runs
  the health gate (auto-syncs a missing tree); re-running the whole stage is
  safe — every sub-step is form B.
