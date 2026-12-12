#!/bin/bash
# Build BlueInstaller.app (sideloading on the phone) for iOS 16 arm64, ad-hoc signed with installer.ent.
#   tools/apps/installer/build.sh   -> tools/apps/installer/out/BlueInstaller.app and out/BlueInstaller.ipa
set -euo pipefail
cd "$(dirname "$0")"
B=../../bluerun
A=out/Payload/BlueInstaller.app
rm -rf out
mkdir -p "$A"
xcrun --sdk iphoneos clang -arch arm64 -mios-version-min=16.0 -O2 -Wall -fobjc-arc -I"$B" \
	-framework UIKit -framework Foundation -framework UniformTypeIdentifiers -lz \
	-o "$A/BlueInstaller" main.m "$B/blueinstall_core.m" "$B/bluezip.c"
plutil -convert binary1 -o "$A/Info.plist" Info.plist
printf 'APPL????' > "$A/PkgInfo"
python3 icon.py "$A/AppIcon60x60@2x.png" 120 && python3 icon.py "$A/AppIcon60x60@3x.png" 180
codesign -s - -f --entitlements installer.ent --generate-entitlement-der "$A"
codesign -d -v "$A" 2>&1 | grep -E '^(Identifier|Format|Signature)'
(cd out && COPYFILE_DISABLE=1 zip -qry BlueInstaller.ipa Payload)
cp -R "$A" out/BlueInstaller.app
ls -la out
