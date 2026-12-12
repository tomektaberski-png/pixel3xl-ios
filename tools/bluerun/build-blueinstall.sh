#!/bin/bash
# Builds out/blueinstall (sideloading: .ipa / .app into installd, see blueinstall.m).
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p out
xcrun --sdk iphoneos clang -arch arm64 -mios-version-min=16.0 -O2 -Wall -fobjc-arc \
	-framework Foundation -lz -o out/blueinstall blueinstall.m blueinstall_core.m bluezip.c
codesign -s - -f --entitlements blueinstall.ent out/blueinstall
codesign -d -v out/blueinstall 2>&1 | grep -E '^(Format|Signature)' | tr '\n' ' '; echo
