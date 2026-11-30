# Current work

Safari's standalone full-screen viewer prototype is in [extras/safari-window](../extras/safari-window/README.md).
The installed app is `/Applications/Safari Window.app`, signed using the existing Developer ID and using
bundle identifier `local.toggle-sidebar.safari-viewer`. Both permissions are recognised; their buttons hide.

Confirmed: temporary display arrangement, Safari placement and full-screen geometry, actual captured page
inside the borderless viewer, and user-reported input forwarding. Setup accommodates Safari’s normal minimum size, then the virtual display follows the viewer’s logical
size with 2× Retina backing. Native checks passed at 1200×800 and 1000×700, including Safari’s actual window
bounds; resizing now reflows the page instead of scaling a larger desktop.

Next: check toolbar hover reveal, tab-hover integration, input edge cases and full restoration. Existing
edge-sidebar does not yet operate through this viewer. Runtime diagnostics: `~/Library/Logs/safari-window.log`.
