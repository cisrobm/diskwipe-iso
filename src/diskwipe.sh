#!/usr/bin/bash
# DiskWipe - automatic, unattended erase of every attached drive, then power off.
#
# All drives are processed in parallel, in stages:
#
#  Stage 1 - FIRST WIPE, as fast as possible (seconds):
#      hardware crypto erase if the drive has one (NVMe/ATA/SCSI Sanitize crypto, NVMe Format crypto),
#      otherwise zero the partition tables + the start of every partition + the disk's last
#      32 MiB, then TRIM the whole drive if it supports it.
#
#  Stage 2 - PURGE, the most thorough method that fits the drive:
#      flash (SSD/NVMe/USB/SD):  hardware block erase (Sanitize block / Format / Security Erase /
#                                secure discard); if none works, one zero pass + verify.
#                                More overwrite passes add wear but no security on flash.
#      magnetic (HDD):           ATA Security Erase or SCSI Sanitize overwrite (also reaches
#                                remapped sectors), else one random pass; then one zero pass
#                                + verify. (NIST SP 800-88: one pass suffices on modern HDDs.)
#
#  Then the summary stays on screen for a while and the machine powers off.
# The boot stick (ISO label DISKWIPE, or a Ventoy stick) may be pulled out once the screen says
# so; if it is still connected when its grace period ends, it is wiped too.

export PATH=/usr/bin
export LC_ALL=C

RUN=/run/wipe
mkdir -p "$RUN"

# ---- options from the kernel command line ----------------------------------
COUNTDOWN=10      # seconds of on-screen warning before wiping starts (no input needed)
BOOTGRACE=30      # seconds to pull out the boot stick before it gets wiped as well
POWEROFF=60       # seconds to show the summary before powering off (-1 = never power off)
UNFREEZE=1        # suspend/resume once to un-freeze ATA security on frozen drives
VERIFY=1          # sample-read check after a zero overwrite
DRYRUN=0          # testing only: do everything except the destructive commands
DEBUG=0           # testing only: copy per-drive logs to the kernel log when finished
for w in $(cat /proc/cmdline); do
    case $w in
        diskwipe.countdown=*) COUNTDOWN=${w#*=} ;;
        diskwipe.bootgrace=*) BOOTGRACE=${w#*=} ;;
        diskwipe.poweroff=*)  POWEROFF=${w#*=} ;;
        diskwipe.unfreeze=*)  UNFREEZE=${w#*=} ;;
        diskwipe.verify=*)    VERIFY=${w#*=} ;;
        diskwipe.dryrun=*)    DRYRUN=${w#*=} ;;
        diskwipe.debug=*)     DEBUG=${w#*=} ;;
    esac
done

ATA_PASS=DiskWipe   # temporary ATA user password used only for security erase
VERIFY_SAMPLES=128  # 1 MiB blocks read back after a zero pass (first + last always included)

# ---- small helpers ----------------------------------------------------------
setv() { printf '%s' "$3" > "$RUN/$1/$2.tmp" && mv -f "$RUN/$1/$2.tmp" "$RUN/$1/$2"; }
getv() { cat "$RUN/$1/$2" 2>/dev/null; }
logd() { printf '[%s] %s\n' "$(date +%T)" "$2" >> "$RUN/$1/log"; }
has()  { grep -qw "$2" "$RUN/$1/caps" 2>/dev/null; }

# first numeric value of "key": N in a JSON blob
jnum() { printf '%s' "$2" | tr -d ' \n\t' | grep -o "\"$1\":[0-9]*" | head -n1 | cut -d: -f2; }

human_size() {  # bytes -> "500.1 GB"
    awk -v b="$1" 'BEGIN{ split("B KB MB GB TB PB",u," "); i=1; while (b>=1000 && i<6){b/=1000;i++}
                         printf (i==1?"%d %s":"%.1f %s"), b, u[i] }'
}
hms() { local s=$1; [ $s -lt 3600 ] && { printf '%02d:%02d' $((s/60)) $((s%60)); return; }
       printf '%d:%02d:%02d' $((s/3600)) $((s%3600/60)) $((s%60)); }

# walk up sysfs from a block device looking for an attribute (e.g. USB serial)
sysfs_up() {
    local d; d=$(readlink -f "/sys/block/$1/device")
    while [ -n "$d" ] && [ "$d" != / ]; do
        [ -r "$d/$2" ] && { tr -d '\n' < "$d/$2" | sed 's/ *$//'; return 0; }
        d=${d%/*}
    done
    return 1
}

# ---- hardware setup -----------------------------------------------------------
coldplug() {
    find /sys/devices -name modalias -print0 2>/dev/null | xargs -0 cat 2>/dev/null \
        | sort -u | xargs -r -n1 modprobe -bq 2>/dev/null   # one at a time: -a stops at the first miss
    modprobe -abq nvme ahci sd_mod usb_storage uas mmc_block sdhci_pci rtsx_pci_sdmmc \
        rtsx_usb_sdmmc vmd 2>/dev/null
}

list_candidates() {
    local b n
    for b in /sys/block/*; do
        n=${b##*/}
        case $n in
            loop*|ram*|zram*|dm-*|md*|sr*|fd*|nbd*|mmcblk*boot*|mmcblk*rpmb|nvme*c*n*) continue ;;
        esac
        [ "$(cat "$b/size" 2>/dev/null)" -gt 0 ] 2>/dev/null || continue
        echo "$n"
    done
}

