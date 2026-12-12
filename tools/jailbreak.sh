#!/bin/bash
# Procursus (rootless, /var/jb) and Sileo onto the running phone over the USB link (bluesh).
#
#   tools/jailbreak.sh phone-tools.tar bootstrap-iphoneos-arm64.tar.zst org.coolstar.sileo_*.deb
#
# The bootstrap: https://apt.procurs.us/bootstraps/1900/bootstrap-iphoneos-arm64.tar.zst (iOS 16);
# Sileo: the iphoneos-arm64 .deb from the Procursus 1900 repo or github.com/Sileo/Sileo releases.
# phone-tools.tar: the phone-tools CI artifact (bluetar; the phone has no tar or mkdir).
# Needs zstd here. No terminal password is set (NO_PASSWORD_PROMPT); `passwd mobile` later.
# Safe to run again: the bootstrap only unpacks if /var/jb has no dpkg yet.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
tools="${1:?usage: jailbreak.sh phone-tools.tar bootstrap.tar.zst sileo.deb}"
boot="${2:?bootstrap .tar.zst}"
sileo="${3:?sileo .deb}"
sh() { python3 "$here/bluesh.py" "$@"; }
JBENV="/var/jb/usr/bin/env PATH=/var/jb/usr/bin:/var/jb/bin:/var/jb/usr/sbin:/var/jb/sbin:/usr/bin:/bin:/usr/sbin:/sbin NO_PASSWORD_PROMPT=1"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
tar -xf "$tools" -C "$tmp" ./usr/local/bin/bluetar
sh put "$tmp/usr/local/bin/bluetar" /usr/local/bin/bluetar 755

if sh run /usr/local/bin/bluels /var/jb/usr/bin/dpkg 2>&1 | grep -q "No such file"; then
	echo "== bootstrap: decompressing"
	zstd -dcq "$boot" > "$tmp/bootstrap.tar"
	echo "== bootstrap: copying $(( $(stat -c %s "$tmp/bootstrap.tar") / 1048576 )) MB to the phone"
	sh put "$tmp/bootstrap.tar" /private/var/tmp/bootstrap.tar 644
	echo "== bootstrap: unpacking to /var/jb"
	sh run -t 600 /usr/local/bin/bluetar /private/var/tmp/bootstrap.tar /
	sh run -t 60 /var/jb/usr/bin/rm -f /private/var/tmp/bootstrap.tar
	echo "== bootstrap: prep_bootstrap.sh"
	sh run -t 600 $JBENV /var/jb/bin/sh /var/jb/prep_bootstrap.sh
else
	echo "== bootstrap: already there"
fi

echo "== Sileo"
sh put "$sileo" /private/var/tmp/sileo.deb 644
sh run -t 600 $JBENV /var/jb/usr/bin/dpkg -i /private/var/tmp/sileo.deb
sh run -t 60 /var/jb/usr/bin/rm -f /private/var/tmp/sileo.deb
echo "== home screen icon (uicache)"
sh run -t 300 $JBENV /var/jb/usr/bin/uicache -p /var/jb/Applications/Sileo.app
# leftovers of an earlier attempt that tried the bootstrap's own tar (harmless if absent)
sh run -t 60 /var/jb/usr/bin/rm -f /usr/lib/libiosexec.1.dylib /usr/lib/libintl.8.dylib /private/var/tmp/jbtar
echo "done"
