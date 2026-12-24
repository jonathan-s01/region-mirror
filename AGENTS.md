# Region Mirror

Mark parts of any Mac window and read their new text on an iPhone or iPad.
macOS menu bar sender, iOS receiver. Working name. Licence: GPL-3.0.

## Layout
- `MirrorCore/`: Swift package shared by both apps (protocol, change detection, crypto, transport), with tests
- `Mac/`: sender (Accessibility, OCR, marking), macOS 14+
- `iOS/`: receiver (SwiftUI), iOS 17+
- `project.yml`: XcodeGen project definition

## Commands (from the repo root)
```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer  # if xcode-select points elsewhere
xcodegen generate
(cd MirrorCore && swift test --disable-sandbox)
xcodebuild -scheme RegionMirrorMac -destination 'platform=macOS' -configuration Debug -derivedDataPath build build
xcodebuild -scheme RegionMirrorPhone -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
open "build/Build/Products/Debug/Region Mirror.app"
```
Device install (needs `Local.xcconfig`, see `Signing.xcconfig`):
```bash
xcodebuild -scheme RegionMirrorPhone -destination 'platform=iOS,id=<udid>' -configuration Release -derivedDataPath build -allowProvisioningUpdates -allowProvisioningDeviceRegistration build
xcrun devicectl device install app --device <udid> "build/Build/Products/Release-iphoneos/Region Mirror.app"
```

## Project rules
- Edit `project.yml`, not the generated `.xcodeproj` or `Info.plist` files; then run `xcodegen generate`.
- Never commit `Local.xcconfig` or signing values.
- Everything must work by keyboard and with VoiceOver.
- Nothing goes through a cloud service. Traffic between paired devices is encrypted.
- Keep the wire protocol documented and versioned.
- Out of scope for v1: input from phone to Mac, Android, Windows, image mirroring.

## Documents
- Full spec: docs/spec.md
- Decisions: docs/decisions.md
- Current work: docs/handoff.md
- Plans: docs/plans/

## Working rules
- Before any medium or large change, write a plan to docs/plans/<short-name>.md and wait for approval.
- When a design decision is settled, add a dated entry to docs/decisions.md with the reason.
- At the end of a session, or when asked for a handoff, overwrite docs/handoff.md with: current goal, done, in progress, next steps, open questions, files touched.
- After a change, run the relevant tests or build, and report the result before saying the work is done.
- Never invent facts about this project. If something is unknown, ask.
- Never put account, credential, token or personal-workflow rules in this file or any project file.
