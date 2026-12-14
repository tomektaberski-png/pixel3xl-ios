#!/bin/bash
# The xnu workflow's steps as one script, for CI services other than GitHub Actions
# (codemagic.yaml). Same pins and patch order as .github/workflows/xnu.yml.
set -euo pipefail
export DXB_REPO="https://github.com/blacktop/darwin-xnu-build"
export DXB_SHA="663906528d1cd5ea8fde7de6f16de73db9511549"
export SWEET_REPO="https://github.com/dipa-studio/ios-sweet"
export SWEET_SHA="4c7cc91ea672b3ec539ad1d45f5c96784aa43f25"
export SWEET_LAST="0059"
export SWEET_EXTRA="0061 0064 0065 0067 0070"
export SAILFISH_REPO="https://github.com/joranv1/ios-sailfish"
export SAILFISH_SHA="ce637521bacc06fab5cc29cf144febee2fca9ff8"
export SAILFISH_PATCHES="0082 0086 0101 0104 0110 0139 0152 0153 0165"
export MACOS_VERSION="13.5"
export KERNEL_CONFIG="${KERNEL_CONFIG:-DEVELOPMENT}" MACHINE_CONFIG=SWEET

# fetch
git init -q dxb
git -C dxb fetch -q --depth 1 "$DXB_REPO" "$DXB_SHA"
git -C dxb checkout -q FETCH_HEAD
git init -q sweet
git -C sweet fetch -q --depth 1 "$SWEET_REPO" "$SWEET_SHA"
git -C sweet checkout -q FETCH_HEAD
: > patch-list.txt
for f in sweet/xnu/patches/*; do
  n=$(basename "$f"); num=${n%%-*}
  if [ "$num" \> "$SWEET_LAST" ] && ! echo " $SWEET_EXTRA " | grep -q " $num "; then continue; fi
  cp "$f" dxb/patches/
  case $n in *.patch) echo "$n" >> patch-list.txt ;; esac
done
for f in xnu/patches/*.sh; do cp "$f" dxb/patches/; done
for f in xnu/patches/0[1-8]*.patch; do
  cp "$f" dxb/patches/
  basename "$f" >> patch-list.txt
done
git init -q sailfish
git -C sailfish fetch -q --depth 1 "$SAILFISH_REPO" "$SAILFISH_SHA"
git -C sailfish checkout -q FETCH_HEAD
i=900  # after our patches (0100-0899)
for n in $SAILFISH_PATCHES; do
  f=$(ls sailfish/xnu/patches/$n-*.patch)
  dst="0${i}-sf-$(basename "$f")"
  cp "$f" "dxb/patches/$dst"
  echo "$dst" >> patch-list.txt
  i=$((i + 1))
done
for f in xnu/patches/099[0-9]-*.patch xnu/patches/1[0-9][0-9][0-9]-*.patch; do  # ours on top of sailfish's code (1000+ too)
  [ -e "$f" ] || continue
  cp "$f" dxb/patches/
  basename "$f" >> patch-list.txt
done
# libfirehose_kernel is built arm64e-only; the SWEET kernel is plain arm64
sed -i '' 's/ARCHS="x86_64 arm64e" VALID_ARCHS="x86_64 arm64e"/ARCHS="x86_64 arm64e arm64" VALID_ARCHS="x86_64 arm64e arm64"/' dxb/build.sh
grep -c 'VALID_ARCHS="x86_64 arm64e arm64"' dxb/build.sh
ls dxb/patches
cat patch-list.txt

# deps
need=; for f in jq gum bash cmake ninja; do
  command -v "$f" >/dev/null || need="$need $f"
done
echo "brew install:${need:- nothing}"; [ -z "$need" ] || brew install $need
command -v xcodes >/dev/null || { printf '#!/bin/sh\nexit 0\n' | sudo tee /usr/local/bin/xcodes >/dev/null; sudo chmod +x /usr/local/bin/xcodes; }
xcodebuild -version

# build
set +e; (cd dxb && bash build.sh) 2>&1 | tee build.log; st=${PIPESTATUS[0]}; set -e
if [ "$st" != 0 ]; then echo "=== compiler errors ==="; grep -n -B2 -A6 "error:" build.log | head -80; exit "$st"; fi

missing=0
while read -r p; do
  grep -q "Applying patch: .*/$p" build.log || { echo "NOT APPLIED: $p"; missing=1; }
done < patch-list.txt
mkdir -p out
cp -R dxb/fakeroot/System/Library/Kernels/. out/ 2>/dev/null || true
cp patch-list.txt build.log out/
(cd out && shasum -a 256 kernel.* > SHA256SUMS) || true
ls -la out
[ "$st" = 0 ] && [ "$missing" = 0 ]
