# Current work

The installed signed app is `/Applications/Safari Window.app`; source and build instructions are in
[extras/safari-window](../extras/safari-window/README.md). Native capture, Retina viewport resizing and
user-reported input forwarding were verified before this change.

Current changes add a native viewer hover controller for tab reveal, direct-event tab selection and top-edge
toolbar reveal; retain the app delegate explicitly; retry Safari window discovery with focused/main-window
fallbacks; and make failed developer checks exit without crash dialogs. Builds, hover-intent checks and
coordinate checks pass.

Blocker: real-Safari integration has not passed. Safari activation is rejected during background startup,
and Accessibility reads return -25204 or an AXApplication object instead of its browser window. The latest
build is open, awaiting the user's requested foreground Start click with `--verify-session` enabled. Do not
claim native hover is verified or push the changes until this check passes.

Next: inspect `~/Library/Logs/safari-window.log` after the foreground Start click, resolve any native hover
failure, then test toolbar reveal, viewport resizing and Safari restoration. Physical pointer testing is still
required. Privacy settings were not edited or reset; existing Developer ID signing preserves approval identity.
