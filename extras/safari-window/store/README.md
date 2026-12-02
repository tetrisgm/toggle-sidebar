# Minimalism for Safari — Mac App Store target

Open `Minimalism for Safari/Minimalism for Safari.xcodeproj` in Xcode 27. The macOS host and embedded Safari Web Extension both use App Sandbox.

Open Minimalism from the Safari toolbar or press Control–Shift–M. On Safari 26, enter an address to open a fresh compact window. Your original tab stays open with its page state. On Safari 27, the toolbar can move a live tab and restore it to its originating window. The automatic compact-window setting applies to new, focused, single-tab windows on Safari versions with live-tab transfer.

Safari manages the window and its native chrome. On permitted HTTP and HTTPS pages, the left edge reveals tabs for that compact window. The top edge reveals navigation and an address field. Returning to regular Safari on version 26 opens a copy of the address. This edition uses Safari’s window APIs and requires no virtual display or screen capture.

## Verification and distribution

Run `node tests/window-routing.cjs` from this folder to exercise tab identity and restore routing with simulated Safari APIs. For a real Safari check, open the signed host, open Safari Settings from the host and enable the extension for a test profile. Use a disposable tab containing an unfinished form. Toggle compact mode and back, check the form contents and repeat with the original window closed.

For TestFlight, select the host scheme and archive for generic macOS. Using the signed-in Xcode account on this Mac, run `xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportOptionsPlist ExportOptions.plist -exportPath "$EXPORT_DIR" -allowProvisioningUpdates` from this folder. Xcode uses the team’s cloud-managed distribution signing through its account session. Leave the App Store Connect API key flags off this export. Validate the archive in Xcode Organizer before uploading to App Store Connect. External testing is subject to Beta App Review.

[Apple’s Safari web extension distribution documentation](https://developer.apple.com/documentation/safariservices/running-your-safari-web-extension)

## Public Mac App Store release

The [listing and App Review notes](APP-STORE.md) describe the Store edition. Use an App Store Connect macOS app record matching the host bundle ID, validate the distribution-signed build, and select the processed build for the macOS version under App Review. Before submission, verify the toolbar action and keyboard shortcut in current Safari with two disposable windows, an unsubmitted form, and a closed originating window. Supply screenshots from this extension and describe the Safari-managed compact window in the listing.

Use the [Store edition privacy policy](https://github.com/tetrisgm/toggle-sidebar/blob/main/extras/safari-window/store/PRIVACY.md) and [support page](https://github.com/tetrisgm/toggle-sidebar/issues). The extension saves window-routing information for the browser session and the automatic-mode preference locally. Review notes should explain how to enable the extension and exercise the compact-window action. [Apple’s archive validation and distribution workflow](https://developer.apple.com/documentation/xcode/distributing-your-app-for-beta-testing-and-releases/)

### Rust window routing

The extension runs its window-routing state machine locally in WebAssembly. JavaScript calls Safari's asynchronous extension APIs. The Swift host opens Safari Settings and reports the extension state. When changing the Rust source, install the target with `rustup target add wasm32-unknown-unknown`, run `./rust/build.sh`, and commit the bundled module. The routing tests load that same module.
