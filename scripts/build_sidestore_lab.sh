#!/usr/bin/env bash
# Build a separate SideStore candidate. Never replace the embedded component.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
for tool in xcodebuild xcrun ldid make git python3; do
  command -v "$tool" >/dev/null || { echo "Missing macOS build tool: $tool" >&2; exit 1; }
done
xcodebuild -version
xcrun --sdk iphoneos --show-sdk-version
mkdir -p build
lab=$(mktemp -d "$root/build/sidestore-lab.XXXXXXXX")
echo "SideStore work directory: $lab"
src="$lab/SideStore-patched"
bash SideStorePatches/apply_sidestore_patches.sh "$src"
git -C "$src" apply --unidiff-zero --check "$root/SideStorePatches/sidestore-quiet-host-profile.patch"
git -C "$src" apply --unidiff-zero "$root/SideStorePatches/sidestore-quiet-host-profile.patch"
python3 "$root/SideStorePatches/Quiet/prepare.py" "$src"
(
  cd "$src"
  # As in the upstream Ultimate build, exclude this alternate icon set.
  if [[ -d AltStore/Resources/Icons.xcassets/Modern ]]; then
    mv AltStore/Resources/Icons.xcassets/Modern "$lab/Modern"
  fi
  export MARKETING_VERSION='0.7.0-ultimate+6c257acf'
  NSUnbufferedIO=YES make -B build 2>&1 | tee "$lab/xcode.log" | tail -n 100 || {
    grep -m 35 'error:' "$lab/xcode.log" || true
    exit 1
  }
  make fakesign
  bash "$root/SideStorePatches/compile_localized_storyboards.sh" "$PWD" \
    "$PWD/SideStore.xcarchive/Products/Applications/SideStore.app"
  make ipa
)
python3 scripts/ss_source_check.py "$src/SideStore.ipa" --source "$src" > "$lab/comparison.json"
cat "$lab/comparison.json"
mkdir -p dist/ss-lab
cp "$lab/comparison.json" dist/ss-lab/
cp "$src/SideStore.ipa" dist/ss-lab/SideStore-Lab.ipa
(cd dist/ss-lab && shasum -a 256 SideStore-Lab.ipa > SHA256SUMS.txt)
