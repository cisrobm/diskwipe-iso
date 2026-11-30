#!/bin/bash
# Build out/diskwipe.iso: hybrid ISO that boots on
#   - UEFI with Secure Boot ON : shim (Microsoft-signed) -> GRUB (Debian-signed) -> kernel (Debian-signed)
#   - UEFI with Secure Boot off: same chain
#   - legacy BIOS              : GRUB from this machine -> same Debian kernel
# The initramfs (busybox + wipe tools + Debian's signed kernel modules) is not covered by
# Secure Boot verification on this chain, so it needs no signature.
#
# Run ./fetch-debian.sh first (downloads + verifies the Debian packages).
# No root needed. Requires: busybox nvme-cli hdparm sg3_utils grub libisoburn mtools zstd cpio
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
DEB=$HERE/debian
OUT=$HERE/out
[ -r "$DEB/KVER" ] || { echo "run ./fetch-debian.sh first"; exit 1; }
KVER=$(cat "$DEB/KVER")
KROOT=$(readlink -f "$DEB/kernel")
MODSRC=$KROOT/usr/lib/modules/$KVER
VMLINUZ=$KROOT/boot/vmlinuz-$KVER
SHIM=$DEB/extract/shim-signed/usr/lib/shim/shimx64.efi.signed
MOKMGR=$DEB/extract/shim-helpers-amd64-signed/usr/lib/shim/mmx64.efi.signed
GRUBEFI=$DEB/extract/grub-efi-amd64-signed/usr/lib/grub/x86_64-efi-signed/gcdx64.efi.signed
for f in "$VMLINUZ" "$SHIM" "$MOKMGR" "$GRUBEFI"; do [ -r "$f" ] || { echo "missing $f"; exit 1; }; done

