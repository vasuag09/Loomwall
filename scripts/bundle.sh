#!/usr/bin/env bash
# Builds Loomwall.app into ./build using only the Swift toolchain
# (Xcode or the Command Line Tools). Ad-hoc signed, so it runs locally.
set -euo pipefail

APP="Loomwall"
cd "$(dirname "$0")/.."

swift build -c release
BIN_DIR="$(swift build -c release --show-bin-path)"

OUT="build/$APP.app"
rm -rf "$OUT"
mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Resources"
cp "$BIN_DIR/$APP" "$OUT/Contents/MacOS/$APP"
cp Support/Info.plist "$OUT/Contents/Info.plist"

codesign --force --sign - "$OUT"

echo "Built $OUT"
echo "Run it with: open $OUT"