# does this disk hold the DiskWipe boot image, or is it a Ventoy stick?
is_boot_medium() {
    local n=$1 p lbl
    for p in "/dev/$n" $(ls -d /sys/block/"$n"/"$n"* 2>/dev/null | sed 's#.*/#/dev/#'); do
        lbl=$(blkid -p -o value -s LABEL "$p" 2>/dev/null)
        case $lbl in DISKWIPE|VTOYEFI|Ventoy) return 0 ;; esac
    done
    return 1
}

transport() {
    local n=$1 p
    case $n in
        nvme*)   echo nvme; return ;;
        mmcblk*) echo mmc;  return ;;
        vd*)     echo virtio; return ;;
    esac
    p=$(readlink -f "/sys/block/$n")
    case $p in
        */usb*)  echo usb ;;
        */ata*)  echo ata ;;
        *)       echo scsi ;;
    esac
}

nvme_ctrl() { basename "$(readlink -f "/sys/block/$1/device")"; }   # nvme0n1 -> nvme0

# static info + capability probe for drive $1
describe() {
    local n=$1 t model serial rot kind caps="" id=""
    t=$(transport "$n")
    model=$(cat "/sys/block/$n/device/model" 2>/dev/null || cat "/sys/block/$n/device/name" 2>/dev/null)
    serial=$(cat "/sys/block/$n/device/serial" 2>/dev/null)
    rot=$(cat "/sys/block/$n/queue/rotational" 2>/dev/null)

    case $t in
    ata)
        id=$(hdparm -I "/dev/$n" 2>/dev/null)
        if [ -n "$id" ]; then
            model=$(printf '%s\n' "$id" | sed -n 's/^[[:space:]]*Model Number:[[:space:]]*//p' | head -n1)
            serial=$(printf '%s\n' "$id" | sed -n 's/^[[:space:]]*Serial Number:[[:space:]]*//p' | head -n1)
            # "Nominal Media Rotation Rate: Solid State Device" is more reliable than sysfs
            printf '%s\n' "$id" | grep -q 'Rotation Rate:.*Solid State' && rot=0
            printf '%s\n' "$id" | grep -qE '\*[[:space:]]+CRYPTO_SCRAMBLE_EXT' && caps="$caps ata_san_crypto"
            printf '%s\n' "$id" | grep -qE '\*[[:space:]]+BLOCK_ERASE_EXT'     && caps="$caps ata_san_block"
            local sec; sec=$(printf '%s\n' "$id" | sed -n '/^Security:/,/^[^[:space:]]/p')
            if printf '%s\n' "$sec" | grep -qE '^[[:space:]]+supported$' \
               && ! printf '%s\n' "$sec" | grep -qE '^[[:space:]]+(enabled|locked)$'; then
                caps="$caps ata_sec"
                printf '%s\n' "$sec" | grep -q 'supported: enhanced erase' && caps="$caps ata_sec_enh"
            fi
        fi ;;
    nvme)
        local c idc sanicap fna nscount
        c=$(nvme_ctrl "$n")
        idc=$(nvme id ctrl "/dev/$c" -o json 2>/dev/null)
        sanicap=$(jnum sanicap "$idc"); sanicap=${sanicap:-0}
        fna=$(jnum fna "$idc"); fna=${fna:-0}
        nscount=$(ls -d /sys/class/nvme/"$c"/"$c"n* 2>/dev/null | wc -l)
        # Sanitize is controller-wide: only used when the controller has a single namespace
        if [ "$nscount" -le 1 ]; then
            [ $((sanicap & 1)) -ne 0 ] && caps="$caps nvme_san_crypto"
            [ $((sanicap & 2)) -ne 0 ] && caps="$caps nvme_san_block"
        fi
        # Format may apply to all namespaces (FNA bit0): only then if single namespace
        if [ $((fna & 1)) -eq 0 ] || [ "$nscount" -le 1 ]; then
            caps="$caps nvme_fmt"
            [ $((fna & 4)) -ne 0 ] && caps="$caps nvme_fmt_crypto"
        fi
        rot=0 ;;
    usb)
        # USB bridges rarely report the medium type, so the kernel defaults to "rotational".
        # 1) sticks and card readers set the removable-media bit; USB HDDs/SSDs do not
        # 2) else ask the device: SCSI VPD rotation rate, or ATA identify through a SAT bridge
        # 3) unknown stays rotational: one extra pass is slower but never less secure
        if [ "$(cat "/sys/block/$n/removable" 2>/dev/null)" = 1 ]; then
            rot=0
        elif sg_vpd -p bdc "/dev/$n" 2>/dev/null | grep -qiE 'non-rotating|rotation rate: *1$'; then
            rot=0
        elif hdparm -I "/dev/$n" 2>/dev/null | grep -q 'Rotation Rate:.*Solid State'; then
            rot=0
        fi ;;
    esac
    [ "$(cat "/sys/block/$n/queue/discard_max_bytes" 2>/dev/null || echo 0)" -gt 0 ] && caps="$caps discard"

    [ -z "$serial" ] && serial=$(sysfs_up "$n" serial)
    case $t in
        nvme) kind="NVMe" ;;
        ata)  [ "$rot" = 1 ] && kind="SATA HDD" || kind="SATA SSD" ;;
        scsi) [ "$rot" = 1 ] && kind="SAS HDD"  || kind="SAS/SCSI" ;;
        usb)  [ "$rot" = 1 ] && kind="USB disk" || kind="USB flash" ;;
        mmc)  kind="SD/MMC"; rot=0 ;;
        *)    kind=$t ;;
    esac
    setv "$n" transport "$t"
    setv "$n" kind "$kind"
    setv "$n" rot "${rot:-1}"
    setv "$n" caps "$caps"
    setv "$n" model "$(printf '%s' "${model:-unknown}" | tr -s ' ' | sed 's/^ //;s/ $//')"
    serial=$(printf '%s' "$serial" | tr -s ' ' | sed 's/^ //;s/ $//')
    setv "$n" serial "${serial:--}"
    setv "$n" bytes "$(( $(cat "/sys/block/$n/size") * 512 ))"
    logd "$n" "probe: transport=$t rot=$rot caps=$caps"
}

