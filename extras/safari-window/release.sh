#!/bin/zsh
# Build and validate the direct-download beta using a stored notarytool profile.
set -eu
cd "${0:A:h}"
profile="${1:?Usage: release.sh keychain-profile new-output-directory}"
out="${2:A}"
[[ -n "${2:-}" && ! -e "$out" ]] || { print -u2 "Choose a new output directory."; exit 1; }
mkdir -p "$out"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
app="$work/Minimalism for Safari.app"
version=$(plutil -extract CFBundleShortVersionString raw Info.plist)
dmg="$work/Minimalism-for-Safari-$version.dmg"
submit() {
    local receipt="$out/$2.json"
    xcrun notarytool submit "$1" --keychain-profile "$profile" --wait --output-format json > "$receipt"
    local submission=$(plutil -extract id raw "$receipt")
    xcrun notarytool log "$submission" --keychain-profile "$profile" "$out/$2-log.json"
    [[ "$(plutil -extract status raw "$receipt")" == Accepted ]]
}
./build.sh "$app"
for check in onboarding mapping hover; do "$app/Contents/MacOS/SafariWindow" "--self-test-$check"; done
ditto -c -k --keepParent "$app" "$work/app.zip"
submit "$work/app.zip" app
xcrun stapler staple "$app"
xcrun stapler validate "$app"
./package.sh "$app" "$dmg"
codesign --sign 'Developer ID Application: Ramine Darabiha (52WM463HR2)' --timestamp "$dmg"
submit "$dmg" dmg
xcrun stapler staple "$dmg"
xcrun stapler validate "$dmg"
spctl --assess --type open --context context:primary-signature "$dmg"
mv "$dmg" "$out/"
(cd "$out" && shasum -a 256 "${dmg:t}" > SHA256SUMS)
