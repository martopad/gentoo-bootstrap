# S8 — Final (gentoolkit / LVM boot activation / NetworkManager)

Stage `80-final`. **In-chroot** (the `emerge` + `systemctl` commands run
inside `$ROOT`; the unit-file and keyfile renders are host-side writes). The
**last** in-chroot stage. Runs the Portage maintenance (`gentoolkit` +
`eclean`), wires up LVM boot activation (the oneshot unit + lvmpolld +
monitor), and switches networking from `systemd-networkd` to
`NetworkManager` (+ `systemd-resolved`). Ports the Rust
`InstallationPhase::Finalization` phase (`orchestrator.rs:545-591`).

> **⚠ The S8 ordering constraint — hard, not stylistic.**
> Step 3 re-points in-chroot `/etc/resolv.conf` at
> `/run/systemd/resolve/stub-resolv.conf` — a stub that only exists once
> `systemd-resolved` is **running**, which first happens at the target's first
> boot. From that moment on, **any later in-chroot `exec` has no DNS**
> (every `emerge`, `curl`, `git` fails name resolution). Therefore:
> 1. **S8 is the last in-chroot stage** — after it, only post-install
>    host-side verification + reboot.
> 2. **The gentoolkit maintenance (step 1) must run FIRST inside S8** — it is
>    the stage's only network-dependent `emerge`.
>
> The Rust enforces the same shape: `Finalization` is the last
> in-chroot `InstallationPhase` (`orchestrator.rs:545-591`), and
> `portage_maintenance` is its first call.

Variables (from the config `FILE`): `$ROOT` = `ARGPY`, `$VG` =
`[LVM].volume_group` (LVM layout only), `$IFACE` = `NETWORK.INTERFACE`,
`$DHCP` = `NETWORK.DHCP` (static: `NETWORK.IP` / `GATEWAY` / `DNS`; wifi:
`NETWORK.SSID` / `PASSWORD`).

## 1. Preconditions

- S7 passed: GRUB installed, the boot initramfs in place, the ESP mounted.
- Running as root on the target (plan §0).
- Root mounted at `$ROOT` (S1).
- **Position:** S8 runs after every in-chroot stage that needs DNS (S3–S7).
  Nothing in-chroot runs after the `resolv.conf` re-point (see the callout
  above).

## 2. Idempotence form + probe

| Sub-step | Form | Probe |
|---|---|---|
| Portage maintenance (`gentoolkit` + `eclean-dist` + `eclean-pkg`) | **B — unconditional converge** | none — the `emerge` converges; `eclean` re-runs safely. **The ordering "FIRST" is a hard constraint, not a skip-gate** (the callout above). |
| `@bootstrap` registration | **C — guarded** | `scripts/bootstrap-set.sh`: an atom is appended to `$ROOT/etc/portage/sets/bootstrap`, and `@bootstrap` to `$ROOT/var/lib/portage/world_sets`, only when no trimmed line already equals it (plan §7 item 12). Runs **before** the emerge, every run. |
| LVM boot-activation unit file | **B — convergent write** (LVM only) | none — the oneshot unit is always (re)rendered via `render-config.sh lvm-unit` (written but **not** enabled; enabling is the chroot step, `system_config.rs:296-317`). |
| LVM unit + lvmpolld + monitor enables | **B — unconditional** (LVM only) | none — `systemctl enable` is idempotent. |
| `use_lvmpolld = 1` in `lvm.conf` | **C — guarded append** | append the global block only when no *uncommented* `use_lvmpolld` line exists (`system_config.rs:339-377`). |
| NM keyfile | **B — convergent write** | none — always (re)rendered via `render-config.sh nm`; mode 0600; wifi vs ethernet by the `wl*` prefix (`system_config.rs:412-535`). |
| service switches (`enable NM` / `disable networkd` / `enable resolved`) | **B — unconditional** | none — idempotent. |
| `resolv.conf` re-point | **B — convergent write** | none — the dangling-stub symlink is the intended end state (the callout above). |

There is **no form-A sub-step in S8** — no "skip if exists" probe on any of
these. The stage's only constraint is **ordering**, which is structural
(checked by the flow, not by a probe).

## 3. Setup

```sh
scripts/chroot-phase.sh begin "$ROOT" --config FILE
```

Ports the Rust run-phase preamble (`orchestrator.rs:600-746`). Note the
preamble copies the host's `/etc/resolv.conf` into the chroot
(`orchestrator.rs:614`) — so in-chroot DNS works for **this** stage's `emerge`
(step 1) and is broken by step 3.

## 4. Action

Ordering is the Rust's (`orchestrator.rs:545-591`): maintenance → LVM
boot-activation (LVM only) → NetworkManager. **The maintenance is first —
hard constraint** (the callout at the top).

