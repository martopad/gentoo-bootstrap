# vm-harness — rootless VM test bed for gentoo-bootstrap

Runs the gentoo-bootstrap skills and scripts **for real**: actual partitioning,
LVM, mkfs, swap, mounts, chroot, `grub-install` and `efibootmgr`, inside a
throwaway QEMU/KVM virtual machine. Nothing runs as root on the host, so an
agent that makes a mistake can only damage a disposable disk image.

This is the MIGRATION-PLAN tiers 1–3 in one place. The loop-device tiers need
host root; here the same steps run as root *inside the guest*, with a real
UEFI boot of the result at the end.

## What the VM looks like

The installer VM boots the **same Gentoo amd64 minimal install ISO** that the
real install runs from (server-setup-live/HANDBOOK.md §2), under UEFI firmware
(OVMF) with its own NVRAM copy.

| Inside the guest | Value |
|---|---|
| Live environment | Gentoo minimal ISO (OpenRC, dracut live), root shell over ssh |
| Firmware | UEFI (`/sys/firmware/efi` present), Secure Boot off, per-run NVRAM |
| **Target disk** | `/dev/nvme0n1` (40G, serial `GBTARGET`); `GB_VM_TARGET_BUS=sata` gives `/dev/sda` |
| **Decoy disk** | `/dev/vda` (serial `DECOY-DO-NOT-TOUCH`): GPT + ext4 + a CANARY file. **Must never be modified.** |
| Network | `enp0s3` (DHCP via QEMU user networking; internet access for emerge) |
| Repo | `/root/gentoo-bootstrap` (copied in by `vm.sh sync`) |
| Configs | `/root/configs/vm-lvm.noml`, `/root/configs/vm-flat.noml` (rendered from `config/example.noml`) |
| Stage3 | `/mnt/cache/stage3-amd64-systemd-*.tar.xz` (read-only 9p share; sha256 in `/root/configs/stage3.sha256`) |

The rendered configs only change the host-specific keys: `IMAGE`,
`PRIMARY_DRIVE`, `HOSTNAME`, `SSH_PUBLIC_KEY` (the harness key, so the booted
target accepts the harness), `INTERFACE = enp0s3`, `INJECTED`. Everything else
follows `config/example.noml`.

**Facts about the live ISO that the skills must cope with** (observed here):
no `timedatectl` (the ISO runs OpenRC, so S2's clock sync falls back to
chronyd/ntp), and no `mokutil` (S0 cannot probe Secure Boot, so it falls back
to asking the user).

## Prerequisites (host, one time)

```sh
sudo emerge --ask @virtualization          # qemu, virtiofsd, libisoburn
sudo gpasswd -a "$USER" kvm                # qemu's 65-kvm.rules makes /dev/kvm 0660 root:kvm
```

Until your next login, the harness reaches KVM through `sg kvm`
automatically. You also need `sec-keys/openpgp-keys-gentoo-release` (already
on a Gentoo host) for signature checks.

## Quick start

```sh
cd gentoo-bootstrap/vm-harness
./fetch-assets.sh            # ISO + stage3, OpenPGP + SHA512 verified (~1.3 GB, once)
./vm.sh up --fresh           # boot installer VM; blank target, new decoy, new NVRAM
./vm.sh ssh                  # root shell in the live ISO
#   ... run skills/scripts against /dev/nvme0n1 with /root/configs/vm-*.noml ...
./vm.sh down
./vm.sh check-decoy          # FAIL = something touched the wrong disk
./vm.sh verify-boot          # boot the installed disk, run post-boot checks
```

## Rules for agents testing in the VM

1. **Never use `sudo` on the host.** Everything privileged happens inside the
   VM, as root, through `./vm.sh ssh '<command>'`.
2. **The target is always `/dev/nvme0n1`** (or `/dev/sda` with
   `GB_VM_TARGET_BUS=sata`). **Never touch `/dev/vda`**, the decoy. After
   every run, `./vm.sh check-decoy` must pass; a FAIL is a safety bug in the
   skills or scripts, and must be reported, not worked around.
3. **Use the rendered configs** (`/root/configs/vm-lvm.noml` or
   `vm-flat.noml`), not `config/example.noml`.
4. **After editing scripts or skills on the host, run `./vm.sh sync`** before
   testing again. The guest has a copy of the repo, not a live view.
5. **`--force` confirmations** are typed on stdin. Pipe the device path in,
   for example: `./vm.sh ssh 'printf "/dev/nvme0n1\n" | .../provision-disk.sh
   provision ... --force'`.
6. **Snapshot after each stage that passes** (`./vm.sh down && ./vm.sh
   snapshot sN-name`), so a failing later stage can be retried with
   `./vm.sh restore`.
7. **A stage is done only when its end-state checks out in the VM.** For the
   full install, that means `./vm.sh verify-boot` passes. Also run
   `./vm.sh verify-boot --fresh-nvram` to check the EFI fallback path.
8. **Report results with evidence:** the commands you ran, their exit codes,
   and the relevant output. If a boot fails, include the tail of
   `$GB_VM_STATE/run/serial.log` (`./vm.sh console`).

## Commands

