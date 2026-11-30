# DiskWipe ISO

A bootable ISO that automatically erases **every** attached drive, all in parallel,
with no keypresses, and then powers the machine off. "Every attached drive" means:

- all **SATA** drives (HDDs and SSDs, internal or eSATA)
- all **NVMe** SSDs
- **any and all USB drives**: USB sticks, external hard disks and SSDs, USB card readers,
  and the DiskWipe boot stick itself unless you pull it out in time
- all **memory cards**: SD, microSD and MMC cards, in a built-in or USB card reader
- also SAS/SCSI drives and eMMC storage

It boots on:

- UEFI with **Secure Boot on** (no BIOS visit needed on most PCs)
- UEFI with Secure Boot off
- legacy BIOS

> **Danger:** booting this ISO destroys all data on every internal and external
> drive it can see: SATA, NVMe, every USB drive and every memory card, including the
> boot stick itself unless it is pulled out in time. Unplug anything you want to keep
> before you boot it. There is a 10-second on-screen warning; the only way to abort is
> to cut the power.

## What happens after boot

1. Drives are detected and listed; a 10-second warning counts down.
2. **Boot stick:** everything runs from RAM, so the screen immediately says
   *"You can remove the boot stick now"* together with a countdown
   *"If it is still connected in N s, it will be WIPED too"* (30 s by default).
   Pull it out to keep it. If it is still connected when the countdown ends, it is
   wiped like any other USB drive. The other drives do not wait for it.
3. All drives are erased in parallel (stages below), with a live progress screen.
4. The summary stays on screen for 60 seconds, then the machine powers off.

## Erase strategy

**Stage 1: first wipe, as fast as possible (seconds).**

- a hardware **crypto erase** if the drive has one (NVMe Sanitize/Format crypto,
  ATA Sanitize crypto scramble, SCSI Sanitize crypto); otherwise
- **zap**: zero the first 32 MiB, the first 8 MiB of every partition and the last 32 MiB
  (partition tables, filesystem superblocks, LUKS/BitLocker headers), then TRIM the whole
  drive if it supports it.

The header shows when the first wipe is done on all drives.

**Stage 2: purge, with the most thorough method that fits the media.**

| Media | Stage 2 |
|---|---|
| NVMe | Sanitize block erase, else Format (user data erase), else one zero pass + verify |
| SATA SSD | ATA Sanitize block erase, else Enhanced Security Erase, else Security Erase, else one zero pass + verify |
| SAS SSD | SCSI Sanitize block erase, else one zero pass + verify |
| SD / MMC | secure discard, else one zero pass + verify |
| USB flash, other flash | one zero pass + verify (USB sticks and card readers are recognised by their removable-media flag; other USB drives by the rotation rate they report, and are treated as HDDs if they report nothing) |
| HDD (SATA) | Enhanced/normal Security Erase (also reaches remapped sectors), else one random pass; then **one zero pass + verify** |
| HDD (SAS, USB) | SCSI Sanitize overwrite (SAS), else one random pass; then **one zero pass + verify** |

**Why not more passes?** NIST SP 800-88 treats a single overwrite as enough for modern
hard disks; multi-pass schemes (DoD 7-pass, Gutmann 35-pass) date from 1990s recording
technology. HDDs get two passes anyway (firmware erase or random, then zeros) as a
safety margin, and the final zero pass is read back for verification. Flash gets no
extra passes: the controller decides where writes land, so more passes add wear,
not security. The firmware block erase is what reaches all of the flash.

Verification reads back 128 random 1 MiB blocks (first and last included); all must be zero.

Frozen SATA drives: if a drive needs ATA Security Erase but the BIOS froze it,
the machine suspends for 5 seconds after stage 1 and wakes itself (RTC) to unfreeze it.
Only in that case do the drives wait for each other between stage 1 and stage 2.
ATA Security Erase temporarily sets the user password `DiskWipe`; if a drive is ever
left locked, unlock it with `hdparm --user-master u --security-disable DiskWipe /dev/sdX`.

Never wiped: optical drives, read-only media (SD write-protect switch), eMMC boot/RPMB partitions.

## Secure Boot

The UEFI boot chain is the one Debian uses on its own install media:

    firmware -> shim (signed by Microsoft) -> GRUB (signed by Debian) -> kernel (signed by Debian)

The kernel modules in the initramfs are Debian's signed modules. The initramfs itself is
not checked on this chain, so the wipe tools need no signature. With Secure Boot on,
the kernel runs in lockdown mode; the screen header shows `Secure Boot: on`.

