# Current work

Safari's standalone full-screen viewer prototype is in [extras/safari-window](../extras/safari-window/README.md).
The local app is `/Applications/Safari Window.app`, version 0.2, signed using the existing Developer ID.
Its bundle identifier is `local.toggle-sidebar.safari-viewer` and its package type is APPL.

Blocker: user approval for Screen Recording and Accessibility. The Screen Recording button now uses
ScreenCaptureKit directly, before creating a display or moving Safari. The previous test identity had
stale signing requirements; the current request reaches TCC without that mismatch. No privacy database
was edited or reset.

Next: verify capture, toolbar reveal, clicking, scrolling, typing and Command–period restoration.
Placement is checked before and after full screen; capture must produce a rendered frame before the
viewer becomes borderless. Runtime diagnostics are in `~/Library/Logs/safari-window.log`.
Build and coordinate/display-lifecycle checks are in the prototype README.
