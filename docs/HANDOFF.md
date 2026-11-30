# Current work

Safari's standalone full-screen viewer prototype is in [extras/safari-window](../extras/safari-window/README.md).
It has been built locally and opened for manual permission approval and interaction testing.

Blocker: Screen Recording and Accessibility approvals must be made by the user. Capture and physical
input forwarding remain unverified. The permission buttons request access and deep-link to System Settings.

Next: validate capture, top-toolbar reveal, clicking, scrolling, typing and the Command–period restoration
path before integrating the existing hover-tab behavior. Build and coordinate/display-lifecycle checks
are described in the prototype README.

The first interactive attempt entered full screen on a physical monitor and showed an empty viewer.
Placement now resizes before moving, verifies window/display geometry, and waits for a rendered frame.
The local app uses the existing Developer ID identity to keep permission approvals stable across builds.
Awaiting fresh approval and a retry of this corrected build. Runtime diagnostics: `~/Library/Logs/safari-window.log`.
