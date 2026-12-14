# RAM Manager — VPS Memory Manager

An interactive Bash script for small Ubuntu/Debian VPS servers that sets up
**ZRAM + disk swap** with the right order of use:

1. Real RAM fills up first.
2. **ZRAM** is used next (priority **100**) — compressed swap inside RAM, fast.
3. **Disk swap** is the last stage (priority **10**) — only when ZRAM is full.

Settings survive reboot: ZRAM is configured in `/etc/default/zramswap` with
`zramswap.service` enabled, disk swap is written to `/etc/fstab` with
`pri=10`, and kernel parameters are written to
`/etc/sysctl.d/99-vps-memory-manager.conf`.

## Install / run

```bash
curl -fsSL https://raw.githubusercontent.com/mhrdd47/Ram/main/Ram.sh | sudo bash
```

Or download and inspect first (recommended):

```bash
curl -fsSL -o Ram.sh https://raw.githubusercontent.com/mhrdd47/Ram/main/Ram.sh
less Ram.sh
sudo bash Ram.sh
```

> ⚠️ Test on a throwaway VPS first. This script changes swap, ZRAM and
> kernel memory parameters on a live system.

## Kernel parameters

| Parameter | Value | Why |
|---|---|---|
| `vm.swappiness` | `10` | Swap only when RAM is really full |
| `vm.vfs_cache_pressure` | `50` | Keep file cache longer, read disk less |
| `vm.overcommit_memory` | `1` | Always allow allocations (script warns about OOM risk) |
| `vm.watermark_scale_factor` | `125` | Kernel starts reclaiming memory earlier |

## Automatic defaults by RAM / CPU

The script detects RAM and CPU count and suggests values; press Enter to
accept, or type your own.

| RAM | 1 CPU | 2–4 CPU | Disk swap |
|---|---|---|---|
| 0.5 GB | ZRAM 512 MB, `lz4` | ZRAM 512 MB, `lz4` | 1.5 GB |
| 1 GB | ZRAM 1.5 GB, `lz4` | ZRAM 2 GB, `zstd` | 2 GB |
| 2 GB | ZRAM 3 GB, `lz4` | ZRAM 4 GB, `zstd` | 2 GB |
| 3 GB | ZRAM 4.5 GB, `lz4` | ZRAM 6 GB, `zstd` | 3 GB |
| 4 GB | ZRAM 6 GB, `lz4` | ZRAM 8 GB, `zstd` | 4 GB |

Outside this table: ZRAM is 150% of RAM with `lz4` on 1 CPU, or 200% of RAM
with `zstd` on 2+ CPUs; disk swap matches RAM size (capped sensibly).

More CPU means heavier compression and a larger ZRAM, because compressing
pages costs CPU. `lz4` is lighter for single-core VPS; `zstd` compresses
better when CPU is available.

## Menu

1. **Disk swap only**
2. **ZRAM only**
3. **ZRAM + disk swap** (recommended, the default)
4. **Disable** — turns off managed swap/ZRAM safely (checks OOM risk first,
   never runs a blind `swapoff -a`, does not write sysctl settings)
5. **Status** — RAM, ZRAM, swap areas and their priorities
6. **Uninstall / restore** — remove managed config, or restore the backup
   taken before changes
7. **Exit**

Every question explains what it does, shows the suggested default, and
pressing Enter keeps the default. All script text is in English.

## Safety features

- Root and Ubuntu/Debian checks, container/overlayfs detection, btrfs
  NOCOW swapfile handling
- Backup of `fstab`, sysctl and ZRAM config before changes, with restore
- Rollback if a step fails halfway — the previous config comes back
- OOM check before turning any swap off
- Exact `fstab` marker matching — other swap entries are never touched
- Idempotent: re-running with the same config does not rebuild everything
- Kernel compression-algorithm support check before applying ZRAM

## Dry run (no changes)

Preview what the script would suggest for a given VPS size, without
touching the system:

```bash
RAM_SH_DRY_RUN=1 RAM_SH_FAKE_RAM_MB=2048 RAM_SH_FAKE_CPUS=2 bash Ram.sh
```

## Requirements

- Ubuntu or Debian with systemd
- Root access (`sudo`)
- A real VPS/VM — swap does not work inside most containers

## Notes

- ZRAM at 200% of RAM uses significant CPU when completely full; that is
  why single-CPU defaults stay at 150%.
- With `overcommit_memory=1`, programs can be promised more RAM than
  exists; if RAM + ZRAM + disk swap all fill, the OOM killer will stop a
  process. The script warns about this before applying.
