#!/bin/bash
# build-bluemetal.sh - the Metal frontend for iOS 16 arm64: out/bluemetal.dylib and the
# metal-triangle test. Runs on a Mac (GitHub's macos runners: .github/workflows/metal.yml).
#
#   build-bluemetal.sh ADRENOMETAL METAL2VULKAN
#
# ADRENOMETAL   a checkout of UniXNU/AdrenoMetal (MIT): the Objective-C++ frontend
#               (NativeBridgeMetalFrontend.mm) and the Rust bridge (bridge/*.rs) over
# METAL2VULKAN  a checkout of UniXNU/metal2vulkan at the commit AdrenoMetal targets
#               (GPL-2.0-or-later OR LGPL-3.0-or-later); its bridge/patches are applied here.
#
# The bridge is a Rust staticlib (metal2vulkan's runtime behind a C ABI) linked with the
# frontend into one dylib. Turnip is not linked: the frontend opens /usr/lib/bluevk.dylib
# (gpu/mesa-ios, VK=1) as its Vulkan "loader" at run time.
#
# Needs: Xcode with the iOS SDK and the Metal toolchain, rustup, llvm-as (LLVM 21 or newer;
# LLVM_AS overrides). Output: gpu/metal/out/{bluemetal.dylib,metal-triangle,shaders.metallib}.
set -euo pipefail
H=$(cd "$(dirname "$0")" && pwd)
AM=$(cd "$1" && pwd)
M2V=$(cd "$2" && pwd)
B=$H/build
O=$H/out
MIN=16.0
RUST=${RUST:-1.98.0}
mkdir -p "$B" "$O"
log() { echo "== $(date +%H:%M:%S) $*"; }