# ---- erase methods (each: METHOD DEV [ARG]; returns 0 on success) ----------
dry() { [ "$DRYRUN" = 1 ] && { logd "$1" "dry-run: skipped"; return 0; }; return 1; }

run_bg_poll() {  # run_bg_poll DEV EST_SECONDS cmd... : run a blocking command, show progress
    local n=$1 est=$2; shift 2
    local t0 pid rc el p
    t0=$(date +%s)
    "$@" >> "$RUN/$n/log" 2>&1 & pid=$!
    while kill -0 "$pid" 2>/dev/null; do
        el=$(( $(date +%s) - t0 ))
        # tools that print "NN.NN% done" (sg_sanitize) give real progress
        p=$(tail -c 300 "$RUN/$n/log" | grep -o '[0-9]*\(\.[0-9]*\)\?% done' | tail -n1 | cut -d. -f1 | tr -dc 0-9)
        if [ -n "$p" ]; then
            setv "$n" pct "$p"; setv "$n" info "elapsed $(hms $el)"
        elif [ "$est" -gt 0 ]; then
            p=$(( el * 100 / est )); [ $p -gt 99 ] && p=99
            setv "$n" pct "$p"; setv "$n" info "est. $(hms $est) total"
        else
            setv "$n" pct -1; setv "$n" info "elapsed $(hms $el)"
        fi
        sleep 1
    done
    wait "$pid"; rc=$?
    return $rc
}

m_nvme_sanitize() {  # DEV crypto|block
    local n=$1 a=$2 c act log sstat sprog
    c=/dev/$(nvme_ctrl "$n")
    [ "$a" = crypto ] && act=4 || act=2
    setv "$n" method "NVMe Sanitize ($a)"; setv "$n" pct 0
    dry "$n" && return 1
    nvme sanitize "$c" --sanact="$act" >> "$RUN/$n/log" 2>&1 || return 1
    sleep 1
    while :; do
        log=$(nvme log sanitize "$c" -o json 2>/dev/null)
        sstat=$(jnum sstat "$log"); sprog=$(jnum sprog "$log")
        case $(( ${sstat:-0} & 7 )) in
            2)   setv "$n" pct $(( ${sprog:-0} * 100 / 65536 )); setv "$n" info "in progress" ;;
            1|4) nvme ns-rescan "$c" >/dev/null 2>&1; return 0 ;;
            3)   logd "$n" "sanitize failed (sstat=$sstat)"
                 nvme sanitize "$c" --sanact=1 >/dev/null 2>&1   # exit failure mode
                 return 1 ;;
            *)   setv "$n" info "waiting" ;;
        esac
        sleep 1
    done
}

m_nvme_format() {  # DEV crypto|user
    local n=$1 a=$2 ses nsid flbas lbaf
    [ "$a" = crypto ] && ses=2 || ses=1
    setv "$n" method "NVMe Format ($a)"
    nsid=$(cat "/sys/block/$n/nsid" 2>/dev/null || echo 1)
    flbas=$(jnum flbas "$(nvme id ns "/dev/$n" -o json 2>/dev/null)"); flbas=${flbas:-0}
    lbaf=$(( (flbas & 15) | (((flbas >> 5) & 3) << 4) ))   # keep the current LBA format
    dry "$n" && return 1
    run_bg_poll "$n" 0 nvme format "/dev/$n" --namespace-id="$nsid" --lbaf="$lbaf" \
        --ses="$ses" --force --timeout=7200000 || return 1
    nvme ns-rescan "/dev/$(nvme_ctrl "$n")" >/dev/null 2>&1
    return 0
}

