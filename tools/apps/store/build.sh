#!/bin/bash
# Build BlueStore.app (the app store on the phone) for iOS 16 arm64, ad-hoc signed with store.ent.
#   tools/apps/store/build.sh   -> tools/apps/store/out/BlueStore.app and out/BlueStore.ipa
set -euo pipefail
cd "$(dirname "$0")"
B=../../bluerun
A=out/Payload/BlueStore.app
rm -rf out
mkdir -p "$A"
xcrun --sdk iphoneos clang -arch arm64 -mios-version-min=16.0 -O2 -Wall -fobjc-arc -I"$B" \
	-framework UIKit -framework Foundation -framework QuartzCore -lz \
	-o "$A/BlueStore" main.m "$B/blueinstall_core.m" "$B/bluezip.c"
plutil -convert binary1 -o "$A/Info.plist" Info.plist
python3 -c 'import json,sys; json.load(open("catalog.json"))'
cp catalog.json "$A/"
printf 'APPL????' > "$A/PkgInfo"
python3 icon.py "$A/AppIcon60x60@2x.png" 120 && python3 icon.py "$A/AppIcon60x60@3x.png" 180
codesign -s - -f --entitlements store.ent --generate-entitlement-der "$A"
codesign -d -v "$A" 2>&1 | grep -E '^(Identifier|Format|Signature)'
(cd out && COPYFILE_DISABLE=1 zip -qry BlueStore.ipa Payload)
shasum -a 256 out/BlueStore.ipa > out/SHA256SUMS
ls -la out
