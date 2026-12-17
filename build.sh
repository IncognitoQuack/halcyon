#!/bin/zsh
# Builds Halcyon.app. Needs Rust and Apple's Command Line Tools; full Xcode is not required.
# ./build.sh           release build       ./build.sh debug      with fault rehearsal
# UNIVERSAL=1 ./build.sh   for Apple silicon and Intel
set -euo pipefail
cd "${0:A:h}"
OUT="${BUILD_DIR:-$PWD/build}"
# Put together in a temporary folder and copied over at the end, so a failed build never harms a good one.
STAGE="$(mktemp -d)"; trap 'rm -rf "$STAGE"' EXIT; APP="$STAGE/Halcyon.app"
export MACOSX_DEPLOYMENT_TARGET=14.0
SDKS=(/Library/Developer/CommandLineTools/SDKs/MacOSX26*.sdk(N)); SDK="${SDKS[-1]:-$(xcrun --show-sdk-path)}"
# Keep the builder's own folder names out of the app.
export RUSTFLAGS="--remap-path-prefix=$HOME=~ --remap-path-prefix=$PWD=halcyon"
ARCHS=($(uname -m)); [[ -n "${UNIVERSAL:-}" ]] && ARCHS=(arm64 x86_64)
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
FLAGS=(-O -whole-module-optimization); [[ "${1:-}" == debug ]] && FLAGS=(-Onone -D DEBUG)
PARTS=()
for A in $ARCHS; do
  T="${A/arm64/aarch64}-apple-darwin"
  (cd core && cargo build --release --locked --quiet --target "$T")
  swiftc $FLAGS -swift-version 5 -sdk "$SDK" -target "$A-apple-macosx14.0" -module-name Halcyon mac/Sources/*.swift "core/target/$T/release/libhalcyon_core.a" -o "$STAGE/$A"
  PARTS+=("$STAGE/$A")
done
lipo -create $PARTS -output "$APP/Contents/MacOS/Halcyon"
ICON="$OUT/icon"; mkdir -p "$ICON"
if [[ ! -f "$ICON/AppIcon.icns" || mac/icon.swift -nt "$ICON/AppIcon.icns" ]]; then
  swiftc -swift-version 5 -sdk "$SDK" mac/icon.swift -o "$ICON/draw" && "$ICON/draw" "$ICON/AppIcon.iconset" && iconutil -c icns "$ICON/AppIcon.iconset" -o "$ICON/AppIcon.icns"
fi
cp "$ICON/AppIcon.icns" "$APP/Contents/Resources/"
cp mac/Resources/* "$APP/Contents/Resources/"
cp mac/Info.plist "$APP/Contents/Info.plist"
codesign --force --sign "${SIGN_ID:--}" --identifier local.halcyon.app "$APP"
mkdir -p "$OUT"; ditto "$APP" "$OUT/Halcyon.app"
codesign --verify "$OUT/Halcyon.app"
echo "$OUT/Halcyon.app"