1. **Portage maintenance (B: unconditional converge — FIRST).**
   ```sh
   scripts/bootstrap-set.sh "$ROOT" app-portage/gentoolkit
   chroot-phase.sh exec "$ROOT" -- 'emerge --oneshot --getbinpkg --verbose app-portage/gentoolkit'
   chroot-phase.sh exec "$ROOT" -- 'eclean-dist'
   chroot-phase.sh exec "$ROOT" -- 'eclean-pkg'
   ```
   (Portage maintenance, `portage.rs:287-297`: HANDBOOK.md §11 — install
   `gentoolkit`, then prune stale distfiles and binpkgs.) This is the stage's
   only network-dependent `emerge` — it **must** complete before step 3
   breaks in-chroot DNS.

2. **LVM boot activation (B: unconditional, 4 parts — LVM layout only; flat
   layout: skip, the Rust's `None` arm is a no-op,
   `orchestrator.rs:561-566`).** The target's boot path for LVM root is the
   udev applet (`69-dm-lvm.rules` → `lvm vgchange -aay`); the oneshot unit is
   the bounded fallback, lvmpolld/monitor the live state machine
   (`system_config.rs:278-289`).
   *a. Unit file (B: convergent, host-side — written, NOT enabled):*
   ```sh
   render-config.sh --config FILE "$ROOT" lvm-unit
   ```
   Renders `/etc/systemd/system/lvm-boot-activate-$VG.service` — oneshot,
   `RemainAfterExit=yes`, `TimeoutStartSec=90`,
   `ExecStart=/sbin/lvm vgchange -ay $VG`, `WantedBy=sysinit.target`
   (`system_config.rs:296-317`). The filename is **not** the Rust's
   `lvm-activate-$VG.service`: lvm2's udev rule `69-dm-lvm.rules` runs
   `systemd-run --unit lvm-activate-$VG …` for event autoactivation at boot,
   and a persistent fragment of that exact name makes the transient unit fail
   (`Unit … was already loaded or has a fragment file`). Renaming the
   fallback keeps both activation paths working without an exit-1 udev
   warning.
   *b. The three enables (B: unconditional, in-chroot):*
   ```sh
   chroot-phase.sh exec "$ROOT" -- "systemctl enable lvm-boot-activate-$VG.service"
   chroot-phase.sh exec "$ROOT" -- 'systemctl enable lvm2-lvmpolld.socket'
   chroot-phase.sh exec "$ROOT" -- 'systemctl enable lvm2-monitor'
   ```
   (`system_config.rs:319-334`.)
   *c. `use_lvmpolld = 1` (C: guarded append, host-side).* `lvm.conf` is a
   generated file — never hand-edit; the global block is appended only when
   no uncommented `use_lvmpolld` line exists (`system_config.rs:339-377`):
   ```sh
   lvm_conf="$ROOT/etc/lvm/lvm.conf"
   # ensure the parent dir exists before the append (system_config.rs:352-360)
   mkdir -p "$(dirname "$lvm_conf")"
   if ! grep -Eq '^[[:space:]]*use_lvmpolld[[:space:]]*=' "$lvm_conf"; then
     {
       printf '\nglobal {\n'
       printf '  use_lvmpolld = 1\n'
       printf '}\n'
     } >> "$lvm_conf"
   fi
   ```
   (On a re-run, part a re-renders the unit (same content), parts b–c are
   no-ops — the stage converges.)

3. **NetworkManager (B: convergent; 5 parts).** Port of
   `configure_network_manager`, `system_config.rs:412-535`.
   *a. Keyfile (B: convergent, host-side):*
   ```sh
   render-config.sh --config FILE "$ROOT" nm
   ```
   Renders `/etc/NetworkManager/system-connections/$IFACE-{ethernet,wifi}.ini`
   (wifi vs ethernet by the `wl*` prefix; **not** bound to the interface
   name), mode 0600 **before** any content is written (the PSK must never be
   world-readable — NM rejects 0o077 bits, `system_config.rs:418-439`).
   `NETWORK` is `DHCP = true` → `method=auto`; static →
   `addresses`/`gateway`/`dns` + `method=manual`; wifi with a password →
   `[wifi-security]` with the PSK (a `${VAR}` reference expands from the
   environment at render time; an unset variable is fatal).
   *b–e. Service switches (B: unconditional, in-chroot) + the `resolv.conf`
   re-point:*
   ```sh
   chroot-phase.sh exec "$ROOT" -- 'systemctl enable NetworkManager'
   chroot-phase.sh exec "$ROOT" -- 'systemctl disable systemd-networkd'
   chroot-phase.sh exec "$ROOT" -- 'systemctl enable systemd-resolved'
   rm -f "$ROOT/etc/resolv.conf"
   chroot-phase.sh exec "$ROOT" -- 'ln -sf /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf'
   ```
   (`system_config.rs:494-532`.) **After the `ln`, in-chroot DNS is broken by
   design** (the stub is dangling until first boot) — this is why S8 is last
   and why step 1 ran first (the callout at the top). No in-chroot command
   may run after this point.

