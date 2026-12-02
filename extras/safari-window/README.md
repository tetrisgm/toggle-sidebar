# Minimalism for Safari

Development moved to [tetrisgm/minimalism-for-safari](https://github.com/tetrisgm/minimalism-for-safari) (private repository). This directory preserves the public documentation and earlier source.

A page-only desktop window for Safari. Move to the top for the address bar or to the left for tabs. It creates a temporary
virtual display sized to fit the existing Safari window and the viewer’s proportions, moves a Safari window there, enters full screen, and streams
that display into a normal desktop window. Each Safari browser window you use gets its own viewer and temporary display.
Safari still has a full-screen Space on the virtual display; the physical displays stay on their desktops.

The installed app registers as a macOS login item. Use **Open at Login** in the menu bar to change that preference. If macOS requests approval, the same menu opens Login Items in System Settings. **Automatically Use with Safari** separately controls whether focusing a Safari window opens its viewer.

## Build and open

The packaged app targets macOS 14 or later on Intel and Apple silicon. Only the developer building it needs Xcode command line tools and the signing identity:

```sh
extras/safari-window/build.sh
open "/Applications/Minimalism for Safari.app"
```

The builder refuses to overwrite an existing app. Supply a new output path for another build:

```sh
extras/safari-window/build.sh "/tmp/Minimalism for Safari.app"
```

The builder signs with `Developer ID Application: Ramine Darabiha (52WM463HR2)` from the login keychain.
The signed prototype uses bundle identifier `local.toggle-sidebar.safari-viewer`; the earlier ad hoc
test identifier is retired because macOS retained stale signing requirements for it. Use the release command below to notarize a direct-download beta.

## Installable disk image

Package a fresh build with an Applications shortcut:

```sh
extras/safari-window/build.sh "/tmp/Minimalism for Safari Preview.app"
extras/safari-window/package.sh "/tmp/Minimalism for Safari Preview.app" "/tmp/Minimalism for Safari Preview.dmg"
```

Open the DMG, drag the app to Applications, and launch that installed copy. Setup disables
permission requests outside `/Applications` or the user's Applications folder to avoid granting
access to a temporary build. Select **Get Started** on the welcome screen. Setup explains both permissions and offers a draggable
app icon for Settings panes that accept app files; the + button is the fallback.
Completed permission buttons disappear. After clicking an Enable button, setup continues automatically
when both permissions are recognised. The app opens in its last position and opens your page in the minimal window by default.
The app polls permission state while foregrounded and checks again on returning from Settings.
It never grants access itself. A macOS-requested relaunch still requires reopening the app.

On first use, allow the Automation request to control Safari. To recover from a denial, enable Safari under Minimalism for Safari in System Settings → Privacy & Security → Automation and open the minimal window again.

## Direct-download beta

With a Developer ID signing identity and a working notarytool Keychain profile, run the following from the repository root. Supply a new output directory.

```sh
extras/safari-window/release.sh YOUR_KEYCHAIN_PROFILE "$HOME/Downloads/Minimalism-beta"
```

Share the DMG. The output directory also contains its SHA-256 checksum and Apple’s notarization receipts. The script builds for Intel and Apple silicon, tests onboarding and input mapping, staples the app and disk image, and assesses the image with Gatekeeper.

## TestFlight and the Mac App Store

The [sandboxed Safari extension target](store/README.md) uses Safari’s public window and tab APIs. It moves a live tab into a Safari-managed compact window. The virtual-display viewer described on this page remains a separate direct-download beta because of its undocumented CoreGraphics dependencies. [App Review Guidelines §§2.4.5 and 2.5.1](https://developer.apple.com/app-store/review/guidelines/)

## Try it

1. Open Minimalism for Safari. It uses the front Safari window or opens one if needed.
2. Select **Get Started**, then use **Enable Screen Recording** and **Enable Accessibility**.
   The buttons request access and open the relevant System Settings pane when needed. Approve access yourself;
   the app does not grant permissions or change security settings.
   Each permission button disappears after access is recognised, including when returning from Settings.
3. Setup continues after both approvals. If macOS requires a relaunch, quit and reopen Minimalism for Safari, to continue.
4. The same window becomes borderless. In the menu bar, **Use Minimal Window** switches the current session on or off. After setup, Minimalism stays in the menu bar without a Dock icon. **Automatically Use with Safari** opens the viewer when you switch to Safari. Turn it off for manual use. **Show Minimalism for Safari** brings the window back. Test clicking, typing, scrolling, and moving toward the top edge.
5. The viewer includes native hover controls: the left edge reveals a scrollable list of Safari tabs and slides the page to the right.
   The viewer clips the right edge until the list closes. Safari stays in Separate layout. It reads Safari’s reveal zone, delay and movement tolerance from `~/.config/edge-sidebar.json`
   (current defaults: 75 px, 40 ms and 8 px). Opening the list preserves the active tab. Move vertically to another row or click a row to switch tabs.
   Click **New Tab** below the last row to open and select a tab in the pinned window.
   Within 52 points of the top, the viewer reveals its window controls and Safari’s native tab row and address field.
   Moving below the controls or leaving the window hides both. The viewer crops the captured display and maps pointer input to the same region.
   After a reveal, resize or wake, the viewer checks the rendered window edges locally using text recognition and tab icon samples. Two matching observations can trigger one layout repair. The check logs only its outcome.
6. **Command–Option–drag** moves the viewer. Resize using its edges; Safari’s logical viewport follows the viewer so pages reflow at normal size.
   The viewer remembers its position and size across launches. If display reconfiguration fails, it tries to restore the last working size.
7. **Command–period** restores Safari and the setup controls. **Command–Q** restores Safari and quits.

The first normal-size Safari window in Accessibility window order is selected. Its original position
and size are remembered in memory. If “Always Show Toolbar in Full Screen” was checked, the app
turns it off for the session and restores it on exit. Setup errors and ordinary termination run the
same restoration path. The virtual display is owned by the process and disappears when it exits.
Startup verifies display arrangement, Safari's position before and after entering full screen, and
receipt of a rendered capture frame. A failed check restores Safari rather than opening an empty viewer.
Diagnostics without tab titles or page content are in `~/Library/Logs/safari-window.log`.

## What is verified

- The app compiles and its local signature verifies.
- A live virtual display can be created and removed; the original display set is restored.
- Coordinate mapping handles an offset display and letterboxing at the corners and centre.
- The initial native UI renders and hides permission buttons after access is granted.
- A real Safari window reaches full screen on the virtual display, and its page renders in the borderless viewer.
- Physical display origins are preserved during setup and restored when the viewer exits.
- Input forwarding was reported working by the user.
- Resizing the viewer from 1200 × 800 to 1000 × 700 changes both the virtual display and Safari’s full-screen
  window to those logical dimensions, with Retina backing scale 2, then restores 1200 × 800.

Native toolbar reveal on hover, individual input types, keyboard shortcuts, resizing, and full
restoration of a real Safari session still need further physical testing. Do not treat
this prototype as a verified replacement for normal Safari browsing.

## Prototype limits

- Uses unpublished CoreGraphics virtual-display interfaces. A macOS update may break them.
- Sends input directly to Safari's process without warping the system pointer. Some native controls
  may depend on the real pointer or focus and ignore these events; this is the main experiment.
- Setup briefly uses a larger virtual display to accommodate Safari’s normal window minimum size.
  After Safari enters full screen, the display switches to the viewer’s logical dimensions. It follows
  live resizing with coalesced updates and uses 2× backing resolution for Retina text. Sizes are limited
  to 640–4096 points wide and 480–4096 points high.
- The viewer has its own native hover controller because the desktop helper cannot track the hidden
  display through the viewer. Real-Safari verification of that controller is still pending.
- Command–Q and Command–period belong to the wrapper. Native trackpad pinch/swipe gestures, IME
  composition, cross-app drag and drop, and protected video capture are not implemented or verified.
- Force-killing the app removes the display but cannot run its explicit Safari restoration steps.
- App-specific UI lookup currently expects English Safari menu labels.

## Development checks

Use the executable inside a built app:

```sh
"/Applications/Minimalism for Safari.app/Contents/MacOS/SafariWindow" --self-test-onboarding
"/Applications/Minimalism for Safari.app/Contents/MacOS/SafariWindow" --self-test-hover
"/Applications/Minimalism for Safari.app/Contents/MacOS/SafariWindow" --self-test-address
"/Applications/Minimalism for Safari.app/Contents/MacOS/SafariWindow" --self-test-mapping
"/Applications/Minimalism for Safari.app/Contents/MacOS/SafariWindow" --self-test-display
```

The display check briefly adds a display, then verifies the original active-display IDs are restored.
Run it only when no other display configuration is changing.

With Safari in the background, run the installed executable with `--verify-isolated-geometry` to create a disposable page on a separate virtual display, force its window to shrink and check automatic recovery. The check addresses the new window by ID and closes its document on exit.

The private API declarations were checked against
[Chromium's virtual display tests](https://chromium.googlesource.com/chromium/src/+/HEAD/ui/display/mac/test/virtual_display_util_mac.mm).

For a bounded native integration check, launch the installed app with `--verify-session`. This mode pins Safari automatically:

```sh
open "/Applications/Minimalism for Safari.app" --args --verify-session
```

After capture starts, the check reveals and hides the top toolbar, expands the left tab column, selects a different tab,
restores the original selection, and reveals the top toolbar again. It checks Safari’s Separate layout on both top reveals. Results go to the diagnostic log. It does not prove physical pointer
or gesture behavior. A failed developer check exits with an error rather than deliberately opening a crash report.
