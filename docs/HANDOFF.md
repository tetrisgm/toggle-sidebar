# Current work

Minimalism for Safari 0.4 has a signed, stapled direct-download beta for macOS 14 and later.
See the [release workflow and Store blockers](../extras/safari-window/README.md#direct-download-beta).
Clean-Mac onboarding and closing one live viewer while another continues rendering still need independent verification.

Native hover controls remain experimental: the earlier real-Safari integration check did not pass.
Foreground capture and viewport resizing had passed before those controls were added; input forwarding
was reported working by the user. Do not describe the full viewer as production-ready.

Next: run the documented `--verify-session` check with the installed app foregrounded, resolve native
hover failures, and physically test toolbar reveal, resizing and restoration. Permission approval stays
with the user; no privacy settings were edited or reset.
