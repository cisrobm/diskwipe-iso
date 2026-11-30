#!/bin/bash
# Download the Secure Boot chain from Debian 13 (trixie) and verify it:
#   shim (signed by Microsoft) -> GRUB (signed by Debian) -> kernel + modules (signed by Debian)
# plus OVMF firmware with Microsoft keys for the Secure Boot test.
#
# Trust: the archive's InRelease is verified with gpgv against the Debian archive keyring
# (/usr/share/keyrings/debian-archive-keyring.gpg - Arch package "debian-archive-keyring");
# Packages indices and every .deb are then checked against the signed SHA256 sums.
# Nothing downloaded is executed; packages are only unpacked with bsdtar.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
DEB=$HERE/debian
C=$DEB/cache
X=$DEB/extract
mkdir -p "$C"

SUITES="trixie-security trixie"          # first match wins (security updates first)
url_of() { [ "$1" = trixie-security ] && echo https://security.debian.org/debian-security \
                                       || echo https://deb.debian.org/debian; }

KEYRING=/usr/share/keyrings/debian-archive-keyring.gpg
if [ ! -r "$KEYRING" ]; then
    echo "!! $KEYRING not found (install the 'debian-archive-keyring' package)."
    echo "!! Falling back to Debian's archive keys downloaded from ftp-master.debian.org over HTTPS."
    KEYRING=$C/archive-keys.gpg
    : > "$C/archive-keys.asc"
    for k in archive-key-13 archive-key-13-security; do
        curl -fsSL "https://ftp-master.debian.org/keys/$k.asc" >> "$C/archive-keys.asc"
    done
    gpg --batch --yes --dearmor -o "$KEYRING" "$C/archive-keys.asc" 2>/dev/null
fi

echo ">> package indices"
for s in $SUITES; do
    base=$(url_of $s)
    curl -fsSL "$base/dists/$s/InRelease" -o "$C/$s.InRelease"
    # like apt: at least one good signature from a trusted key, no bad ones.
    # Only the signed payload ($s.Release) is used afterwards.
    st=$(gpgv --status-fd 1 --keyring "$KEYRING" --output "$C/$s.Release" "$C/$s.InRelease" 2>/dev/null || true)
    if ! printf '%s\n' "$st" | grep -q '^\[GNUPG:\] VALIDSIG' || printf '%s\n' "$st" | grep -q '^\[GNUPG:\] BADSIG'; then
        echo "!! signature check FAILED for $s InRelease"; exit 1
    fi
    curl -fsSL "$base/dists/$s/main/binary-amd64/Packages.xz" -o "$C/$s.Packages.xz"
    want=$(awk '/^SHA256:/{f=1;next} /^[A-Za-z]/{f=0} f && $3=="main/binary-amd64/Packages.xz"{print $1}' "$C/$s.Release")
    have=$(sha256sum "$C/$s.Packages.xz" | cut -d' ' -f1)
    [ -n "$want" ] && [ "$want" = "$have" ] || { echo "!! Packages.xz checksum mismatch ($s)"; exit 1; }
    xz -dc "$C/$s.Packages.xz" > "$C/$s.Packages"
    echo "   $s: signature + checksum ok"
done

field() {  # field SUITE PACKAGE FIELD
    awk -v RS= -v p="$2" -v f="$3" '
        { n=split($0,L,"\n"); if (L[1] != "Package: " p) next
          for(i=1;i<=n;i++) if (index(L[i], f ": ")==1) { print substr(L[i], length(f)+3); exit } }' "$C/$1.Packages"
}
find_suite() { local s; for s in $SUITES; do [ -n "$(field $s "$1" Version)" ] && { echo $s; return; }; done; return 1; }

fetch() {  # fetch PACKAGE -> unpack into $X/PACKAGE
    local p=$1 s file sum deb
    s=$(find_suite "$p") || { echo "!! package $p not found"; exit 1; }
    file=$(field $s "$p" Filename); sum=$(field $s "$p" SHA256)
    deb=$C/${file##*/}
    [ -f "$deb" ] || curl -fsSL "$(url_of $s)/$file" -o "$deb"
    [ "$(sha256sum "$deb" | cut -d' ' -f1)" = "$sum" ] || { echo "!! checksum mismatch: $deb"; rm -f "$deb"; exit 1; }
    rm -rf "${X:?}/$p"; mkdir -p "$X/$p"
    local data; data=$(bsdtar -tf "$deb" | grep '^data\.tar')
    bsdtar -xOf "$deb" "$data" | bsdtar -xf - -C "$X/$p"
    echo "   $p $(field $s "$p" Version) ($s)"
}

echo ">> packages"
KPKG=$(field "$(find_suite linux-image-amd64)" linux-image-amd64 Depends | sed 's/ .*//')
fetch "$KPKG"
fetch shim-signed
fetch shim-helpers-amd64-signed
fetch grub-efi-amd64-signed
fetch ovmf

# stable names for build.sh / test.sh
KVER=${KPKG#linux-image-}
rm -f "$DEB/kernel"; ln -s "extract/$KPKG" "$DEB/kernel"
echo "$KVER" > "$DEB/KVER"
echo ">> done: kernel $KVER"
