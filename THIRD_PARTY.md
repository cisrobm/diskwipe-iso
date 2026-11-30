# Third-party software in the DiskWipe ISO

The MIT license in [LICENSE](LICENSE) covers only this project's own files (the build,
fetch and test scripts and everything in `src/`). The ISO image built from them also
contains the following software, unmodified, each under its own license.

## From Debian 13 (trixie), signed for Secure Boot

Fetched and verified by `fetch-debian.sh`. Sources: `apt source <package>` on Debian, or
https://snapshot.debian.org/ for the exact versions.

| Package | Version | License |
|---|---|---|
| linux-image-6.12.118+deb13-amd64 (kernel and modules) | 6.12.118-1 | GPL-2.0-only |
| shim-signed (shim, signed by Microsoft) | 1.51~1+deb13u1+16.1-2~deb13u1 | BSD-2-Clause |
| shim-helpers-amd64-signed (MokManager) | 1+16.1+2~deb13u1 | BSD-2-Clause |
| grub-efi-amd64-signed (UEFI GRUB) | 1+2.12+9+deb13u4 | GPL-3.0-or-later |

## From the build machine (Arch Linux packages)

Copied into the initramfs, and the BIOS boot loader, by `build.sh`. The versions are
those of the build that produced the released ISO. Sources:
https://gitlab.archlinux.org/archlinux/packaging/packages/ (build recipes, which name
the upstream source archives) and the upstream projects.

| Package | Version | License |
|---|---|---|
| busybox | 1.36.1-4 | GPL-2.0-only |
| bash | 5.3.20-1 | GPL-3.0-or-later |
| coreutils (`dd`) | 9.12-2 | GPL-3.0-or-later |
| util-linux (`blkid`, `blkdiscard`, `blockdev`, `rtcwake`, libblkid) | 2.42.4-1 | GPL-2.0-or-later, LGPL-2.1-or-later, BSD |
| kmod | 34.2-1 | GPL-2.0-or-later, LGPL-2.1-or-later |
| nvme-cli (with libnvme) | 3.1-1 | GPL-2.0-or-later |
| hdparm | 9.65-3 | BSD-style |
| sg3_utils | 1.49-1 | GPL-2.0-or-later and BSD-2-Clause |
| grub (i386-pc, BIOS boot) | 2.16-1 | GPL-3.0-or-later |
| glibc | 2.44 | LGPL-2.1-or-later, GPL-2.0-or-later |
| libgcc | 16.2.1 | GPL-3.0-or-later with GCC Runtime Library Exception 3.1 |
| readline | 8.3.6-1 | GPL-3.0-or-later |
| ncurses | 6.6-2 | MIT (X11) |
| openssl (libcrypto) | 3.6.5-1 | Apache-2.0 |
| keyutils (libkeyutils) | 1.6.3-4 | LGPL-2.1-or-later |
| json-c | 0.19-1 | MIT |
| brotli | 1.2.0-1 | MIT |
| xz (liblzma) | 5.8.4-1 | 0BSD |
| zlib | 1.3.2-4 | Zlib |
| zstd | 1.5.7-3 | BSD-3-Clause |

The full license texts are included with each upstream project's source.