## 5. Verify

Verify-only (warn + record — plan §3/§8); the command failures above are the
stop-and-escalate boundary. All checks are **host-side** (in-chroot DNS is
already broken).

- **gentoolkit:** a `var/db/pkg/app-portage/gentoolkit-*/` dir exists under
  `$ROOT`; `eclean-dist` / `eclean-pkg` exited 0 (ordering: both ran **after**
  the gentoolkit `emerge`).
- **`@bootstrap` complete:** `$ROOT/etc/portage/sets/bootstrap` lists the
  17 atoms of S5-S8 (3 kernel, 12 access, `sys-boot/grub`,
  `app-portage/gentoolkit`); `world_sets` has `@bootstrap`; no line of
  `$ROOT/var/lib/portage/world` names one of them. This is the system the
  owner hands over to their own sets (README, *After the install*).
- **LVM layout:** `$ROOT/etc/systemd/system/lvm-boot-activate-$VG.service` exists
  with `TimeoutStartSec=90` and the `vgchange -ay $VG` `ExecStart` (and the
  old-name `lvm-activate-$VG.service` fragment is absent — it would collide
  with lvm2's udev transient unit);
  `systemctl is-enabled` (offline, host-side read of the symlinks under
  `$ROOT/etc/systemd/system/`) reports the unit + `lvm2-lvmpolld.socket` +
  `lvm2-monitor` enabled; `$ROOT/etc/lvm/lvm.conf` has exactly one
  uncommented `use_lvmpolld` assignment. *Flat layout:* no unit, no
  lvmpolld enables — skip.
- **NM keyfile:** `$ROOT/etc/NetworkManager/system-connections/$IFACE-*.ini`
  exists, mode 0600, with the expected `[connection]` type
  (ethernet/wifi); a wifi file with a password carries `[wifi-security]`.
- **service switches:** `NetworkManager` and `systemd-resolved` enabled;
  `systemd-networkd` disabled (offline `is-enabled` reads).
- **resolv.conf:** `[ -L "$ROOT/etc/resolv.conf" ]` and
  `readlink "$ROOT/etc/resolv.conf"` =
  `/run/systemd/resolve/stub-resolv.conf` (dangling in the chroot — expected).

A failed verify = **inspect, do not abort** (plan §3/§8) — and re-run the
check **host-side**: from S8's `resolv.conf` re-point onward there is no
in-chroot DNS to work with.

## 6. Teardown + on-failure

**Teardown:** `scripts/chroot-phase.sh end "$ROOT"` — kills every tracked exec
process group (the persisted pidfile, `<root>/.chroot-phase.pids`), then LIFO
unmounts `/efi`, `run`, `sys`, `proc`, `dev` (`chroot.rs:192-211`,
`orchestrator.rs:750-752`). **Run `end` before any further host-side work** —
it is the last in-chroot action of the install, after which the flow goes to
post-install host-side verification + reboot.

**On-failure** (plan §8):
- A failed *command* — `bootstrap-set.sh`, the gentoolkit `emerge` or an `eclean`, a `systemctl`
  enable/disable, a `render-config.sh` render, a `begin` health gate →
  **stop, report, escalate**.
- **The DNS trap (the ordering constraint's failure mode):** if a later
  in-chroot `emerge`/`curl` fails with DNS errors, the cause is an out-of-order
  stage — something ran in-chroot *after* S8's `resolv.conf` re-point. Fix =
  restore the host DNS file into the chroot
  (`cp /etc/resolv.conf "$ROOT/etc/resolv.conf"`), run the missing work, then
  re-run S8 step 3. Do not "fix" it by re-pointing `resolv.conf` somewhere
  else — the stub is the intended first-boot state.
- **emerge context:** the gentoolkit `emerge` is the Rust's
  binary-first-then-retry-then-source sequence (`portage.rs:183-260`); a
  binary attempt failing twice is a normal fallback, a source-build failure
  is a stop.
- A failed *verify* (unit not enabled, keyfile not 0600, `lvm.conf` drifted)
  → **warn + record, inspect** host-side before post-install verification + reboot.
- **Resume:** S0's `clean-mounts.sh` recovers stale mounts; every sub-step is
  form B or a guarded append (C) — re-running the stage is safe, and the
  maintenance step converges. The only non-reversible-looking part (the
  `resolv.conf` re-point) is re-rendered by step 3.
