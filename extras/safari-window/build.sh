#!/bin/zsh
set -eu
cd "${0:h}"
OUT="${1:-/Applications/Minimalism for Safari.app}"
[[ ! -e "$OUT" ]] || { print -u2 "Output already exists: $OUT (choose a new output path)"; exit 1; }
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
for arch in arm64 x86_64; do
    target="$arch-apple-macos14.0"
    clang -target "$target" -fobjc-arc -c VirtualDisplay.m -o "$TMP/$arch.o"
    swiftc -target "$target" -O -import-objc-header VirtualDisplay.h SafariWindow.swift SafariHover.swift TabPreview.swift VisualChrome.swift main.swift "$TMP/$arch.o" -framework Cocoa -framework ScreenCaptureKit -framework CoreGraphics -o "$TMP/$arch"
done
mkdir -p "$OUT/Contents/MacOS"
lipo -create "$TMP/arm64" "$TMP/x86_64" -output "$OUT/Contents/MacOS/SafariWindow"
cp Info.plist "$OUT/Contents/Info.plist"
/usr/bin/codesign --force --options runtime --timestamp --entitlements DeveloperID.entitlements --sign "Developer ID Application: Ramine Darabiha (52WM463HR2)" --identifier local.toggle-sidebar.safari-viewer "$OUT"
print "Built: $OUT"
