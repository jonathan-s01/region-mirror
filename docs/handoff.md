# Handoff (2026-12-24)

## Current goal
Test on real devices, then review the two draft pull requests.

## Done
- Branch `spec-gaps`: protocol version, Next region rotor, Share action, configurable hotkeys, reliability fixes. MirrorCore tests pass and both schemes build.

## In progress
Nothing. Branch `bluetooth-fallback` (spec 5.2) is built, unit tested and compiles; its CoreBluetooth code has never run.

## Next steps
1. Test on real devices: mark, pair and read over the network, then Bluetooth with Wi-Fi off.

## Open questions
- Does VoiceOver offer the window-level "Next region" rotor? If not, the Next region action still works.
- Not tested: marking a real window, OCR, pairing between devices, the peer-to-peer link with a VPN on.
- Automatic OCR starts only when Accessibility returns nothing, not when its text stops changing (spec 4.2).