m_ata_sanitize() {  # DEV crypto|block
    local n=$1 a=$2 opt st pc
    [ "$a" = crypto ] && opt=--sanitize-crypto-scramble || opt=--sanitize-block-erase
    setv "$n" method "ATA Sanitize ($a)"; setv "$n" pct 0
    dry "$n" && return 1
    hdparm --yes-i-know-what-i-am-doing $opt "/dev/$n" >> "$RUN/$n/log" 2>&1 || return 1
    sleep 2
    while :; do
        st=$(hdparm --sanitize-status "/dev/$n" 2>&1)
        if printf '%s' "$st" | grep -qi 'in process'; then
            pc=$(printf '%s' "$st" | grep -o '([0-9]*%)' | tr -dc 0-9)
            setv "$n" pct "${pc:-0}"; setv "$n" info "in progress"
        elif printf '%s' "$st" | grep -qi 'without error'; then
            return 0
        else
            logd "$n" "sanitize ended: $(printf '%s' "$st" | tr '\n' ' ')"; return 1
        fi
        sleep 2
    done
}

m_ata_security() {  # DEV enhanced|normal
    local n=$1 a=$2 id sec est opt
    id=$(hdparm -I "/dev/$n" 2>/dev/null)
    sec=$(printf '%s\n' "$id" | sed -n '/^Security:/,/^[^[:space:]]/p')
    if [ "$a" = enhanced ]; then
        setv "$n" method "ATA Enh. Security Erase"; opt=--security-erase-enhanced
        est=$(printf '%s\n' "$sec" | grep -o '[0-9]*min for ENHANCED' | tr -dc 0-9)
    else
        setv "$n" method "ATA Security Erase"; opt=--security-erase
        est=$(printf '%s\n' "$sec" | grep -o '[0-9]*min for SECURITY' | tr -dc 0-9)
    fi
    if printf '%s\n' "$sec" | grep -qE '^[[:space:]]+frozen$'; then
        logd "$n" "security erase impossible: drive is frozen"; return 1
    fi
    dry "$n" && return 1
    hdparm --user-master u --security-set-pass "$ATA_PASS" "/dev/$n" >> "$RUN/$n/log" 2>&1 || return 1
    if run_bg_poll "$n" $(( ${est:-0} * 60 )) hdparm --user-master u $opt "$ATA_PASS" "/dev/$n"; then
        return 0
    fi
    # never leave the drive locked with our password
    hdparm --user-master u --security-disable "$ATA_PASS" "/dev/$n" >> "$RUN/$n/log" 2>&1
    return 1
}

m_scsi_sanitize() {  # DEV crypto|block|overwrite
    local n=$1 a=$2
    setv "$n" method "SCSI Sanitize ($a)"
    dry "$n" && return 1
    case $a in
        overwrite) run_bg_poll "$n" 0 sg_sanitize --overwrite --zero --quick "/dev/$n" ;;
        *)         run_bg_poll "$n" 0 sg_sanitize --$a --quick "/dev/$n" ;;
    esac
}

