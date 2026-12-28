# Wire protocol, version 2

Service: `_regionmirror._tcp` (Bonjour, peer-to-peer enabled). Every frame is a 4-byte big-endian length followed by the payload, at most 4 MiB.

## Connecting
The phone's first frame starts with a mode byte:
- `0x00` pair: followed by `{id, name}` sealed (AES-GCM) with a key derived from the 6-digit code (HKDF-SHA256).
- `0x01` resume: followed by the 36-character device ID, then a `resume` message sealed with the session key.

The Mac answers `0x00` + sealed session key (paired), `0x01` (resumed) or `0xFF` (rejected). After pairing the phone sends `resume`. All later frames are sealed JSON messages.

## Messages
Mac to phone: `hello{epoch, seq, macName, version, minVersion}`, `regions`, `update{seq, regionID, kind, messageID, text, time, replay}`, `status{regionID, status}`, `ping`.
Phone to Mac: `resume{epoch, lastSeq, version, minVersion}`, `resend{regionID}`, `ping`.

## Versions
Each side sends its `version` and the oldest version it accepts (`minVersion`). A peer that sends neither is version 1 and is accepted. If either side cannot accept the other, the Mac sends only `hello`, then closes, and both say which app to update.

## Catch-up
`seq` rises by one per update within one `epoch` (one run of the Mac app). On `resume` the Mac replays, with `replay: true`, updates after `lastSeq`; all it still holds if the epoch differs.

An update's `text` is at most 512 KiB; of longer text only the end is sent, after "…".

## Bluetooth
Same frames and messages, cut into GATT packets of at most 512 bytes that each fit one radio packet (see docs/plans/bluetooth-fallback.md). The Mac may send a message's plaintext as `0x01` + zlib (raw deflate), and may set `keep` on an update: keep that many Unicode scalars of the message's previous text on this connection, then append `text`. Both ends remember the last 200 messages per connection.
