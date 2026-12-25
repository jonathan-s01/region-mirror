# Region Mirror

Mark parts of any Mac window and read their new text on an iPhone or iPad. Built from `Region Mirror spec (1).md` v0.2. Working name.

## Built
- M0: mark a region, track it with Accessibility (observer plus polling), print changes (debug builds log to the console).
- M1: change detection with partial, final and reset events. Phone app shows the feed.
- M2: 6-digit pairing, AES-GCM on every frame, reconnect with catch-up by sequence number, Bonjour with peer-to-peer enabled (direct Apple wireless link, or same network).
- M3: several regions, iPad split layout, VoiceOver rotors (Unread, Latest, Next region), actions on each message (Copy, Share, Mark read, Next and Previous region), per-region announcement settings.
- M4: OCR fallback (ScreenCaptureKit plus Vision), automatic after 8 empty polls or forced per region.
- M5 partly: regions are saved and re-found after relaunch; if not found they report "lost".

- Mac shortcuts set in Settings with ordinary controls (mark at focus, mark under pointer, pause or resume all, resend), with conflicts reported.
- Protocol version 2, documented in `docs/protocol.md`; a mismatch says which app to update.

- Bluetooth Low Energy fallback (spec 5.2), untested on devices: the same encrypted protocol in small chunks, compressed, with only the new end of a growing message. The phone moves to it when the network does not work and back when it does, saying which link it is on. Turn it off in either app's settings. See `docs/plans/bluetooth-fallback.md`.

## Not built
- Live Activity or audio-session tricks for background use. The app asks for the audio background mode but does not hold a session; keep it open.
- Marking under the VoiceOver cursor directly. It uses the system keyboard focus, which VoiceOver follows when "keyboard focus follows VoiceOver cursor" is on, or the pointer.

## Use
1. Mac: run Region Mirror (menu bar icon). Grant Accessibility. Optional: Screen Recording for OCR.
2. Control-Option-Command-M marks the element at keyboard focus; -P marks under the pointer (both can be changed in Settings). Up arrow: larger container. Down arrow: back. Return confirms and asks for a name. Escape cancels.
3. Menu bar, Pair a phone. The code is shown and spoken.
4. Phone: open the app, tap the connection row, pick the Mac, enter the code.

## Security note
The pairing code protects a one-time exchange of a random 256-bit session key. A 6-digit code can be brute-forced offline by someone who records the pairing exchange, so pair somewhere you trust. After pairing, all traffic uses the session key. The Mac accepts 5 code attempts per pairing window (2 minutes), then asks for a new code.

## Build
```
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
xcodegen generate
(cd MirrorCore && swift test --disable-sandbox)
```
Phone install: create `Local.xcconfig` with `DEVELOPMENT_TEAM` and `BUNDLE_SUFFIX` (see `Signing.xcconfig`). With a free personal team, reinstall every 7 days.
