# Plan: Bluetooth Low Energy fallback (spec 5.2)

Built on 2026-12-24 on branch `bluetooth-fallback`, to be judged separately.

## Shape
- The protocol, pairing and encryption do not change between links. Server and client talk to a `FrameLink`; TCP and Bluetooth both provide one.
- Mac is the GATT peripheral, phone the central. One service with: `name` (read, full Mac name), `toMac` (write with response), `toPhone` (notify).
- A frame stream is cut into chunks no larger than the link allows. Each chunk starts with one byte: a 7-bit counter (a gap closes the link) or `0x80`, meaning close.
- Over Bluetooth only, the Mac sends compact messages: zlib when it is smaller, and for a growing message just the new end (`keep` = characters unchanged). While the link is busy, newer partials replace older unsent ones.

## Choosing the link (`LinkChooser`)
- Network first. Bluetooth after 5 s without it, or as soon as a network attempt fails.
- On Bluetooth, go back once the network has been visible for 5 s. After a failed network attempt, wait 45 s before leaving Bluetooth again.
- A change is announced ("Now on Bluetooth"); catch-up by sequence number fills the gap.

## Where the code goes
MirrorCore: chunking, compact encoding, link choice, merging the two discovery lists (all tested), and the CoreBluetooth adapters (thin, not testable without devices). Apps: a setting to turn Bluetooth off, the usage description, and the announcements.

## Risks and open points
- Throughput is perhaps tens of kilobytes per second. A very large reset takes seconds.
- Advertised names can be cut short; the full name is read after connecting.
- Both devices ask for Bluetooth permission on first launch.
- A phone in the background stops receiving, as on the network.
