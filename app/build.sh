#!/bin/bash
# Builds Turnbox.app with the Xcode Command Line Tools and copies it to $1 (default /Applications).
set -euo pipefail
SRC="$(cd "$(dirname "$0")" && pwd)"
DEST="${1:-/Applications}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
OUT="$WORK/Turnbox.app"
mkdir -p "$OUT/Contents/MacOS"
xcrun swiftc -O -swift-version 5 -parse-as-library \
  -target "$(uname -m)-apple-macos15.0" \
  -framework AppKit -framework SwiftUI \
  "$SRC/Turnbox.swift" -o "$OUT/Contents/MacOS/Turnbox"
cp "$SRC/Info.plist" "$OUT/Contents/Info.plist"
codesign --force --sign - "$OUT" >/dev/null 2>&1
mkdir -p "$DEST"
rm -rf "$DEST/Turnbox.app"
cp -R "$OUT" "$DEST/Turnbox.app"
echo "built $DEST/Turnbox.app"