# zero the start of the disk, the start of every partition and the end of the disk:
# partition tables, filesystem superblocks and encryption headers are gone in seconds
m_quickzap() {
    local n=$1 bytes mib regions="" r i=0 cnt p s
    bytes=$(getv "$n" bytes); mib=$(( bytes / 1048576 ))
    setv "$n" method "Zap partitions/headers"; setv "$n" pct 0
    regions="0:32"
    for p in /sys/block/"$n"/"$n"*; do
        [ -r "$p/start" ] || continue
        s=$(( $(cat "$p/start") * 512 / 1048576 ))
        regions="$regions $s:8"
    done
    [ $mib -gt 32 ] && regions="$regions $(( mib - 32 )):32"
    cnt=$(echo $regions | wc -w)
    dry "$n" && return 0
    for r in $regions; do
        local off=${r%%:*} len=${r##*:}
        [ $(( off + len )) -gt $mib ] && len=$(( mib - off ))
        [ $len -gt 0 ] && dd if=/dev/zero of="/dev/$n" bs=1M seek="$off" count="$len" \
            oflag=direct conv=notrunc 2>>"$RUN/$n/log" || { logd "$n" "zap at ${off}MiB failed"; return 1; }
        i=$((i + 1)); setv "$n" pct $(( i * 100 / cnt ))
    done
    blockdev --rereadpt "/dev/$n" 2>/dev/null
    return 0
}

m_discard() {  # DEV [secure]
    local n=$1 a=${2:-}
    if [ "$a" = secure ]; then setv "$n" method "Secure discard"; else setv "$n" method "TRIM whole drive"; fi
    dry "$n" && return 1
    run_bg_poll "$n" 0 blkdiscard -f ${a:+--secure} "/dev/$n"
}

m_overwrite() {  # DEV zero|random
    local n=$1 a=$2 src bytes pid t0 done_b el rate eta rc
    bytes=$(getv "$n" bytes)
    if [ "$a" = random ]; then src=/dev/urandom; setv "$n" method "Random overwrite pass"
    else src=/dev/zero; setv "$n" method "Zero overwrite pass"; fi
    setv "$n" pct 0
    dry "$n" && return 0
    t0=$(date +%s)
    dd if=$src of="/dev/$n" bs=16M oflag=direct iflag=count_bytes,fullblock count="$bytes" \
        status=progress 2> "$RUN/$n/dd" & pid=$!
    while kill -0 "$pid" 2>/dev/null; do
        sleep 1
        done_b=$(tr '\r' '\n' < "$RUN/$n/dd" | grep -o '^[0-9]* bytes' | tail -n1 | cut -d' ' -f1)
        done_b=${done_b:-0}; el=$(( $(date +%s) - t0 )); [ "$el" -gt 0 ] || el=1
        rate=$(( done_b / el ))
        if [ "$rate" -gt 0 ]; then eta=$(( (bytes - done_b) / rate )); else eta=0; fi
        setv "$n" pct $(( done_b * 100 / bytes ))
        setv "$n" info "$(human_size $rate)/s ETA $(hms $eta)"
    done
    wait "$pid"; rc=$?
    tr '\r' '\n' < "$RUN/$n/dd" | tail -n2 >> "$RUN/$n/log"
    blockdev --flushbufs "/dev/$n" 2>/dev/null
    return $rc
}

m_verify() {  # DEV : read back sample blocks, all must be zero
    local n=$1 bytes mib i k nz
    [ "$VERIFY" = 1 ] || return 0
    setv "$n" method "Verify zeros (sampling)"; setv "$n" info ""
    dry "$n" && return 0
    bytes=$(getv "$n" bytes); mib=$(( bytes / 1048576 )); [ $mib -gt 0 ] || mib=1
    for i in $(seq 0 $((VERIFY_SAMPLES - 1))); do
        case $i in 0) k=0 ;; 1) k=$(( mib - 1 )) ;; *) k=$(( (RANDOM * 32768 + RANDOM) % mib )) ;; esac
        nz=$(dd if="/dev/$n" bs=1M skip=$k count=1 iflag=direct 2>/dev/null | tr -d '\000' | wc -c)
        [ "$nz" -eq 0 ] || { logd "$n" "verify: non-zero data at MiB $k"; return 1; }
        setv "$n" pct $(( (i + 1) * 100 / VERIFY_SAMPLES ))
    done
    logd "$n" "verify: $VERIFY_SAMPLES samples all zero"
}

# ---- per-drive plan --------------------------------------------------------------
# step DEV METHOD [ARG]: run one method, record it in the drive's history line
step() {
    local n=$1 f=$2 a=${3:-} t0 rc lbl
    t0=$(date +%s)
    setv "$n" info ""
    logd "$n" "-> $f $a"
    "$f" "$n" $a; rc=$?
    lbl=$(getv "$n" method)
    if [ $rc -eq 0 ]; then
        setv "$n" hist "$(getv "$n" hist)  + $lbl $(hms $(( $(date +%s) - t0 )))"
        logd "$n" "ok: $lbl"
    else
        setv "$n" hist "$(getv "$n" hist)  x $lbl (n/a)"
        logd "$n" "failed: $lbl"
    fi
    return $rc
}

