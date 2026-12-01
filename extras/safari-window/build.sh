#!/bin/zsh
set -eu
cd "${0:h}"
OUT="${1:-/Applications/Fullscreen Window for Safari.app}"
[[ ! -e "$OUT" ]] || { print -u2 "Output already exists: $OUT (choose a new output path)"; exit 1; }
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
clang -fobjc-arc -c VirtualDisplay.m -o "$TMP/VirtualDisplay.o"
swiftc -O -import-objc-header VirtualDisplay.h SafariWindow.swift SafariHover.swift TabPreview.swift VisualChrome.swift main.swift "$TMP/VirtualDisplay.o" -framework Cocoa -framework ScreenCaptureKit -framework CoreGraphics -o "$TMP/SafariWindow"
mkdir -p "$OUT/Contents/MacOS"
cp "$TMP/SafariWindow" "$OUT/Contents/MacOS/SafariWindow"
cp Info.plist "$OUT/Contents/Info.plist"
/usr/bin/codesign --force --sign "Developer ID Application: Ramine Darabiha (52WM463HR2)" --identifier local.toggle-sidebar.safari-viewer "$OUT"
print "Built: $OUT"
