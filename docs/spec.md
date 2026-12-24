# Spec 2: Region Mirror (working name)

Version 0.2, draft for review. Licence: GPL-3.0. Platforms: macOS sender, iPhone and iPad receiver.

## 1. Purpose

Mark one or more parts of any Mac window, such as a chat transcript, a log, or a status area, and stream their new text to an iPhone or iPad. You read on the phone while the Mac's focus stays where you're typing.

## 2. Goals
- Mark a region with one command, without leaving the field you're typing in.
- Only new text is sent and announced, so streaming chat replies come through as they're generated.
- Several regions at once, each with its own feed.
- Works even when the app's accessibility tree is poor.
- Works when the Mac and phone are on different networks, when the network blocks devices talking to each other, or when a VPN is on. Nothing goes through a cloud service.

## 3. Non-goals for v1
- Sending input from the phone back to the Mac.
- Android, Windows.
- Mirroring images.

## 4. Mac app

### 4.1 Marking a region
- A hotkey marks the element under the VoiceOver cursor, or under the pointer (configurable).
- Then a short adjust mode:
  - Up arrow: parent container (larger)
  - Down arrow: back to a child (smaller)
  - Return: confirm
  - Escape: cancel
  - The current choice is spoken with its size (for example "group, 14 messages").
- Name the region, or accept the default (app name + window title).
- A saved region stores app, window title pattern, AX role path, identifiers, and an approximate frame. That lets it be found again after the app relaunches. [Likely] Expect this to fail sometimes. When it does, it says so rather than tracking the wrong thing.

### 4.2 Tracking
- Primary: AXObserver notifications on the region (value changed, element created, layout changed), with debounce.
- Fallback 1: poll the region's text every 250 ms (configurable) and compare.
- Fallback 2: OCR. Capture the region's frame with ScreenCaptureKit, which can capture a window even when it's covered but not when it's minimised [Likely], and recognise text with Apple's Vision framework. Used when AX returns empty text or text that never changes. Switch per region, automatic or forced.
- Health status per region: tracking, OCR mode, lost. A change in status is announced on the Mac and the phone.

### 4.3 Change detection
- Normalise the text (whitespace, invisible characters).
- Find the new text by comparing with the last snapshot: appended text, growth of the last block, or replacement.
- Streaming replies: when the last block keeps growing, send updates as a "partial" event, then a "final" event once it's been stable for a configurable time (default 1.5 s).
- Large rewrites, such as a re-render or a switched chat, are sent as a "reset" event with the full current text. The phone does not read it automatically.

### 4.4 Menu bar and hotkeys
- Mark region, remove region, pause or resume all, list regions, and resend last update.
- Everything is reachable by keyboard and works with VoiceOver.

## 5. Transport

The connection must not depend on the Wi-Fi network. Some networks isolate devices from each other, and VPNs change where traffic goes.

### 5.1 Primary: Apple peer-to-peer
- Use Network.framework with peer-to-peer enabled (includePeerToPeer), or Multipeer Connectivity. Both connect directly over Bluetooth and Apple's direct Wi-Fi link (the same link AirDrop uses), without going through the network either device is on. [Likely]
- A VPN on the Mac usually doesn't affect this link, because the traffic never reaches the network. [Likely] Test with a VPN on.
- Risk: managed devices can have AirDrop or peer-to-peer Wi-Fi turned off by device management policy. If so, this link won't work on that Mac. [Guessing] Check on day one, as it decides which link is primary.

### 5.2 Fallback: Bluetooth Low Energy
- CoreBluetooth, with the Mac as the peripheral and the phone as the central.
- Slow (tens of kilobytes per second in practice [Likely]), but text is small, so it's enough for chat streaming. Send compressed differences only.
- Works even with Wi-Fi turned off on either device.

### 5.3 Fallback: same network
- Bonjour on the local network, when both devices can see each other.

### 5.4 Not usable
- Handoff and Universal Clipboard are not general data channels for third-party apps, so they can't carry the stream. [Likely] Universal Clipboard could be a manual one-off ("send this to the phone's clipboard"), but not a live feed.

### 5.5 Common to all links
- The app picks the best available link and switches automatically, announcing the change ("now on Bluetooth").
- Pairing: the Mac shows and speaks a 6-digit code once, and you type it on the phone.
- End-to-end encryption with a key from pairing, on every link including Bluetooth.
- Messages: region list, partial, final, reset, status. Each one has a region ID and sequence number, so the phone can catch up after reconnecting or switching links.

## 6. iPhone and iPad app

### 6.1 Layout
- Region list: name, status, unread count.
- Feed for each region: one item per final message or block, plus a live item while a partial is streaming.
- iPad: region list and feed side by side.

### 6.2 Reading
- Standard VoiceOver reading and braille display support.
- Custom rotor options: next unread, next region, latest.
- Auto-announce per region: off, announce "new message in region name", or read the full text. Spoken with an accessibility announcement, or with the app's own speech when VoiceOver is off.
- Streaming: choose between reading partials as they arrive, or waiting for the final.
- Per-message actions: copy, share, mark read.

### 6.3 Background
- iOS limits background networking. v1 expects the app to be in the foreground, with screen lock delayed. [Likely] Look into a Live Activity or audio-session approaches later.

## 7. Settings
- Mac: hotkeys, polling rate, OCR on or off, stability time, regions saved per app.
- Phone: announcement mode and speech per region, history length.

## 8. Testing
- Copilot on the web in Safari, the ChatGPT and Claude Mac apps, Teams chat, Terminal, Logic's event list.
- Measure: delay from text appearing on screen to the phone getting it (target under 500 ms with AX, under 1.5 s with OCR), duplicated text, missed text.

## 9. Milestones
- M0 spike: mark and track a Safari chat region with AX only. Print new text to the console. Separately, test a peer-to-peer connection between a Mac and phone with a VPN on.
- M1: comparison, partial and final events, and a basic iPhone app that reads the feed.
- M2: pairing, encryption, reconnect and catch up, peer-to-peer link, Bluetooth fallback, automatic switching.
- M3: several regions, iPad layout, rotors.
- M4: OCR fallback.
- M5: restoring regions after relaunch, public release.

## 10. Risks
- Web chat apps re-render the whole transcript, which causes false resets. Mitigation: compare by block, and use stable IDs where AX provides them.
- OCR errors on small or styled text. Mitigation: capture at the display's native resolution, and pick the recognition language.
- iOS background limits.

## 11. Integration
- Your chat client (spec 3) can publish its transcript directly over this protocol, without AX or OCR. Keep the protocol documented and versioned so other apps, TurnOver included, can publish to it too.

## 12. Open questions
- Name.
- Should the phone also be able to mark a feed item to be pasted on the Mac? This would be the first step towards two-way use.
