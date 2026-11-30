#!/bin/zsh
set -eu
cd "${0:h}"
OUT="${1:-$HOME/Applications/Safari Window.app}"
[[ ! -e "$OUT" ]] || { print -u2 "Output already exists: $OUT (choose a new output path)"; exit 1; }
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
clang -fobjc-arc -c VirtualDisplay.m -o "$TMP/VirtualDisplay.o"
swiftc -O -import-objc-header VirtualDisplay.h SafariWindow.swift "$TMP/VirtualDisplay.o" -framework Cocoa -framework ScreenCaptureKit -framework CoreGraphics -o "$TMP/SafariWindow"
mkdir -p "$OUT/Contents/MacOS"
cp "$TMP/SafariWindow" "$OUT/Contents/MacOS/SafariWindow"
cp Info.plist "$OUT/Contents/Info.plist"
codesign --force --sign - --identifier local.toggle-sidebar.safari-window "$OUT"
print "Built: $OUT"
