#!/bin/zsh
# Package an already-built app. This never publishes or changes permission settings.
set -eu
APP="${1:?Usage: package.sh /path/to/Fullscreen Window for Safari.app /path/to/output.dmg}"
OUT="${2:?Choose a new output .dmg path}"
[[ -d "$APP/Contents/MacOS" ]] || { print -u2 'App bundle missing'; exit 1; }
[[ ! -e "$OUT" ]] || { print -u2 "Output already exists: $OUT"; exit 1; }
codesign --verify --strict "$APP"
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
ditto "$APP" "$STAGE/Fullscreen Window for Safari.app"
ln -s /Applications "$STAGE/Applications"
cat > "$STAGE/Install.txt" <<'HELP'
Fullscreen Window for Safari — experimental preview

1. Drag Fullscreen Window for Safari.app to Applications.
2. Open Fullscreen Window for Safari from Applications, then open a normal Safari window.
3. Click each Enable button and approve the macOS permission request.
   If the app is missing from Settings, drag its icon from setup into the list,
   or click + and select Fullscreen Window for Safari in Applications.
4. Return to Fullscreen Window for Safari. Setup continues when both permissions are ready.
   If macOS requests a relaunch, quit and reopen the app.

Command-period restores Safari. Command-Q restores Safari and quits.

This preview is signed locally, but is not a notarized public release.
It uses experimental virtual-display interfaces. See the project README for limits.
HELP
hdiutil create -quiet -volname 'Fullscreen Window for Safari' -srcfolder "$STAGE" -format UDZO "$OUT"
print "Packaged: $OUT"
