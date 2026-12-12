#!/bin/bash
# Sideload apps onto the running phone over the USB link (bluesh), from Linux or a Mac.
#
#   tools/sideload.sh setup ios-userland.tar   copy blueinstall + bluemis.dylib from the CI artifact onto the phone
#   tools/sideload.sh APP.ipa                  install (an installed copy with the same id is replaced; its data is lost)
#   tools/sideload.sh -u BUNDLE.ID             uninstall
#
# Needs: the phone booted with blueapps=1 and bluesh (sweetusb=2 bluerun=/usr/local/bin/bluesh
# bluerun_after=launchd bluerun_timeout=36000), and the host's USB Ethernet at 192.168.7.1/24.
# App Store apps are FairPlay-encrypted and are refused; use decrypted IPAs or your own builds.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
sh() { python3 "$here/bluesh.py" "$@"; }

case "${1:-}" in
setup)
	tar="${2:?usage: sideload.sh setup ios-userland.tar}"
	tmp="$(mktemp -d)"
	trap 'rm -rf "$tmp"' EXIT
	tar -xf "$tar" -C "$tmp" ./usr/local/bin/blueinstall ./usr/lib/bluemis.dylib 2>/dev/null ||
		tar -xf "$tar" -C "$tmp" usr/local/bin/blueinstall usr/lib/bluemis.dylib
	sh put "$tmp/usr/local/bin/blueinstall" /usr/local/bin/blueinstall 755
	sh put "$tmp/usr/lib/bluemis.dylib" /usr/lib/bluemis.dylib 755
	echo "done; boot with blueapps=1 (installd loads bluemis at its start)"
	;;
-u)
	sh run -t 120 /usr/local/bin/blueinstall -u "${2:?bundle id}"
	;;
""|-h|--help)
	sed -n 2,12p "$0"
	;;
*)
	ipa="$1"
	[ -f "$ipa" ] || { echo "no such file: $ipa"; exit 1; }
	remote="/private/var/tmp/sideload-$$.ipa"
	echo "copying $(basename "$ipa") ($(( $(stat -c %s "$ipa" 2>/dev/null || stat -f %z "$ipa") / 1048576 )) MB)..."
	sh put "$ipa" "$remote" 644
	exec python3 "$here/bluesh.py" run -t 900 /usr/local/bin/blueinstall -r "$remote"
	;;
esac