# ---- metal2vulkan + AdrenoMetal's runtime patches ----------------------------------------
if [ ! -f "$M2V/.bluemetal-patched" ]; then
	log "applying AdrenoMetal bridge/patches to metal2vulkan"
	for p in 0001-runtime-phase1-observation 0002-runtime-obs5-correlation-and-fusion \
		0003-runtime-opt-b1-dynamic-feedback-loop 0004-runtime-obs3-manifest-and-inv-im \
		0005-runtime-opt-fe-state-dedup 0006-runtime-opt-pf-pass-fusion 0007-runtime-opt-fb-inpass \
		0008-runtime-m4-6-safety-cpuprof-ic3 0009-runtime-m4-7-cpu-ic3-dontcare \
		0010-runtime-m4-8-impw-seed-skip-and-over-gpu-gen 0011-runtime-m4-8-obs3-fast-reject \
		0012-runtime-m6-wired-memory-reclaim 0013-runtime-m49-over-seed-audit-fixes \
		0014-runtime-m65-compact-descriptor-pool-and-slabs 0096-consumer-worker-start; do
		git -C "$M2V" apply "$AM/bridge/patches/$p.patch"
	done
	# ours, for the A630 (gpu/metal/patches)
	for p in "$H"/patches/*.patch; do
		git -C "$M2V" apply "$p"
	done
	touch "$M2V/.bluemetal-patched"
fi
# ours, to the frontend for iOS 16 (gpu/metal/frontend-patches)
if [ ! -f "$AM/.bluemetal-patched" ]; then
	for p in "$H"/frontend-patches/*.patch; do
		git -C "$AM" apply "$p"
	done
	touch "$AM/.bluemetal-patched"
fi
M2V_REV=$(git -C "$M2V" rev-parse HEAD)
AM_REV=$(git -C "$AM" rev-parse HEAD)

# ---- the AIR the bridge embeds (its self-test fixtures and two conversion kernels) -------
LLVM_AS=${LLVM_AS:-$(command -v llvm-as || echo "$(brew --prefix llvm)/bin/llvm-as")}
"$LLVM_AS" --version | head -2
"$LLVM_AS" -o "$B/runtime_examples.air" \
	"$M2V/crates/metal2vulkan-validation/fixtures/public/examples/runtime_examples.ll"
"$LLVM_AS" -o "$B/function_constant.air" \
	"$M2V/crates/metal2vulkan-validation/fixtures/public/kernel_function_constant_gate_fold.ll"
"$LLVM_AS" -o "$B/scanout_convert.air" "$AM/shaders/scanout_convert.ll"
"$LLVM_AS" -o "$B/ycbcr_convert.air" "$AM/shaders/ycbcr_convert.ll"

# ---- the Rust bridge: libadreno_metal_bridge.a --------------------------------------------
log "cargo (bridge, aarch64-apple-ios, Rust $RUST)"
cat > "$B/Cargo.toml" <<EOF
[package]
name = "adreno-metal-bridge"
version = "0.1.0"
edition = "2024"
[workspace]
[lib]
crate-type = ["staticlib"]
path = "$AM/bridge/NativeMetalBridge.rs"
[dependencies]
metal2vulkan = { path = "$M2V/crates/metal2vulkan", features = ["ash"] }
metal2vulkan-runtime = { path = "$M2V/crates/metal2vulkan-runtime" }
libc = "0.2"
sha2 = { version = "0.10", features = ["asm"] }
[profile.release]
panic = "unwind"
debug = 1
lto = "${LTO:-thin}"
codegen-units = ${CGU:-16}
EOF
# metal2vulkan's own lock file (where it has one) pins the dependencies both share
[ -f "$B/Cargo.lock" ] || [ ! -f "$M2V/Cargo.lock" ] || cp "$M2V/Cargo.lock" "$B/Cargo.lock"
RUNTIME_ID=$(printf '%s\n%s\n' "$M2V_REV" "$(cat "$AM"/bridge/patches/*.patch "$H"/patches/*.patch | shasum -a 256)" | shasum -a 256 | cut -c1-32)
(
	cd "$B"
	export IPHONEOS_DEPLOYMENT_TARGET=$MIN NMB_COMPONENT_ID=$AM_REV NMB_RUNTIME_ID=$RUNTIME_ID \
		NMB_FIXTURE_AIR=$B/runtime_examples.air NMB_FC_AIR=$B/function_constant.air \
		NMB_SCANOUT_AIR=$B/scanout_convert.air NMB_YCBCR_AIR=$B/ycbcr_convert.air
	cargo "+$RUST" build --release --target aarch64-apple-ios --target-dir "$B/target"
)
BRIDGE=$B/target/aarch64-apple-ios/release/libadreno_metal_bridge.a
ls -la "$BRIDGE"

# ---- the frontend + bridge: bluemetal.dylib ----------------------------------------------
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
CXX=(xcrun --sdk iphoneos clang++ -target arm64-apple-ios$MIN -isysroot "$SDK")
log "frontend (NativeBridgeMetalFrontend.mm)"
"${CXX[@]}" -O2 -g -std=c++17 -fobjc-arc -Wno-deprecated-declarations -Wno-unguarded-availability-new \
	-DNATIVE_METAL_BUILD_ID="\"$AM_REV\"" -I "$AM" -I "$AM/bridge" \
	-x objective-c++ -c "$AM/NativeBridgeMetalFrontend.mm" -o "$B/frontend.o" 2>&1 | tee "$B/frontend.log" | tail -60
[ -f "$B/frontend.o" ]
log "link bluemetal.dylib"
"${CXX[@]}" -dynamiclib -install_name /usr/lib/bluemetal.dylib "$B/frontend.o" "$BRIDGE" \
	-Wl,-dead_strip -lobjc -lc++ -framework Foundation -framework Metal -framework IOSurface \
	-framework CoreFoundation -o "$O/bluemetal-unstripped.dylib"
xcrun strip -x -o "$O/bluemetal.dylib" "$O/bluemetal-unstripped.dylib"
codesign -f -s - "$O/bluemetal.dylib"

# ---- the test: metal-triangle with its metallib built in ---------------------------------
log "shaders.metallib"
xcrun -sdk iphoneos metal -std=ios-metal2.4 -mios-version-min=$MIN -c "$H/test/metal-triangle.metal" -o "$B/shaders.air"
xcrun -sdk iphoneos metallib "$B/shaders.air" -o "$O/shaders.metallib"
(cd "$O" && xxd -i shaders.metallib) > "$B/metal_triangle_lib.h"
log "metal-triangle"
"${CXX[@]}" -O2 -std=c++17 -fobjc-arc -I "$B" -x objective-c++ "$H/test/metal-triangle.mm" \
	-x none "$O/bluemetal-unstripped.dylib" -framework Foundation -framework Metal -o "$O/metal-triangle"
codesign -f -s - "$O/metal-triangle"
log "metal-register"
"${CXX[@]}" -O2 -std=c++17 -fobjc-arc -x objective-c++ "$H/test/metal-register.mm" \
	-x none "$O/bluemetal-unstripped.dylib" -framework Foundation -framework Metal -o "$O/metal-register"
codesign -f -s - "$O/metal-register"

# ---- checks ------------------------------------------------------------------------------
xcrun vtool -show-build "$O/bluemetal.dylib" | grep -q "minos $MIN" || { echo "bluemetal.dylib: minos is not $MIN"; exit 1; }
echo "imports from outside libSystem/libc++/libobjc/Foundation/Metal/IOSurface/CoreFoundation:"
xcrun dyldinfo -dylibs "$O/bluemetal.dylib" 2>/dev/null || xcrun otool -L "$O/bluemetal.dylib"
{
	echo "bluemetal for iOS arm64 (minos $MIN), $(date '+%Y-%m-%d %H:%M')"
	echo "AdrenoMetal $AM_REV, metal2vulkan $M2V_REV (+15 patches), runtime $RUNTIME_ID, Rust $RUST"
	for f in bluemetal.dylib bluemetal-unstripped.dylib metal-triangle metal-register shaders.metallib; do
		printf '%-28s %10d bytes\n' "$f" "$(stat -f %z "$O/$f")"
	done
} | tee "$O/sizes.txt"
log "done"