wipe_drive() {
    local n=$1 t rot first="" purged=""
    t=$(getv "$n" transport); rot=$(getv "$n" rot)
    setv "$n" state RUNNING

    # ---------- stage 1: first wipe, fastest destructive method ----------
    case $t in
        nvme) has "$n" nvme_san_crypto && step "$n" m_nvme_sanitize crypto && first=crypto
              [ -z "$first" ] && has "$n" nvme_fmt_crypto && step "$n" m_nvme_format crypto && first=crypto ;;
        ata)  has "$n" ata_san_crypto  && step "$n" m_ata_sanitize crypto && first=crypto ;;
        scsi) step "$n" m_scsi_sanitize crypto && first=crypto ;;
    esac
    [ -z "$first" ] && step "$n" m_quickzap && first=zap
    if [ -n "$first" ]; then
        setv "$n" first "$(( $(date +%s) - TSTART ))"
        [ "$first" = zap ] && has "$n" discard && step "$n" m_discard
    fi
    touch "$RUN/$n/stage1"

    # wait for every drive to finish stage 1 (main may suspend/resume to unfreeze SATA)
    setv "$n" method "waiting for other drives"; setv "$n" pct -1; setv "$n" info ""
    while [ ! -e "$RUN/go2" ]; do sleep 1; done

    # ---------- stage 2: purge with the best method for the media ----------
    if [ "$rot" = 1 ]; then
        # magnetic: firmware erase also reaches reallocated sectors; then a verified zero pass
        case $t in
            ata)  has "$n" ata_sec_enh && step "$n" m_ata_security enhanced && purged=hw
                  [ -z "$purged" ] && has "$n" ata_sec && step "$n" m_ata_security normal && purged=hw ;;
            scsi) step "$n" m_scsi_sanitize overwrite && purged=hw ;;
        esac
        [ -z "$purged" ] && step "$n" m_overwrite random
        purged=""
        step "$n" m_overwrite zero && step "$n" m_verify && purged=ok
    else
        # flash: one firmware-level block erase is the real purge
        case $t in
            nvme) has "$n" nvme_san_block && step "$n" m_nvme_sanitize block && purged=ok
                  [ -z "$purged" ] && has "$n" nvme_fmt && step "$n" m_nvme_format user && purged=ok ;;
            ata)  has "$n" ata_san_block && step "$n" m_ata_sanitize block && purged=ok
                  [ -z "$purged" ] && has "$n" ata_sec_enh && step "$n" m_ata_security enhanced && purged=ok
                  [ -z "$purged" ] && has "$n" ata_sec && step "$n" m_ata_security normal && purged=ok ;;
            scsi) step "$n" m_scsi_sanitize block && purged=ok ;;
            mmc)  has "$n" discard && step "$n" m_discard secure && purged=ok ;;
        esac
        # nothing at firmware level: one zero pass (more passes only wear flash out)
        [ -z "$purged" ] && step "$n" m_overwrite zero && step "$n" m_verify && purged=ok
    fi

    local el=$(( $(date +%s) - TSTART ))
    if [ -n "$first" ] && [ -n "$purged" ]; then
        setv "$n" state PASS; setv "$n" pct 100
        setv "$n" method "Erased"; setv "$n" info "finished at $(hms $el)"
    elif [ -n "$first" ]; then
        setv "$n" state FAIL; setv "$n" method "First wipe only"
        setv "$n" info "purge failed"
    else
        setv "$n" state FAIL; setv "$n" method "NOT ERASED"
        setv "$n" info "$(tail -n1 "$RUN/$n/log" | cut -c12-)"
    fi
    logd "$n" "result: $(getv "$n" state)"
}

# ---- boot stick -------------------------------------------------------------------
BOOTSTICK=""; BOOTSTATE=""

boot_left() { local l=$(( BOOT_DEADLINE - $(date +%s) )); [ $l -lt 0 ] && l=0; echo $l; }

# called once per second: notice removal, or start wiping the stick when time is up
boot_tick() {
    [ "$BOOTSTATE" = pending ] || return 0
    local n=$BOOTSTICK left
    if [ ! -e "/sys/block/$n" ]; then
        BOOTSTATE=removed
        setv "$n" state SKIP; setv "$n" info "boot stick removed - not wiped"
        logd "$n" "boot stick removed by the user"
        return 0
    fi
    left=$(boot_left)
    if [ "$left" -le 0 ] && [ -n "$TSTART" ]; then
        BOOTSTATE=wiping
        logd "$n" "boot stick still connected after ${BOOTGRACE}s: wiping it"
        TARGETS="$TARGETS $n"
        wipe_drive "$n" &
        return 0
    fi
    setv "$n" info "wipe in ${left}s"
}

boot_msg() {
    case $BOOTSTATE in
        pending) printf '%s>> You can remove the boot stick (/dev/%s) now.\e[K\n>> If it is still connected in %s s, it will be WIPED too.%s' \
                        "$CY" "$BOOTSTICK" "$(boot_left)" "$C0" ;;
        removed) printf '%s>> Boot stick removed - it will not be wiped.%s' "$CG" "$C0" ;;
        wiping)  printf '%s>> Boot stick was not removed - it is being wiped as well.%s' "$CR" "$C0" ;;
    esac
}

# ---- screen ----------------------------------------------------------------------
C0=$'\e[0m'; CB=$'\e[1m'; CR=$'\e[1;31m'; CG=$'\e[1;32m'; CY=$'\e[1;33m'; CC=$'\e[1;36m'; CD=$'\e[2m'

bar() {  # bar PCT WIDTH
    local p=$1 w=$2 f
    if [ "$p" -lt 0 ]; then  # unknown progress: moving block
        local pos=$(( $(date +%s) % (w - 3) ))
        printf '%*s%s%*s' $pos '' '###' $(( w - 3 - pos )) '' | tr ' ' '-'
        return
    fi
    [ "$p" -gt 100 ] && p=100
    f=$(( p * w / 100 ))
    printf '%*s' $f '' | tr ' ' '#'; printf '%*s' $(( w - f )) '' | tr ' ' '-'
}

