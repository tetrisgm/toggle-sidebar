# Minimalism for Safari — Mac App Store target

Open `Minimalism for Safari/Minimalism for Safari.xcodeproj` in Xcode 27. The macOS host and embedded Safari Web Extension both use App Sandbox. The extension asks Safari to move an existing tab to a popup window. Select the toolbar action or press Control–Shift–M to toggle the current tab. Returning uses the originating window if it is still available. Safari controls native window chrome.

This target is independent of the direct-download viewer. It has no virtual display, capture stream, input forwarding or Accessibility permission. It offers manual, per-tab compact windows. Automatic adoption of Safari windows and the viewer’s custom hover bars are features of the direct-download build.

## Verification and distribution

Run `node tests/window-routing.cjs` from this folder to exercise tab identity and restore routing with simulated Safari APIs. For a real Safari check, open the signed host, open Safari Settings from the host and enable the extension for a test profile. Use a disposable tab containing an unfinished form. Toggle compact mode and back, check the form contents and repeat with the original window closed.

For TestFlight, select the host scheme and archive for generic macOS. Use the team’s Store distribution credentials and provisioning profiles for both the host and extension. Validate the archive in Xcode Organizer before uploading to App Store Connect. External testing is subject to Beta App Review.

[Apple’s Safari web extension distribution documentation](https://developer.apple.com/documentation/safariservices/running-your-safari-web-extension)