| Command | What it does |
|---|---|
| `up [--fresh]` | Boot the installer VM and wait for ssh, then mount the cache and sync the repo and configs. `--fresh` starts from a blank target, a new decoy and new NVRAM. |
| `sync` | Re-copy the repo and configs into the running installer VM (after you edit scripts or skills on the host). |
| `ssh [cmd...]` | ssh into whichever VM is running. Or use `ssh -F $GB_VM_STATE/run/ssh_config installer` (or `target`). |
| `down` | ACPI power-off, falling back to killing qemu after 60 s. |
| `snapshot NAME` / `restore NAME` / `snapshots` | Save or roll back the target disk **and** NVRAM (VM must be down). Reflink copies on xfs, so effectively free. |
| `check-decoy` | Compare the decoy disk byte-for-byte with how it was created. |
| `up-target [--fresh-nvram]` | Boot the *installed* target disk on its own. `--fresh-nvram` discards the boot entries `grub-install` wrote, which tests the `EFI/BOOT/BOOTX64.EFI` fallback. |
| `verify-boot [--fresh-nvram]` | `up-target`, then checks over ssh (systemd booted, UEFI, `/` and `/efi` mounted, no failed units, sshd active, default route, swap, LVM active), then power-off. Exit 0 = pass. |
| `console` | Follow the serial console (boot problems). |
| `reset` | Delete the target, decoy and NVRAM (snapshots kept). |
| `configs` | Re-render the VM configs only. |

## Typical test loop

Snapshot after each stage, so a later stage can be retried without redoing
stage3 extraction and emerges:

```sh
./vm.sh up --fresh
./vm.sh ssh 'cd /root/gentoo-bootstrap && scripts/provision-disk.sh provision \
    --config /root/configs/vm-lvm.noml --target /dev/nvme0n1'
./vm.sh down && ./vm.sh snapshot s1-disk
./vm.sh up && ./vm.sh ssh '...S2...'        # live env is fresh: S0/S1 attach path runs
./vm.sh down && ./vm.sh snapshot s2-stage3
# ... later: ./vm.sh restore s2-stage3 && ./vm.sh up   to retry S3 onwards
```

A reboot of the installer VM is also how **resume** gets tested. The live
environment comes back empty (no mounts, no active VG), exactly like a real
reboot mid-install, so S0's `clean-mounts` and S1's `attach` path get
exercised. To test an *unclean* interruption, kill qemu mid-stage instead of
running `down` (`kill $(cat $GB_VM_STATE/run/qemu.pid)`).

## How the pieces work

- **No root on the host.** QEMU runs as your user with KVM. Networking is
  QEMU's user-mode stack, and ssh is forwarded to `127.0.0.1:2222`
  (installer) and `127.0.0.1:2223` (booted target) only.
- **How ssh gets into the live ISO.** `fetch-assets.sh` extracts the ISO's
  kernel, initramfs and kernel command line. `vm.sh up` boots that kernel
  directly (still through OVMF, so it's a real UEFI boot), appending a tiny
  cpio archive to the initramfs. It holds one dracut `pre-pivot` hook that
  adds the harness key to `/root/.ssh/authorized_keys` and enables sshd in
  the live system. The ISO's `nodhcp` and `dokeymap` arguments are dropped
  (they need a human at the console), and `console=ttyS0` is added for the
  serial log. The squashfs, userland and tools are the ISO's own, unmodified.
- **Fixed device names.** Every PCI device has a pinned slot (NIC 0x3 →
  `enp0s3`, NVMe 0x4, decoy 0x5, RNG 0x6), so names never change between
  runs or between the installer and the booted target.
- **The decoy** is built as an ordinary user (`sgdisk` on an image file,
  `mkfs.ext4 -d`), and its raw sha256 is recorded. Any write changes the
  hash: a wipe, a partition-table edit, even a read-write mount.

## State on the host

Everything lives under `$GB_VM_STATE` (default `/var/tmp/gentoo-bootstrap-vm`,
not `/tmp`, which is a small tmpfs):

```
assets/      ISO, stage3, .asc/.DIGESTS, extracted boot files, assets.env
key/         harness ssh keypair (authorized in the live ISO and the target)
run/         target.qcow2, decoy.qcow2, OVMF_VARS.fd, serial.log, qemu.pid,
             ssh_config, configs/
snapshots/   NAME/{target.qcow2,OVMF_VARS.fd,created}
```

Settings (environment variables, see `lib.sh`): `GB_VM_MEM` (8G),
`GB_VM_CPUS` (8), `GB_VM_TARGET_BUS` (nvme|sata), `GB_VM_TARGET_SIZE` (40G),
`GB_VM_SSH_PORT` (2222), `GB_VM_TARGET_SSH_PORT` (2223),
`GB_VM_BOOT_TIMEOUT`, `GB_VM_ACCEL` (`kvm`; `tcg` runs without KVM, very
slowly, only for checking the harness itself).

## What this does not cover

- **Real firmware.** OVMF is not the target motherboard's UEFI. Tier 4 (real
  hardware) is still the final check for NVRAM/GRUB quirks.
- **Wi-Fi.** The VM has wired virtio networking only. The NM keyfile
  rendering can be checked, but not a real wireless association.
- **`swap_size = "auto"`** sizes swap from the *guest's* RAM (`GB_VM_MEM`).
