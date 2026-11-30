#!/bin/bash
# Boot out/diskwipe.iso in QEMU against throw-away disk IMAGE FILES (never real devices)
# and check that every virtual drive ends up zeroed while the boot stick is untouched.
#
#   ./test.sh direct  - boot kernel+initramfs directly, serial console log (fast, for logs)
#   ./test.sh bios    - boot the ISO from a virtual USB stick with SeaBIOS
#   ./test.sh uefi    - boot the ISO from a virtual USB stick with OVMF (UEFI)
#   ./test.sh secureboot - UEFI with Secure Boot ENFORCED and Microsoft keys enrolled
#                          (Debian's OVMF build, fetched by ./fetch-debian.sh)
# ISO=path overrides the image under test (e.g. to check that an unsigned ISO is refused).
# REMOVE_BOOT=1 unplugs the virtual boot stick during the countdown (it must then stay untouched);
# otherwise the boot stick is left in and must be wiped like every other drive.
set -euo pipefail
MODE=${1:-direct}
HERE=$(cd "$(dirname "$0")" && pwd)
T=${TESTDIR:-$(mktemp -d "${TMPDIR:-/tmp}/diskwipe-test.XXXXXX")}
mkdir -p "$T"
ISO=${ISO:-$HERE/out/diskwipe.iso}
REMOVE_AT=25; [ "$MODE" = direct ] && REMOVE_AT=12   # seconds after start: stick is listed, grace not over
OVMF_DEB=$HERE/debian/extract/ovmf/usr/share/OVMF
MACH=q35
[ "$MODE" = secureboot ] && MACH=q35,smm=on
echo ">> test dir $T ($MODE)"

mk() { head -c "$2" /dev/urandom > "$T/$1.img"; }
mk nvme $((512<<20)); mk sata $((512<<20)); mk usb $((256<<20)); mk usbhdd $((256<<20)); mk sd $((256<<20))
printf "label: gpt\n,100M\n,\n" | sfdisk -q "$T/sata.img"   # partitioned disk exercises the header zap
cp "$ISO" "$T/boot.img"; sha256sum "$T/boot.img" > "$T/boot.sha"

ARGS=(-machine $MACH -m 1024 -smp 4 -display none
      -serial "file:$T/serial.log" -monitor "unix:$T/mon.sock,server,nowait"
      -drive file="$T/nvme.img",if=none,id=nv,format=raw -device nvme,serial=NVME0001,drive=nv
      -drive file="$T/sata.img",if=none,id=sa,format=raw -device ide-hd,drive=sa,bus=ide.0,serial=SATA0001
      -device qemu-xhci,id=xhci
      -drive file="$T/usb.img",if=none,id=us,format=raw -device usb-storage,bus=xhci.0,drive=us,serial=USB0001,removable=on
      -drive file="$T/usbhdd.img",if=none,id=uh,format=raw -device usb-storage,bus=xhci.0,drive=uh,serial=USBHDD01
      -device sdhci-pci -drive file="$T/sd.img",if=none,id=sdc,format=raw -device sd-card,drive=sdc
      -drive file="$T/boot.img",if=none,id=bt,format=raw -device usb-storage,bus=xhci.0,drive=bt,id=bootstick,bootindex=1,removable=on)
[ -w /dev/kvm ] && ARGS+=(-accel kvm -cpu host)

case $MODE in
  direct)
    xorriso -osirrox on -indev "$ISO" -extract /boot/vmlinuz "$T/vmlinuz" \
            -extract /boot/initramfs.img "$T/initramfs.img" >/dev/null 2>&1
    ARGS+=(-kernel "$T/vmlinuz" -initrd "$T/initramfs.img"
           -append "console=ttyS0 loglevel=7 diskwipe.countdown=3 diskwipe.bootgrace=15 diskwipe.poweroff=3 diskwipe.debug=1") ;;
  bios) ;;
  uefi)
    cp /usr/share/edk2/x64/OVMF_VARS.4m.fd "$T/vars.fd"
    ARGS+=(-drive if=pflash,format=raw,readonly=on,file=/usr/share/edk2/x64/OVMF_CODE.4m.fd
           -drive if=pflash,format=raw,file="$T/vars.fd") ;;
  secureboot)
    cp "$OVMF_DEB/OVMF_VARS_4M.ms.fd" "$T/vars.fd"
    ARGS+=(-global driver=cfi.pflash01,property=secure,value=on
           -drive if=pflash,format=raw,unit=0,readonly=on,file="$OVMF_DEB/OVMF_CODE_4M.secboot.fd"
           -drive if=pflash,format=raw,unit=1,file="$T/vars.fd") ;;
esac

qemu-system-x86_64 "${ARGS[@]}" & QPID=$!
mon() { printf '%s\n' "$1" | socat - "UNIX-CONNECT:$T/mon.sock" >/dev/null 2>&1 || \
        python3 -c "import socket,sys;s=socket.socket(socket.AF_UNIX);s.connect('$T/mon.sock');s.send(b'$1\n');import time;time.sleep(1)" 2>/dev/null || true; }

# wait for completion; DiskWipe powers the VM off by itself when finished
shot=0
for i in $(seq 1 "${MAXWAIT:-900}"); do
    sleep 1
    kill -0 $QPID 2>/dev/null || break
    [ "${REMOVE_BOOT:-0}" = 1 ] && [ $i = "$REMOVE_AT" ] && { mon "screendump $T/screen-before-removal.ppm"; mon "device_del bootstick"; }
    [ "$MODE" = direct ] && continue
    case $i in 17|35|50) mon "screendump $T/screen-$i.ppm" ;; esac
    if [ $shot = 0 ] && [ $((i % 5)) = 0 ]; then
        all=1; for d in nvme sata usb usbhdd sd; do cmp -s "$T/$d.img" /dev/zero -n "$(stat -c%s "$T/$d.img")" || all=0; done
        [ $all = 1 ] && { sleep 6; mon "screendump $T/screen-final.ppm"; shot=1; }
    fi
done
if kill -0 $QPID 2>/dev/null; then
    POWERED_OFF=no; kill $QPID; wait $QPID 2>/dev/null || true
else
    POWERED_OFF=yes; wait $QPID 2>/dev/null || true
fi

echo ">> results"
rc=0
for d in nvme sata usb usbhdd sd; do
    if cmp -s "$T/$d.img" /dev/zero -n "$(stat -c%s "$T/$d.img")"; then echo "   $d: zeroed"
    else echo "   $d: NOT zeroed"; rc=1; fi
done
if [ "${REMOVE_BOOT:-0}" = 1 ]; then
    if sha256sum -c --quiet "$T/boot.sha"; then echo "   boot stick (removed in time): untouched"
    else echo "   boot stick (removed in time): MODIFIED"; rc=1; fi
else
    if cmp -s "$T/boot.img" /dev/zero -n "$(stat -c%s "$T/boot.img")"; then echo "   boot stick (left in): zeroed"
    else echo "   boot stick (left in): NOT zeroed"; rc=1; fi
fi
echo "   powered off by itself: $POWERED_OFF"; [ $POWERED_OFF = yes ] || rc=1
grep -a 'DISKWIPE_' "$T/serial.log" 2>/dev/null | sed 's/^\[[^]]*\] //' || true
rm -f "$T"/*.img "$T"/*.ppm.tmp 2>/dev/null   # disk images are large; logs and screenshots stay
echo ">> logs and screenshots in $T"
exit $rc
