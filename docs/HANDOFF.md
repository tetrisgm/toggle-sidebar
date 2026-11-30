# Current work

Safari Window is installed at `/Applications/Safari Window.app`. The standalone preview now includes
a guided permission setup, draggable app icon, automatic continuation after approval, and a DMG packager.
See [build and packaging instructions](../extras/safari-window/README.md). Onboarding checks, mapping,
hover intent, signature verification and mounted DMG contents pass. The DMG is not notarized.

Native hover controls remain experimental: the earlier real-Safari integration check did not pass.
Foreground capture and viewport resizing had passed before those controls were added; input forwarding
was reported working by the user. Do not describe the full viewer as production-ready.

Next: run the documented `--verify-session` check with the installed app foregrounded, resolve native
hover failures, and physically test toolbar reveal, resizing and restoration. Permission approval stays
with the user; no privacy settings were edited or reset. Public distribution still needs notarization.
