#!/bin/zsh
# Package an already-built app. This never publishes or changes permission settings.
set -eu
APP="${1:?Usage: package.sh /path/to/Minimalism for Safari.app /path/to/output.dmg}"
OUT="${2:?Choose a new output .dmg path}"
[[ -d "$APP/Contents/MacOS" ]] || { print -u2 'App bundle missing'; exit 1; }
[[ ! -e "$OUT" ]] || { print -u2 "Output already exists: $OUT"; exit 1; }
codesign --verify --strict "$APP"
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
ditto "$APP" "$STAGE/Minimalism for Safari.app"
ln -s /Applications "$STAGE/Applications"
cat > "$STAGE/Install.txt" <<'HELP'
Minimalism for Safari — experimental preview

1. Drag Minimalism for Safari.app to Applications.
2. Open Minimalism for Safari from Applications.
3. Choose Get Started, then click each visible Enable button and approve the macOS permission request.
   If the app is missing from Settings, drag its icon from setup into the list,
   or click + and select Minimalism for Safari in Applications.
   If macOS asks whether Minimalism can control Safari, choose Allow to enable tab switching.
   You can review this under System Settings → Privacy & Security → Automation.
4. Return to Minimalism for Safari. Setup continues when both permissions are ready.
   If macOS requests a relaunch, quit and reopen the app.

The menu-bar icon lets you show the window, switch the minimal window on or off, or turn off automatic launch into the viewer.
Command-period restores Safari. Command-Q restores Safari and quits.

This preview is signed locally, but is not a notarized public release.
It uses experimental virtual-display interfaces. See the project README for limits.
HELP
hdiutil create -quiet -volname 'Minimalism for Safari' -srcfolder "$STAGE" -format UDZO "$OUT"
print "Packaged: $OUT"
