#!/bin/zsh
set -eu
cd "${0:h}"
OUT="${1:-/Applications/Fullscreen Window for Safari.app}"
[[ ! -e "$OUT" ]] || { print -u2 "Output already exists: $OUT (choose a new output path)"; exit 1; }
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
clang -fobjc-arc -c VirtualDisplay.m -o "$TMP/VirtualDisplay.o"
swiftc -O -import-objc-header VirtualDisplay.h SafariWindow.swift SafariHover.swift main.swift "$TMP/VirtualDisplay.o" -framework Cocoa -framework ScreenCaptureKit -framework CoreGraphics -o "$TMP/SafariWindow"
mkdir -p "$OUT/Contents/MacOS"
cp "$TMP/SafariWindow" "$OUT/Contents/MacOS/SafariWindow"
cp Info.plist "$OUT/Contents/Info.plist"
SIGN_IDENTITY="${SAFARI_WINDOW_SIGN_IDENTITY:-}"
if [[ -z "$SIGN_IDENTITY" ]]; then
  SIGN_IDENTITY=$(python3 - <<'SIGNING'
import re, subprocess
r = subprocess.run(['security', 'find-identity', '-v', '-p', 'codesigning'], capture_output=True, text=True, timeout=10)
identities = re.findall(r'\b([0-9A-F]{40}) "Developer ID Application:[^"]+"', r.stdout)
print(identities[0] if len(identities) == 1 else '-')
SIGNING
)
fi
codesign --force --sign "$SIGN_IDENTITY" --identifier local.toggle-sidebar.safari-viewer "$OUT"
print "Built: $OUT"
