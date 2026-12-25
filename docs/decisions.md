# Decisions

## 2026-12-19: Direct link with no cloud service
- Decision: Network.framework with peer-to-peer enabled, discovered over Bonjour.
- Reason: must work across different networks, on networks that isolate devices, and with a VPN on.
- Alternatives considered: Multipeer Connectivity; Handoff and Universal Clipboard (not general data channels).
- Source: spec sections 2 and 5; commit 94cbbf1.

## 2026-12-19: Code pairing, then a random session key
- Decision: a 6-digit code protects the exchange of a random 256-bit key; traffic is then AES-GCM encrypted.
- Reason: the spec requires end-to-end encryption with a key from pairing. Known weakness: a recorded pairing exchange can be brute-forced offline (see README).
- Alternatives considered: none recorded.
- Source: spec section 5.5; README; commit 94cbbf1.

## 2026-12-20: Signing settings stay out of git
- Decision: personal signing settings live in an untracked `Local.xcconfig`, included by `Signing.xcconfig`.
- Reason: keeps personal settings out of the repository.
- Alternatives considered: none recorded.
- Source: `Signing.xcconfig`; commit 3eb7d48.

## 2026-12-23: Licence is GPL-3.0
- Decision: GPL-3.0, with the text in `LICENSE`.
- Reason: none recorded.
- Alternatives considered: none recorded.
- Source: spec header; confirmed by the project owner.

## 2026-12-23: Bluetooth fallback comes next
- Decision: the Bluetooth Low Energy fallback was left out of the first build and is the next step.
- Reason: the first build was scoped to milestones M0 to M3 plus OCR.
- Alternatives considered: including it in the first build.
- Source: project owner.

## 2026-12-24: Protocol version 2, with version and minVersion on both sides
- Decision: `hello` and `resume` carry `version` and `minVersion`; a peer that sends none counts as version 1 and is accepted. See docs/protocol.md.
- Reason: spec section 11. Both sides can then say which app to update, and existing installs keep working.

## 2026-12-24: Shortcuts are edited with pickers and toggles, not a key recorder
- Decision: Settings offers a key picker and four modifier toggles per action.
- Reason: a recorder is hard to use with VoiceOver, whose own modifier is Control-Option.

## 2026-12-24: Change detection matches blocks with a diff
- Decision: blocks keep their own message IDs; removals alone and empty reads are ignored; additions above the first surviving block are not sent.
- Reason: footers, typing indicators and redraws caused silent resets or repeated text.

## 2026-12-24: "Next region" is a UIKit rotor plus actions
- Decision: a custom rotor on the window that changes the region shown, with Next region and Previous region actions as well.
- Reason: SwiftUI rotors only move between elements already on screen, and on iPhone other regions are not.

## 2026-12-24: Bluetooth fallback design
- Decision: one GATT service with the Mac as peripheral; the existing protocol and encryption over chunks; zlib and end-only updates on Bluetooth; the network is preferred, with 5 s grace and 45 s backoff.
- Reason: spec 5.2 and 5.5, with the logic in MirrorCore so it can be tested without devices.