Machines whose firmware does not trust the "Microsoft 3rd Party UEFI CA" (some business
laptops / "Secured-core" PCs ship with it disabled) will refuse to boot it until that
option is enabled once.

Microsoft revokes old shim versions over time (via dbx updates), so rebuild with a fresh
`./fetch-debian.sh` every few months.

## Download

A ready-built `diskwipe.iso` (with its SHA256 checksum) is attached to each
[release](https://github.com/cisrobm/diskwipe-iso/releases). Check it before use:

    sha256sum -c diskwipe.iso.sha256

## Build

```bash
./fetch-debian.sh   # download + verify Debian 13 shim, GRUB, kernel, OVMF (re-run to update)
./build.sh          # -> out/diskwipe.iso
sudo dd if=out/diskwipe.iso of=/dev/sdX bs=4M conv=fsync   # write to a USB stick
```

`fetch-debian.sh` checks the signed Debian archive index (gpgv) and the SHA256 of every
package. It uses `/usr/share/keyrings/debian-archive-keyring.gpg` (Arch package
`debian-archive-keyring`); without it, it falls back to Debian's archive keys downloaded
from ftp-master.debian.org over HTTPS.

The wipe tools themselves (busybox, nvme-cli, hdparm, sg3_utils, util-linux, kmod)
are taken from the build machine.

Kernel command-line options (edit `src/grub.cfg`, rebuild):

| Option | Default | Meaning |
|---|---|---|
| `diskwipe.countdown=N` | 10 | seconds of warning before erasing starts |
| `diskwipe.bootgrace=N` | 30 | seconds to remove the boot stick before it is wiped too |
| `diskwipe.poweroff=N` | 60 | seconds the summary is shown before power-off (`-1` = never power off) |
| `diskwipe.unfreeze=0/1` | 1 | suspend/resume to unfreeze ATA security |
| `diskwipe.verify=0/1` | 1 | spot-check after zero overwrite |
| `diskwipe.dryrun=1` | 0 | detect and display only, write nothing (testing) |
| `diskwipe.debug=1` | 0 | dump per-drive logs to the kernel log at the end |

## Testing

`./test.sh direct|bios|uefi|secureboot` boots the ISO in QEMU against throw-away **image
files** (NVMe, SATA with a partition table, USB, SD card, plus the ISO itself as a USB boot
stick) and checks that every image is zeroed and the VM powers itself off.

- default: the boot stick stays connected and must be wiped
- `REMOVE_BOOT=1`: the boot stick is unplugged during the countdown and must stay untouched
- `secureboot` uses Debian's OVMF with Microsoft keys enrolled and Secure Boot enforced
- `ISO=other.iso ./test.sh secureboot`: e.g. to check that an unsigned image is refused

Requires `qemu-system-x86`, `edk2-ovmf`, `socat`.

## Tested on real hardware

| Date | Machine | Drives | Result |
|---|---|---|---|
| 2026-11 | older laptop | 1 SATA SSD, 2 USB drives | all drives wiped, powered off by itself |

Which erase method ran on each drive was not recorded, so the hardware erase paths below
still count as untested. When you test, note the history line under each drive on the
final screen (e.g. `+ ATA Sanitize block erase`) and add a row here.

## Limitations

- The hardware erase paths (NVMe/ATA/SCSI Sanitize, ATA Security Erase, NVMe crypto
  Format, the suspend unfreeze) cannot be exercised in QEMU; they follow the specs and
  tool docs but are untested on real hardware. Every path falls back to a verified zero
  overwrite. Test on a spare drive of each type before relying on it.
- After a hardware crypto/block erase on flash, the contents are not read back (they may
  legitimately be random rather than zeros); success is the drive's own completion status.
- Hidden areas (ATA HPA/DCO) are not removed before an overwrite.
- Drives behind hardware RAID controllers are wiped only as the logical volumes the
  controller exposes.
- NVMe drives with several namespaces skip Sanitize (it is controller-wide) and use Format or overwrite.
- Overwriting flash (USB sticks, SD cards) cannot reach spare/remapped blocks. For
  highly sensitive data on such media, physical destruction is the safe option.
- Drives plugged in after the drive scan are not wiped.

## License

This project's own files are under the [MIT license](LICENSE). The ISO image also contains
third-party software (Linux kernel, GRUB, shim, busybox, bash and others) under their own
licenses, mostly GPL; see [THIRD_PARTY.md](THIRD_PARTY.md).
