#!/bin/bash
# install-userland-linux.sh - put the ios-userland workflow's build into an iOS root image, on Linux.
#
#   tools/install-userland-linux.sh ROOT.img ios-userland.tar     (asks for the sudo password)
#
# ios-userland.tar (GitHub Actions, .github/workflows/ios-userland.yml) holds root paths:
#   usr/lib/bluegl.dylib, blueeagl.dylib, blueeagl-gl.dylib        GPU drawing for CoreAnimation
#   System/Library/Audio/Plug-Ins/HAL/RedwoodAudio.driver           sound (/dev/redwood-audio)
#   usr/local/bin/bluerun, bluesh, bluectl, bluels, blueps, ...     tests and the USB shell
# Files go in as root:wheel, mode as in the tar. Then iosroot-tweaks.py --only audio (the
# Bluetooth HAL plug-in aside, VirtualAudio kept, no recorder server) and --only bluerun.
# The image must not be in use (not mounted, not being written to the phone).
set -euo pipefail
cd "$(dirname "$0")/.."
[ $# = 2 ] || { sed -n 2,12p "$0" >&2; exit 2; }
img=$(realpath "$1"); tarball=$(realpath "$2")
[ -f "$img" ] && [ -f "$tarball" ] || { echo "no such file: $1 or $2" >&2; exit 1; }
tar -tf "$tarball" | grep -q 'usr/lib/blueeagl.dylib' || { echo "$2 is not an ios-userland.tar" >&2; exit 1; }

work=$(mktemp -d /tmp/userland.XXXXXX)
cleanup() {
	grep -qF " $work/root " /proc/mounts && { sudo umount "$work/root" || true; }
	sudo rm -rf "$work"
}
trap cleanup EXIT
mkdir -p "$work/u" "$work/root"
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
