#!/bin/bash
# install-userland-linux.sh - put the ios-userland workflow's build into an iOS root image, on Linux.
#
#   tools/install-userland-linux.sh ROOT.img ios-userland.tar [OS.dmg]   (asks for the sudo password)
#
# ios-userland.tar (GitHub Actions, .github/workflows/ios-userland.yml) holds root paths:
#   usr/lib/bluegl.dylib, blueeagl.dylib, blueeagl-gl.dylib        GPU drawing for CoreAnimation
#   System/Library/Audio/Plug-Ins/HAL/RedwoodAudio.driver           sound (/dev/redwood-audio)
#   usr/local/bin/bluerun, bluesh, bluectl, bluels, blueps, ...     tests and the USB shell
# Always also: SpringBoard's Jindo feature flag off (no red status bar).
# Files go in as root:wheel, mode as in the tar. Then iosroot-tweaks.py --only audio (the
# Bluetooth HAL plug-in aside, VirtualAudio kept, no recorder server) and --only bluerun.
# With OS.dmg (the IPSW's OS volume, as for remigrate-linux.sh; needs apfs-fuse), Wi-Fi too:
# com.apple.wifid put back from the original launchd.plist (iosroot-tweaks.py removes jobs
# with "wifi" in the label) and configd's preferences.plist with a DHCP Wi-Fi service for en0
# (tools/configd-prefs.py; LOG.md 0173). Boot with bluewifi=6 bluewifi_step=4 bluewifi_watch=0
# and mkadt.py --wlan-fw.
# The image must not be in use (not mounted, not being written to the phone).
set -euo pipefail
cd "$(dirname "$0")/.."
[ $# = 2 ] || [ $# = 3 ] || { sed -n 2,18p "$0" >&2; exit 2; }
img=$(realpath "$1"); tarball=$(realpath "$2"); os=${3:+$(realpath "$3")}
[ -z "$os" ] || [ -f "$os" ] || { echo "no such file: $3" >&2; exit 1; }
[ -z "$os" ] || command -v apfs-fuse >/dev/null || { echo "Wi-Fi needs apfs-fuse" >&2; exit 1; }
[ -f "$img" ] && [ -f "$tarball" ] || { echo "no such file: $1 or $2" >&2; exit 1; }
tar -tf "$tarball" | grep -q 'usr/lib/blueeagl.dylib' || { echo "$2 is not an ios-userland.tar" >&2; exit 1; }

work=$(mktemp -d /tmp/userland.XXXXXX)
cleanup() {
	for m in "$work/root" "$work/os"; do
		# /proc/mounts, not mountpoint: a root-owned FUSE mount cannot be stat'ed by the user
		grep -qF " $m " /proc/mounts && { sudo umount "$m" || sudo fusermount -u "$m" || true; }
	done
	sudo rm -rf "$work"
}
trap cleanup EXIT
mkdir -p "$work/u" "$work/root" "$work/os"
tar -C "$work/u" -xf "$tarball"
sudo mount -t hfsplus -o loop,force,rw "$img" "$work/root"
sudo test -d "$work/root/System/Library/xpc" || { echo "$img is not an iOS root" >&2; exit 1; }

sudo rsync -rlt --chmod=Du=rwx,Dgo=rx --exclude SHA256SUMS-userland "$work/u/" "$work/root/"
(cd "$work/u" && find . -type f ! -name SHA256SUMS-userland) | while read -r f; do
	sudo chown 0:0 "$work/root/${f#./}"
done
# iosroot-tweaks.py installs the driver from audio/redwood-hal/out: give it this build's
mkdir -p audio/redwood-hal/out
rm -rf audio/redwood-hal/out/RedwoodAudio.driver
cp -R "$work/u/System/Library/Audio/Plug-Ins/HAL/RedwoodAudio.driver" audio/redwood-hal/out/
sudo python3 tools/iosroot-tweaks.py --only audio "$work/root"
sudo python3 tools/iosroot-tweaks.py --only bluerun "$work/root"
# The red "rdar:45025538" status bar: SpringBoard's Jindo flag off (docs/ios16-red-status-bar.md, fix B)
sudo install -d -o 0 -g 0 -m 755 "$work/root/private/var/preferences/FeatureFlags/Domain"
sudo install -o 0 -g 0 -m 644 tools/featureflags/SpringBoard.plist \
	"$work/root/private/var/preferences/FeatureFlags/Domain/SpringBoard.plist"
echo "status bar: Jindo flag off"

if [ -n "$os" ]; then
	# apfs-fuse only parses UDIF when the name ends in .dmg
	ln -s "$os" "$work/os.dmg"
	sudo "$(command -v apfs-fuse)" "$work/os.dmg" "$work/os"
	orig=$work/os/root/System/Library/xpc/launchd.plist
	sudo test -f "$orig" || { echo "no System/Library/xpc/launchd.plist in $os (not the OS volume?)" >&2; exit 1; }
	sudo python3 tools/launchd-restore.py "$work/root" "$orig" com.apple.wifid
	prefs=$work/root/private/var/preferences/SystemConfiguration/preferences.plist
	sudo mkdir -p "$(dirname "$prefs")"
	sudo test -f "$prefs" && sudo cp -p "$prefs" "$prefs.before-wifi"
	python3 tools/configd-prefs.py "$work/prefs.plist"
	sudo install -o 0 -g 0 -m 644 "$work/prefs.plist" "$prefs"
	echo "Wi-Fi: com.apple.wifid back, configd preferences.plist with a DHCP Wi-Fi service"
fi

echo "checking what landed:"
(cd "$work/u" && find . -type f ! -name SHA256SUMS-userland -exec sha256sum {} + | sed 's|  \./|  |') > "$work/want"
(cd "$work/root" && sudo sha256sum $(cut -c67- "$work/want")) > "$work/got"
if diff -q "$work/want" "$work/got" > /dev/null; then
	echo "all $(wc -l < "$work/want") files match"
else
	diff "$work/want" "$work/got" >&2; exit 1
fi
sudo ls -l "$work/root/usr/lib/"blue*.dylib "$work/root/usr/local/bin/" | sed 's/^/  /'
sync
echo "done: $img"
