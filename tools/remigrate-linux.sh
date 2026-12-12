#!/bin/bash
# Linux version of tools/remigrate.sh: make iOS run its first-boot data
# migration again (registers the system apps, seeds the LaunchServices
# database; a root that never migrated stops at the Apple logo, LOG.md
# 2026-11-18) and put mobileassetd back. Changes ROOT.img in place (no copy:
# meant for a full re-flash afterwards, e.g. adb exec-in dd from recovery).
#
#   tools/remigrate-linux.sh ROOT.img OS.dmg      (asks for the sudo password)
#
# OS.dmg is the IPSW's OS volume (BuildManifest "OS", e.g. 087-86698-044.dmg
# for 20H392), read with apfs-fuse; the original launchd.plist and
# /private/var/staged_system_apps come from it.
set -euo pipefail
[ $# -eq 2 ] || { sed -n '2,12p' "$0"; exit 2; }
img=$(realpath "$1") os=$(realpath "$2")
cd "$(dirname "$0")/.."
for t in apfs-fuse rsync; do command -v $t >/dev/null || { echo "needs $t" >&2; exit 1; }; done
work=$(mktemp -d "${TMPDIR:-/tmp}/remigrate.XXXXXX")
cleanup() {
	for m in "$work/root" "$work/os"; do
		# /proc/mounts, not mountpoint: a root-owned FUSE mount cannot be stat'ed by the user
		grep -qF " $m " /proc/mounts && { sudo umount "$m" || sudo fusermount -u "$m" || true; }
	done
	rm -f "$work/os.dmg"; rmdir "$work/root" "$work/os" "$work" 2>/dev/null || true
}
trap cleanup EXIT
mkdir "$work/root" "$work/os"
# apfs-fuse only parses UDIF when the name ends in .dmg, and splits options on ','
ln -s "$os" "$work/os.dmg"
sudo "$(command -v apfs-fuse)" "$work/os.dmg" "$work/os"
orig=$work/os/root/System/Library/xpc/launchd.plist
staged=$work/os/root/private/var/staged_system_apps
sudo test -f "$orig" || { echo "no System/Library/xpc/launchd.plist in $os (not the OS volume?)" >&2; exit 1; }
sudo test -d "$staged" || { echo "no private/var/staged_system_apps in $os" >&2; exit 1; }
sudo mount -t hfsplus -o loop,force,rw "$img" "$work/root"
sudo test -d "$work/root/System/Library/xpc" || { echo "$img is not an iOS root" >&2; exit 1; }

sudo python3 tools/migration-reset.py "$work/root"
# the IPSW's removable system apps (a failed migration uses them up)
sudo rm -rf "$work/root/private/var/staged_system_apps"
sudo rsync -a --numeric-ids "$staged/" "$work/root/private/var/staged_system_apps/"
sudo chown -R 501:501 "$work/root/private/var/staged_system_apps"
echo "staged apps: $(sudo ls "$work/root/private/var/staged_system_apps" | wc -l)"
sudo python3 tools/iosroot-tweaks.py --only launchd "$work/root"
sudo python3 tools/launchd-restore.py "$work/root" "$orig" com.apple.mobileassetd
sudo python3 tools/iosroot-tweaks.py --only bluerun "$work/root"
# The red "rdar:45025538" status bar: SpringBoard's Jindo flag off (docs/ios16-red-status-bar.md, fix B)
sudo install -d -o 0 -g 0 -m 755 "$work/root/private/var/preferences/FeatureFlags/Domain"
sudo install -o 0 -g 0 -m 644 tools/featureflags/SpringBoard.plist \
	"$work/root/private/var/preferences/FeatureFlags/Domain/SpringBoard.plist"
echo "status bar: Jindo flag off"
sync
echo "done: $img (flash all of it to userdata again)"
