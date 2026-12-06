#!/bin/bash
# Builds "WiFi AP Picker.app" (universal: Apple Silicon + Intel) and zips it. Run on macOS with Xcode command line tools.
#   ./build.sh [version]
set -euo pipefail
cd "$(dirname "$0")"
VERSION="${1:-0.0.0}"
OUT=build
APP="$OUT/WiFi AP Picker.app"
rm -rf "$OUT"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

for arch in arm64 x86_64; do
  swiftc -O -target "$arch-apple-macos11.0" main.swift -o "$OUT/WiFiAPPicker-$arch"
done
lipo -create "$OUT/WiFiAPPicker-arm64" "$OUT/WiFiAPPicker-x86_64" -output "$APP/Contents/MacOS/WiFiAPPicker"

sed "s/__VERSION__/$VERSION/g" Info.plist > "$APP/Contents/Info.plist"

# App icon from the shared 1024 px PNG
ICONSET="$OUT/AppIcon.iconset"
mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z $s $s ../icons/app-1024.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  d=$((s * 2))
  sips -z $d $d ../icons/app-1024.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

# Ad-hoc signature (no Apple developer account): required to run on Apple Silicon and for the Location prompt
codesign --force --deep --sign - "$APP"

(cd "$OUT" && ditto -c -k --keepParent "WiFi AP Picker.app" "WiFi-AP-Picker-macOS.zip")
echo "Built $OUT/WiFi-AP-Picker-macOS.zip"