WORK=$(mktemp -d "${TMPDIR:-/tmp}/diskwipe-build.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
ROOT=$WORK/root
ISO=$WORK/iso

echo ">> Debian kernel $KVER"
mkdir -p "$ROOT"/{usr/bin,usr/lib,proc,sys,dev,run,tmp,etc} "$ISO/boot/grub/i386-pc" "$ISO/.disk" "$OUT"
ln -s usr/bin "$ROOT/bin"; ln -s usr/bin "$ROOT/sbin"
ln -s usr/lib "$ROOT/lib"; ln -s usr/lib "$ROOT/lib64"
ln -s bin "$ROOT/usr/sbin"; ln -s lib "$ROOT/usr/lib64"

copy_lib() {
    local l=$1
    [ -e "$ROOT/usr/lib/${l##*/}" ] || cp -L "$l" "$ROOT/usr/lib/"
}
copy_bin() {
    local b p
    for b in "$@"; do
        p=$(command -v "$b") || { echo "missing tool: $b"; exit 1; }
        install -m755 "$p" "$ROOT/usr/bin/$b"
        ldd "$p" 2>/dev/null | grep -o '/[^ ]*' | while read -r l; do copy_lib "$l"; done
    done
}

echo ">> tools"
copy_bin bash dd blkid blkdiscard blockdev rtcwake kmod nvme hdparm sg_sanitize sg_vpd
# kmod loads its decompression libraries with dlopen(), which ldd does not show
for l in /usr/lib/libzstd.so.1 /usr/lib/liblzma.so.5 /usr/lib/libz.so.1; do
    [ -e "$l" ] && copy_lib "$l"
done
for a in modprobe insmod rmmod lsmod depmod modinfo; do ln -sf kmod "$ROOT/usr/bin/$a"; done
install -m755 "$(command -v busybox)" "$ROOT/usr/bin/busybox"
for a in $(busybox --list); do
    [ -e "$ROOT/usr/bin/$a" ] || ln -s busybox "$ROOT/usr/bin/$a"
done

echo ">> kernel modules"
# dependency data for the full Debian module tree (the .deb does not ship modules.dep)
[ -e "$KROOT/lib" ] || ln -s usr/lib "$KROOT/lib"
[ -s "$MODSRC/modules.dep" ] || depmod -b "$KROOT" "$KVER"
MD=$ROOT/usr/lib/modules/$KVER
mkdir -p "$MD/kernel"
for d in drivers/nvme drivers/ata drivers/scsi drivers/message/fusion \
         drivers/usb/storage drivers/usb/host drivers/usb/core drivers/usb/common \
         drivers/mmc drivers/memstick drivers/misc/cardreader drivers/thunderbolt \
         drivers/pci/controller drivers/block/virtio_blk.ko.xz; do
    [ -e "$MODSRC/kernel/$d" ] || continue
    mkdir -p "$MD/kernel/$(dirname "$d")"
    cp -a "$MODSRC/kernel/$d" "$MD/kernel/$d"
done
find "$MD" -name '*.ko*' | sed 's#.*/##; s/\.ko.*//' | sort -u \
  | xargs -n1 modprobe -d "$KROOT" -S "$KVER" --show-depends 2>/dev/null \
  | awk '$1=="insmod"{print $2}' | sort -u | while read -r f; do
        rel=${f#*/modules/"$KVER"/}     # path inside the module tree (via lib or usr/lib)
        [ -e "$MD/$rel" ] || { mkdir -p "$MD/$(dirname "$rel")"; cp "$f" "$MD/$rel"; }
    done
cp "$MODSRC"/modules.{order,builtin,builtin.modinfo} "$MD/" 2>/dev/null || true
depmod -b "$ROOT" "$KVER"
echo "   $(find "$MD" -name '*.ko*' | wc -l) modules"

echo ">> init"
install -m755 "$HERE/src/init" "$ROOT/init"
install -m755 "$HERE/src/diskwipe.sh" "$ROOT/usr/bin/diskwipe"

echo ">> initramfs"
(cd "$ROOT" && find . -print0 | cpio --null -o -H newc --owner=0:0 --quiet) \
    | zstd -q -19 -T0 > "$ISO/boot/initramfs.img"
cp "$VMLINUZ" "$ISO/boot/vmlinuz"
cp "$HERE/src/grub.cfg" "$ISO/boot/grub/grub.cfg"
echo "DiskWipe" > "$ISO/.disk/info"          # Debian's signed GRUB finds the ISO by this file

echo ">> BIOS boot (GRUB from this machine)"
cp /usr/lib/grub/i386-pc/*.mod /usr/lib/grub/i386-pc/*.lst "$ISO/boot/grub/i386-pc/"
grub-mkimage -O i386-pc-eltorito -p /boot/grub -o "$ISO/boot/grub/i386-pc/eltorito.img" \
    biosdisk iso9660 part_msdos part_gpt

echo ">> UEFI boot (signed shim + GRUB)"
EFIIMG=$ISO/efi.img
cat > "$WORK/stub.cfg" <<'EOF'
search --file --set=root /.disk/info
set prefix=($root)/boot/grub
configfile $prefix/grub.cfg
EOF
dd if=/dev/zero of="$EFIIMG" bs=1M count=10 status=none
mkfs.fat -F 12 -n DWEFI "$EFIIMG" >/dev/null
mmd   -i "$EFIIMG" ::/EFI ::/EFI/BOOT ::/EFI/debian
mcopy -i "$EFIIMG" "$SHIM"    ::/EFI/BOOT/BOOTX64.EFI
mcopy -i "$EFIIMG" "$GRUBEFI" ::/EFI/BOOT/grubx64.efi
mcopy -i "$EFIIMG" "$MOKMGR"  ::/EFI/BOOT/mmx64.efi
# fallback config locations Debian's GRUB may look in before /boot/grub
mcopy -i "$EFIIMG" "$WORK/stub.cfg" ::/EFI/BOOT/grub.cfg
mcopy -i "$EFIIMG" "$WORK/stub.cfg" ::/EFI/debian/grub.cfg

echo ">> iso"
xorriso -as mkisofs -quiet -r -J -V DISKWIPE -o "$OUT/diskwipe.iso" \
    -b boot/grub/i386-pc/eltorito.img -no-emul-boot -boot-load-size 4 -boot-info-table \
    --grub2-boot-info --grub2-mbr /usr/lib/grub/i386-pc/boot_hybrid.img \
    -eltorito-alt-boot --efi-boot efi.img -efi-boot-part --efi-boot-image \
    --protective-msdos-label "$ISO"
ls -lh "$OUT/diskwipe.iso"
