# S2 — Stage3 fetch

Stage `20-stage3`. **Host-side** (no chroot). Fetches, sha256-verifies and
extracts the pinned stage3 tarball into the mounted root.

Variables: `$ROOT` = config `ARGPY`; `IMAGE` = config `IMAGE` (the pinned
stage3 tarball — local path or http(s) URL); `CHECKSUM` = the expected sha256
of that image (bare hex digest, or a full `sha256sum` line — only the hash
field is used; supplied by the operator, see note below).

## 1. Preconditions

- S1 passed: **root mounted at `$ROOT`** (and ESP at `$ROOT/efi`).
- Running as root (the script checks `id -u`).
- `IMAGE` points at a real, reachable stage3 tarball; `CHECKSUM` is its
  expected sha256.

> **Note on `CHECKSUM`:** `config/example.noml` carries both `IMAGE` and
> `CHECKSUM` (pinned together), and the script's contract is
> `stage3-fetch.sh ROOT IMAGE CHECKSUM`. `CHECKSUM` defaults to the config's
> value; an operator-supplied sha256 overrides it. A pinned build — do
> **not** adopt the "latest autobuild".

## 2. Idempotence form + probe

| Sub-step | Form | Probe |
|---|---|---|
| stage3 fetch + extract | **A — marker-gate** | `[ -f "$ROOT/etc/portage/make.conf" ]` (the stage's own make.conf is the "S2 done" marker) |
| clock sync | warn-only (not A/B/C) | none — a failed sync is a warning, never an abort |

## 3. Setup

N/A — host-side stage, no chroot.

## 4. Action

1. **Stage3 fetch + extract (A: marker-gate).**
   - Probe: `[ -f "$ROOT/etc/portage/make.conf" ]` → if present, **skip**: the
     tree is already extracted, and re-extracting would clobber the in-chroot
     state built up by later stages.
   - If absent:
     ```sh
     stage3-fetch.sh "$ROOT" "$IMAGE" "$CHECKSUM"
     ```
     The script repeats the marker gate internally, then fetches
     (`wget` for http(s) URLs, `cp` for local paths) with sha256
     verification, up to **3 attempts** (a failed attempt deletes the
     partial download and retries), and extracts:
     `tar -xpvf <archive> --xattrs-include='*.*' --numeric-owner -C "$ROOT"`.
2. **Clock sync (warn-only — not A/B/C).** Correct time matters for package
   timestamps, TLS and log ordering. Try, in order:
   - `timedatectl` (systemd host): check `timedatectl status`; if NTP is not
     active → `timedatectl set-ntp true`.
   - `chronyd`: one-shot `chronyd -Q` (or enable the chronyd service).
   - `sntp` / `ntpdate`: one-shot against a configured NTP server.
   **Warn-only:** if no method succeeds, record a warning and **continue** —
   do **not** abort the run on a clock-sync failure.

## 5. Verify

- **Stage3 tree extracted:** the marker `[ -f "$ROOT/etc/portage/make.conf" ]`
  is present, plus a spot-check (`ls "$ROOT/usr" "$ROOT/etc" "$ROOT/var"`).
- **Clock synced (warn-only):** `timedatectl status` reports active/synced, or
  a one-shot fallback succeeded. A failure here is a **warning** — record it
  and proceed.

A failed verify = **inspect, do not abort** (plan §3/§8).

## 6. Teardown + on-failure

**Teardown:** N/A — host-side stage, no chroot to tear down.
**On-failure** (plan §8): a failed *command* — `stage3-fetch.sh` exiting
non-zero after 3 attempts → stop, report, escalate; do **not** proceed to S3
with a missing or incomplete tree (a partial extraction is worse than none —
clear `$ROOT`'s contents only after user confirmation, then re-run). A
failed *verify* → inspect.