trunc()  { local s=$1 w=$2; [ ${#s} -gt $w ] && s="${s:0:$((w-1))}~"; printf '%-*s' $w "$s"; }
cut_to() { local s=$1 w=$2; [ ${#s} -gt $w ] && s="${s:0:$((w-1))}~"; printf '%s' "$s"; }

draw() {  # draw TITLE
    local cols n st pct col nfirst=0 ntarget=0 firstmax=0 f
    cols=$(stty size 2>/dev/null </dev/console | cut -d' ' -f2); cols=${cols:-80}
    [ "$cols" -gt 160 ] && cols=160
    cols=$((cols - 1))   # never fill the last column (avoids auto-wrap)
    local now el; now=${END:-$(date +%s)}; el=$(( now - T0 ))
    for n in $TARGETS; do
        ntarget=$((ntarget + 1))
        f=$(getv "$n" first)
        [ -n "$f" ] && { nfirst=$((nfirst + 1)); [ "$f" -gt $firstmax ] && firstmax=$f; }
    done
    local fw=""
    if [ -n "$TSTART" ] && [ $ntarget -gt 0 ]; then
        if [ $nfirst = $ntarget ]; then fw="${CG}1st wipe done: $nfirst/$ntarget in $(hms $firstmax)${C0}"
        else fw="${CY}1st wipe done: $nfirst/$ntarget${C0}"; fi
    fi
    {
        printf '\e[H'
        printf '%s DISKWIPE %s  %s%s%s\e[K\n' "$CB$CC" "$C0" "$CB" "$1" "$C0"
        printf '%sElapsed %s   Drives: %d   Secure Boot: %s%s   %s\e[K\n' "$CD" "$(hms $el)" "$NDRIVES" "${SECBOOT:-?}" "$C0" "$fw"
        [ -n "$BOOTSTICK" ] && printf '%s\e[K\n' "$(boot_msg)"
        printf '%*s\e[K\n' "$cols" '' | tr ' ' '='
        for n in $DRIVES; do
            st=$(getv "$n" state); pct=$(getv "$n" pct); pct=${pct:-0}
            case $st in PASS) col=$CG ;; FAIL) col=$CR ;; RUNNING) col=$CY ;; SKIP) col=$CD ;; *) col=$C0 ;; esac
            printf '%s%-13s%s %-9s %10s  %s  S/N %s\e[K\n' "$CB" "/dev/$n" "$C0" "$(getv "$n" kind)" \
                "$(human_size "$(getv "$n" bytes)")" "$(trunc "$(getv "$n" model)" 26)" \
                "$(cut_to "$(getv "$n" serial)" $(( cols - 68 > 4 ? cols - 68 : 4 )))"
            if [ "$st" = SKIP ]; then
                printf '          %s%s%s\e[K\n' "$CD" "$(cut_to "$(getv "$n" info)" $((cols - 10)))" "$C0"
                printf '\e[K\n'
            else
                local w=$(( cols - 72 )); [ $w -lt 9 ] && w=9; [ $w -gt 40 ] && w=40
                printf '          %s [%s] %4s  %s%-7s%s %s\e[K\n' \
                    "$(trunc "$(getv "$n" method)" 24)" "$(bar "$pct" $w)" \
                    "$([ "$pct" -ge 0 ] && echo "$pct%" || echo '...')" \
                    "$col" "${st:-WAIT}" "$C0" "$(cut_to "$(getv "$n" info)" $(( cols - w - 52 > 5 ? cols - w - 52 : 5 )))"
                printf '        %s%s%s\e[K\n' "$CD" "$(cut_to "$(getv "$n" hist)" $((cols - 8)))" "$C0"
            fi
        done
        printf '%*s\e[K\n' "$cols" '' | tr ' ' '-'
        printf '\e[J'
    } > /dev/console
}

# does any SATA drive need ATA Security Erase while the BIOS has it frozen?
needs_unfreeze() {
    [ "$UNFREEZE" = 1 ] && [ "$DRYRUN" != 1 ] || return 1
    local n
    for n in $TARGETS; do
        [ "$(getv "$n" transport)" = ata ] && has "$n" ata_sec || continue
        # flash drives with ATA Sanitize block erase don't need security erase
        [ "$(getv "$n" rot)" = 0 ] && has "$n" ata_san_block && continue
        hdparm -I "/dev/$n" 2>/dev/null | sed -n '/^Security:/,/^[^[:space:]]/p' \
            | grep -qE '^[[:space:]]+frozen$' && return 0
    done
    return 1
}

# suspend + RTC wake: power-cycles the drives, which un-freezes ATA security
unfreeze() {
    draw "SATA drive(s) frozen - suspending for 5 s to unfreeze..."
    sleep 1
    rtcwake -m mem -s 5 >/dev/null 2>&1
    sleep 5
    printf '\e[H\e[2J' > /dev/console
}

# ---- main -------------------------------------------------------------------------
main() {
    printf '\e[?25l\e[H\e[2J' > /dev/console       # hide cursor, clear
    T0=$(date +%s)
    echo "DiskWipe: detecting drives..." > /dev/console
    if dmesg | grep -qi 'secure boot enabled'; then SECBOOT=on
    elif [ -d /sys/firmware/efi ]; then SECBOOT=off
    else SECBOOT="BIOS"; fi

    # load drivers and wait until the set of drives stops changing (USB is slow)
    local prev="" cur stable=0 i n
    for i in $(seq 1 40); do
        coldplug
        cur=$(list_candidates | tr '\n' ' ')
        if [ "$cur" = "$prev" ]; then stable=$((stable + 1)); else stable=0; fi
        prev=$cur
        [ $stable -ge 4 ] && [ $i -ge 6 ] && break
        sleep 1
    done

    DRIVES=""; TARGETS=""
    for n in $prev; do
        mkdir -p "$RUN/$n"; : > "$RUN/$n/log"
        describe "$n"
        DRIVES="$DRIVES $n"
        if [ "$(cat /sys/block/$n/ro)" = 1 ]; then
            setv "$n" state SKIP; setv "$n" info "read-only (write-protect switch?) - cannot wipe"
        elif [ -z "$BOOTSTICK" ] && is_boot_medium "$n"; then
            # everything runs from RAM now: the stick can go. Wiped later if still present.
            BOOTSTICK=$n; BOOTSTATE=pending
            setv "$n" state WAIT; setv "$n" method "Remove boot stick now"; setv "$n" pct -1
        else
            setv "$n" state WAIT; setv "$n" method "queued"; setv "$n" pct 0
            TARGETS="$TARGETS $n"
        fi
    done
    NDRIVES=$(echo $DRIVES | wc -w)
    BOOT_DEADLINE=$(( $(date +%s) + BOOTGRACE ))

    if [ -z "$TARGETS" ] && [ -z "$BOOTSTICK" ]; then
        FINAL="${CY}No drives to wipe were found.${C0}"
        echo "DISKWIPE_RESULT pass=0 fail=0 none" > /dev/kmsg
        return
    fi

    # countdown (no input needed - pull the power to abort)
    local s
    for s in $(seq "$COUNTDOWN" -1 1); do
        boot_tick
        draw "${CR}ALL DRIVES BELOW WILL BE ERASED IN $s s - POWER OFF NOW TO ABORT${C0}"
        sleep 1
    done

    # Only if a frozen SATA drive needs Security Erase do the drives wait for each other
    # after the first wipe (the suspend must not interrupt running erases).
    local barrier=0
    needs_unfreeze && barrier=1
    [ $barrier = 0 ] && touch "$RUN/go2"

    # start all drives in parallel
    TSTART=$(date +%s)
    for n in $TARGETS; do wipe_drive "$n" & done

    local title
    while :; do
        boot_tick
        title="Erasing $(echo $TARGETS | wc -w) drive(s) in parallel - do not power off"
        [ "$DRYRUN" = 1 ] && title="DRY RUN - nothing is written"
        # stage barrier: once every drive finished its first wipe, unfreeze if needed, go on
        if [ ! -e "$RUN/go2" ]; then
            local all=1
            for n in $TARGETS; do [ -e "$RUN/$n/stage1" ] || all=0; done
            [ $all = 1 ] && { unfreeze; touch "$RUN/go2"; }
        fi
        local running=0
        [ "$BOOTSTATE" = pending ] && running=1
        for n in $TARGETS; do
            case $(getv "$n" state) in RUNNING|WAIT) running=1 ;; esac
        done
        [ $running = 0 ] && break
        draw "$title"
        sleep 1
    done
    wait

    local pass=0 fail=0
    for n in $TARGETS; do
        [ "$(getv "$n" state)" = PASS ] && pass=$((pass + 1)) || fail=$((fail + 1))
    done
    if [ $fail = 0 ]; then
        FINAL="${CG}FINISHED: all $pass drive(s) erased.${C0}"
    else
        FINAL="${CR}FINISHED: $pass erased, $fail FAILED.${C0}"
    fi
    END=$(date +%s)   # freeze the elapsed clock on the final screen
    if [ "$DEBUG" = 1 ]; then
        { echo "== lsmod"; cut -d' ' -f1 /proc/modules | tr '\n' ' '; echo; } \
            | while read -r l; do echo "DISKWIPE_DBG $l" > /dev/kmsg; done
    fi
    echo "DISKWIPE_RESULT pass=$pass fail=$fail secureboot=$SECBOOT lockdown=$(cat /sys/kernel/security/lockdown 2>/dev/null)" > /dev/kmsg
    for n in $DRIVES; do
        echo "DISKWIPE_DRIVE $n state=$(getv "$n" state) first=$(getv "$n" first)s steps:$(getv "$n" hist)" > /dev/kmsg
        [ "$DEBUG" = 1 ] && sed "s/^/DISKWIPE_LOG $n /" "$RUN/$n/log" | while read -r l; do echo "$l" > /dev/kmsg; done
    done
}

main
sync
if [ "$POWEROFF" -ge 0 ] 2>/dev/null; then
    for s in $(seq "$POWEROFF" -1 1); do
        draw "$FINAL  Powering off in $s s"
        sleep 1
    done
    draw "$FINAL  Powering off..."
    sync
    poweroff -f
fi
# power-off disabled (or failed): keep the result on screen
while :; do
    [ -n "$FINAL" ] && draw "$FINAL"
    sleep 5
done
