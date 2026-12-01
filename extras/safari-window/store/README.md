# Minimalism for Safari — Mac App Store target

Open `Minimalism for Safari/Minimalism for Safari.xcodeproj` in Xcode 27. The macOS host and embedded Safari Web Extension both use App Sandbox. The extension asks Safari to move an existing tab to a popup window. Select the toolbar action or press Control–Shift–M to toggle the current tab. Returning uses the originating window if it is still available. Safari controls native window chrome.

This target is independent of the direct-download viewer. It has no virtual display, capture stream, input forwarding or Accessibility permission. It offers manual, per-tab compact windows. On HTTP and HTTPS pages with website access, moving to the left edge reveals tabs in the compact window. The top edge reveals back, forward, reload, an editable website address, and a control to return to the regular Safari window. Safari controls extension access on built-in pages. New focused single-tab Safari windows automatically enter compact mode. Turn this off in the extension settings to use the toolbar action manually.

Safari 26 lacks live-tab transfer. On that version the toolbar opens an address form for starting a fresh compact window. Existing Safari windows stay in place.

## Verification and distribution

Run `node tests/window-routing.cjs` from this folder to exercise tab identity and restore routing with simulated Safari APIs. For a real Safari check, open the signed host, open Safari Settings from the host and enable the extension for a test profile. Use a disposable tab containing an unfinished form. Toggle compact mode and back, check the form contents and repeat with the original window closed.

For TestFlight, select the host scheme and archive for generic macOS. Use the team’s Store distribution credentials and provisioning profiles for both the host and extension. Validate the archive in Xcode Organizer before uploading to App Store Connect. External testing is subject to Beta App Review.

[Apple’s Safari web extension distribution documentation](https://developer.apple.com/documentation/safariservices/running-your-safari-web-extension)

## Public Mac App Store release

The release destination is the Mac App Store. Use an App Store Connect macOS app record matching the host bundle ID, validate the distribution-signed build, and select the processed build for the macOS version under App Review. Before submission, verify the toolbar action and keyboard shortcut in current Safari with two disposable windows, an unsubmitted form, and a closed originating window. Supply screenshots from this extension and describe the Safari-managed compact window in the listing.

Use the [Store edition privacy policy](https://github.com/tetrisgm/toggle-sidebar/blob/main/extras/safari-window/store/PRIVACY.md) and [support page](https://github.com/tetrisgm/toggle-sidebar/issues). The Store build saves only a window identifier and tab position locally for the browser session. Review notes should explain how to enable the extension and exercise the compact-window action. [Apple’s archive validation and distribution workflow](https://developer.apple.com/documentation/xcode/distributing-your-app-for-beta-testing-and-releases/)

### Rust window routing

The extension runs its window-routing state machine locally in WebAssembly. JavaScript calls Safari's asynchronous extension APIs. The Swift host opens Safari Settings and reports the extension state. When changing the Rust source, install the target with `rustup target add wasm32-unknown-unknown`, run `./rust/build.sh`, and commit the bundled module. The routing tests load that same module.
