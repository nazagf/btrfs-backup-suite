# btrfs-backup-suite

**Incremental Btrfs backup (`btrfs send | btrfs receive`) and bare-metal disaster recovery toolkit for Linux — with optional LUKS2 encryption, EFI backup, subvolume auto-reconstruction, and zero-risk loopback testing.**

[![CI](https://github.com/nazagf/btrfs-backup-suite/actions/workflows/ci.yml/badge.svg)](https://github.com/nazagf/btrfs-backup-suite/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Shell: Bash 5+](https://img.shields.io/badge/Shell-Bash%205%2B-green.svg)](https://www.gnu.org/software/bash/)
[![Filesystem: Btrfs](https://img.shields.io/badge/Filesystem-Btrfs-orange.svg)](https://btrfs.readthedocs.io/)

---

## Overview

`btrfs-backup-suite` consists of two **self-contained Bash scripts** sharing one clean configuration file (`config.conf`):

1. **`btrfs-backup.sh`** — Takes read-only local anchor snapshots of any configured Btrfs subvolumes, automatically finds the latest common read-only parent snapshot on your external Btrfs drive, streams compressed **incremental deltas** (`btrfs send --compressed-data -p ... | pv | btrfs receive ...`), rotates local anchor snapshots, enforces external retention, optionally backs up your EFI System Partition via `rsync`, and inspects exclusive space held by local snapshots.
2. **`btrfs-restore.sh`** — Recovers a system from scratch (*bare-metal*) inside any Linux Live ISO. Relocates itself into RAM (`/tmp`), locks the external backup drive **strictly read-only (`-o ro`)**, recreates your Btrfs filesystem (plain or inside **LUKS2**) with exact UUID preservation, reconstructs subvolumes automatically from `/etc/fstab` (or explicit config), recreates `~/.cache` as an excluded nested subvolume and optional Btrfs swapfiles (`resume_offset`), restores EFI, and updates/rebuilds your bootloader (**UKI + `sbctl`**, **systemd-boot**, **GRUB2**, or manual).

---

## Key Features

### Backup (`btrfs-backup.sh`)
- **Automatic Incremental vs. Full Detection** — Verifies that candidate parent snapshots on both local and external drives are valid read-only Btrfs subvolumes (`inode 256` + `ro=true`) before passing `-p`. Falls back cleanly to a full transfer when no common parent exists.
- **Compressed Extent Streaming** — Automatically uses `btrfs send --compressed-data` when supported by your kernel/`btrfs-progs` and optionally remounts the external drive with `compress=zstd:3`.
- **Multi-Machine External Drive Support** — Set `BACKUP_SUBDIR="my-laptop"` to back up multiple Linux machines onto the same external Btrfs disk without snapshot collisions.
- **Atomic Failure & Interrupt Recovery** — Traps `INT`/`TERM` (`Ctrl+C`) and transfer failures to remove incomplete snapshots on both disks while keeping the previous parent snapshot intact.
- **TTY Corruption Guard** — Uses single-shot root elevation (`exec sudo`) plus saved `termios` (`stty -g`) restoration to prevent the classic `sudo` (`Defaults use_pty`) + `pv` staircase terminal corruption bug.
- **Built-in Subvolume Hooks**:
  - `home` — Optionally empties user Trash and converts `~/.cache` into a nested Btrfs subvolume (`inode 256`) so Btrfs snapshots exclude browser/app caches automatically.
  - `libvirt` — Snapshots VM XML definitions (`/etc/libvirt/qemu/*.xml`), UEFI NVRAM, and `swtpm` state into `.aux_metadata` before sending the VM images subvolume.
- **Local Space Inspector (`--free-space`)** — Uses `btrfs filesystem du -s` to display the exact `Exclusive` space pinned by local anchor snapshots and optionally delete them.
- **Cron & Systemd Timer Ready** — Supports `--dry-run`, `--yes` (non-interactive), `--config`, `--dest`, and repeatable `--target`.

### Bare-Metal Restore (`btrfs-restore.sh`)
- **Self-Relocation to RAM** — Copies itself (and its active config) into `/tmp/btrfs-restore-ram/` inside Live ISOs so `/mnt` and external mountpoints are never locked.
- **Strict Read-Only Backup Protection** — Mounts/remounts the external backup drive `-o ro` and verifies `parent_disk(backup) != parent_disk(target)` before touching any partition.
- **Plain Btrfs or LUKS2** — Restore directly onto an unencrypted partition or inside a fresh/reused LUKS2 container (with optional SSD/NVMe `--allow-discards --perf-no_read_workqueue --perf-no_write_workqueue --persistent`).
- **Distro-Agnostic Subvolume Reconstruction** — Supports `@`/`@home` (Arch, Ubuntu, openSUSE), `root`/`home` (Fedora), or custom layouts. In `EXTRA_SUBVOLUMES=("auto")` mode, parses `/etc/fstab` from the restored snapshot to recreate auxiliary subvolumes (`@log`, `@tmp`, `@snapshots`, `@docker`, `@swap`, etc.) with proper permissions (`1777`, `0750`, `0710`) and `+C` (NoCOW) attributes.
- **Modular Bootloader Regeneration** — Works with `arch-chroot` or a built-in POSIX bind-mount chroot helper; supports **UKI (`mkinitcpio` + optional `sbctl` Secure Boot signing)**, **systemd-boot**, **GRUB/GRUB2**, or **manual** inspection.
- **LUKS2 Header Rescue (`--restore-header`)** — Restores a backed-up LUKS2 header (`cryptsetup luksHeaderRestore`) directly from the external backup drive.
- **Zero-Risk Loopback Simulation (`--test-loop`)** — Creates disposable loopback disk images in `/var/tmp`, runs a full read-only `btrfs send | btrfs receive` bare-metal restore, verifies SHA-256 hashes, UUIDs, permissions, `~/.cache` exclusion, swapfile `resume_offset`, and boot config rewriters, then cleans up automatically.

---

## Requirements

- **Linux kernel + `btrfs-progs`** (Btrfs on both source and external backup drive)
- **Bash 5+**, `util-linux` (`findmnt`, `lsblk`, `blkid`, `losetup`), `coreutils`
- **Optional (recommended)**:
  - `pv` — live transfer progress bar and throughput stats
  - `rsync` — EFI System Partition backup & restore
  - `cryptsetup` — LUKS2 encrypted restore / header rescue
  - `sbctl`, `efibootmgr` — Secure Boot UKI signing and UEFI NVRAM checks

---

## Quick Start

### 1. Clone and Configure

```bash
git clone https://github.com/nazagf/btrfs-backup-suite.git
cd btrfs-backup-suite
chmod +x btrfs-backup.sh btrfs-restore.sh tests/smoke-test.sh

# Copy the template (or pick a preset from examples/)
cp config.conf.example config.conf
```

Edit `config.conf` to match your subvolumes and preferences (see [`examples/`](examples/) for Arch Linux, Fedora, and minimal `@`/`@home` presets).

### 2. Run Your First Backup

Connect and mount your external Btrfs drive, then run:

```bash
# Preview what will be backed up (no changes made)
./btrfs-backup.sh --dry-run --all

# Launch interactive menu
./btrfs-backup.sh

# Or run directly via CLI
./btrfs-backup.sh --all
```

Other common commands:

```bash
./btrfs-backup.sh --target root --target home   # Back up specific targets
./btrfs-backup.sh --efi                         # Sync EFI System Partition only
./btrfs-backup.sh --list                        # Show local anchors & external snapshots
./btrfs-backup.sh --free-space                  # Inspect/reclaim local Exclusive space
./btrfs-backup.sh --dest /mnt/backup --yes --all # Non-interactive (cron / systemd timer)
```

### 3. Stage the Restore Script on Your External Drive

Keep a standalone copy of `btrfs-restore.sh` (plus your active `config.conf`) right on your external backup drive so it is always ready in an emergency:

```bash
./btrfs-restore.sh --stage
```

### 4. Verify Without Touching Real Disks

Run the built-in end-to-end loopback test (creates and removes temporary images in `/var/tmp`):

```bash
# Non-root syntax, config, unit & privacy checks
./tests/smoke-test.sh

# Full kernel-level Btrfs send/receive + restore simulation (safe, /var/tmp only)
sudo ./btrfs-restore.sh --test-loop
```

---

## Bare-Metal Disaster Recovery Workflow

If your internal drive fails or your system becomes unbootable:

1. Boot any **Linux Live USB** (Arch ISO, Fedora Live, Ubuntu Live, SystemRescue, etc.).
2. Plug in your external Btrfs backup drive and inspect available disks (`lsblk -f`).
3. Mount the external drive **read-only** and launch the staged restore assistant:
   ```bash
   mkdir -p /mnt_hdd
   mount -o ro /dev/sdX1 /mnt_hdd
   bash /mnt_hdd/btrfs-restore.sh --live-restore
   ```
4. Follow the interactive prompts:
   - The script automatically relocates itself to RAM (`/tmp/btrfs-restore-ram/`) and guarantees the backup drive stays mounted `ro`.
   - Select the target root partition (and optional ESP), choose snapshots, and pick **Plain Btrfs** or **LUKS2**.
   - Review the summary and type `RESTORE` to confirm.
5. Once complete, unplug the external backup drive and `reboot`.

> **Tip:** To check available snapshots and target disks without modifying anything, run `--status`. To restore only a corrupted LUKS2 header from a backup file, run `--restore-header`.

---

## How Incremental Rotation Works

```
Local Drive (e.g., /.snapshots)               External Btrfs Drive
────────────────────────────────              ────────────────────────────────────
1. Create RO snapshot:  root_2026-05-10  ──▶  btrfs send -p root_2026-05-01 | receive
2. Confirm transfer OK                        Keeps latest N snapshots (default: 5):
3. Delete old anchor:   root_2026-05-01         root_2026-04-01 (pruned if > N)
   Keep ONLY new anchor: root_2026-05-10        root_2026-04-15
                                                root_2026-05-01
                                                root_2026-05-10
```

- Keeping **exactly one** read-only anchor snapshot per target on your primary drive minimizes local disk usage while guaranteeing fast incremental transfers on the next run.
- Because Btrfs snapshots are non-recursive, converting `~/.cache` into a nested Btrfs subvolume (`--prep-home`) automatically prevents gigabytes of volatile cache files from ever entering `/home` snapshots.

---

## Configuration Reference

All options are documented inline in [`config.conf.example`](config.conf.example). Configuration files are discovered in this order:

1. `--config <path>` CLI option
2. `$BTRFS_BACKUP_CONFIG` environment variable
3. `./config.conf` (or `./btrfs-restore.conf` for staged rescue copies)
4. `/etc/btrfs-backup-suite.conf`
5. Built-in defaults

Example presets are included in [`examples/`](examples/):
- [`examples/arch-flat-uki-luks.conf`](examples/arch-flat-uki-luks.conf) — Arch Linux flat layout (`@`, `@home`, `@libvirt`, `@log`, `@pkg`, `@tmp`, `@docker`, `@flatpak`, `@snapshots`, `@swap`), UKI + `sbctl`, LUKS2.
- [`examples/fedora-standard.conf`](examples/fedora-standard.conf) — Fedora Workstation (`root`, `home`), GRUB2, zram (no swapfile).
- [`examples/simple-home-root.conf`](examples/simple-home-root.conf) — Minimal `@` and `@home` setup with automatic bootloader detection.

---

## License

Released under the [MIT License](LICENSE).
