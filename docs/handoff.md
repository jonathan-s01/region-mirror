# Handoff (2026-12-23)

## Current goal
Add the Bluetooth Low Energy fallback (spec section 5.2).

## Done
- Milestones M0 to M4 built; M5 partly (regions saved and re-found).
- MirrorCore tests passing; Mac and iOS apps build.
- Phone app installed and launched on an iPhone (2026-12-20).
- Project documentation, spec copy and LICENSE added.

## In progress
Nothing.

## Next steps
1. Write docs/plans/bluetooth-fallback.md and get approval.
2. Test on real devices: mark a window, pair, read. Not tried yet.

## Open questions
- Not tested: marking a real window, OCR, pairing between devices, the peer-to-peer link with a VPN on.
- Gaps against the spec not listed in README:
  - No "next region" rotor (6.2).
  - Hotkeys are not configurable (4.1, 7).
  - The protocol version number is defined but never sent (11).
  - Share is only in the context menu, not a named VoiceOver action (6.2).

## Files touched
AGENTS.md, CLAUDE.md, LICENSE, docs/spec.md, docs/decisions.md, docs/handoff.md, docs/plans/README.md, project.yml (both schemes declared)
