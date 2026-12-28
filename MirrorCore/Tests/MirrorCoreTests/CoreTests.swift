import XCTest
import CryptoKit
import Network
@testable import MirrorCore

final class DetectorTests: XCTestCase {
    func testBaselineSendsNothing() {
        var d = ChangeDetector()
        XCTAssertTrue(d.ingest(["a", "b"]).isEmpty)
    }

    func testStreamingGrowthThenFinal() {
        var d = ChangeDetector(stability: 1.5)
        let t0 = Date()
        _ = d.ingest(["hi"], now: t0)
        var e = d.ingest(["hi", "Hel"], now: t0)
        XCTAssertEqual(e.map(\.kind), [.partial]); XCTAssertEqual(e[0].text, "Hel")
        let id = e[0].messageID
        e = d.ingest(["hi", "Hello there"], now: t0 + 0.3)
        XCTAssertEqual(e, [.init(kind: .partial, messageID: id, text: "Hello there")])
        XCTAssertTrue(d.tick(now: t0 + 1.0).isEmpty)
        e = d.tick(now: t0 + 2.0)
        XCTAssertEqual(e, [.init(kind: .final, messageID: id, text: "Hello there")])
        XCTAssertTrue(d.tick(now: t0 + 5).isEmpty)
    }

    func testNewBlockFinalisesPrevious() {
        var d = ChangeDetector()
        let t0 = Date()
        _ = d.ingest(["a"], now: t0)
        _ = d.ingest(["a", "b"], now: t0)
        let e = d.ingest(["a", "b", "c", "d"], now: t0 + 0.1)
        XCTAssertEqual(e.map(\.kind), [.final, .final, .partial])
        XCTAssertEqual(e.map(\.text), ["b", "c", "d"])
    }

    func testScrollWindowIsNotReset() {
        var d = ChangeDetector()
        _ = d.ingest(["1", "2", "3", "4"])
        let e = d.ingest(["3", "4", "5"])
        XCTAssertEqual(e.map(\.kind), [.partial]); XCTAssertEqual(e[0].text, "5")
    }

    func testRewriteIsReset() {
        var d = ChangeDetector()
        _ = d.ingest(["1", "2", "3"])
        let e = d.ingest(["x", "y"])
        XCTAssertEqual(e.map(\.kind), [.reset]); XCTAssertEqual(e[0].text, "x\ny")
    }

    func testNormalisation() {
        XCTAssertEqual(TextNormalizer.normalize("a\u{200B}  b\n\u{00A0}c"), "a b c")
        var d = ChangeDetector()
        _ = d.ingest(["same text"])
        XCTAssertTrue(d.ingest(["same\u{200B}  text"]).isEmpty)
    }
}

final class CryptoTests: XCTestCase {
    func testFraming() throws {
        var fb = FrameBuffer()
        let f = FrameBuffer.frame(Data("hello".utf8)) + FrameBuffer.frame(Data("world".utf8))
        fb.append(f.prefix(7))
        XCTAssertNil(try fb.next())
        fb.append(f.dropFirst(7))
        XCTAssertEqual(try fb.next(), Data("hello".utf8))
        XCTAssertEqual(try fb.next(), Data("world".utf8))
        XCTAssertNil(try fb.next())
    }

    func testSealOpenAndWrongKey() throws {
        let k = MirrorCrypto.key(fromCode: "123456")
        let s = try MirrorCrypto.seal(Data("x".utf8), key: k)
        XCTAssertEqual(try MirrorCrypto.open(s, key: k), Data("x".utf8))
        XCTAssertThrowsError(try MirrorCrypto.open(s, key: MirrorCrypto.key(fromCode: "654321")))
    }

    func testDelta() {
        XCTAssertEqual(Delta.newPart(old: "Hello", new: "Hello there"), "there")
        XCTAssertEqual(Delta.newPart(old: "x", new: "yz"), "yz")
    }
}

final class LoopbackTests: XCTestCase {
    func testPairThenResumeOverLoopback() throws {
        let server = MirrorServer(macName: "TestMac")
        try server.start(port: 47_311)
        defer { server.stop() }
        let code = server.beginPairing()
        server.setRegions([RegionInfo(id: "r1", name: "Chat", status: .tracking)])
        server.publish(regionID: "r1", kind: .final, messageID: 1, text: "earlier")

        let client = MirrorClient(deviceName: "TestPhone")
        let ep = NWEndpoint.hostPort(host: "127.0.0.1", port: 47_311)
        let got = expectation(description: "update")
        var seen: [String] = []
        client.onServer = { m in
            if case .update(let u) = m { seen.append("\(u.text):\(u.replay)"); if seen.count == 2 { got.fulfill() } }
        }
        client.connect(endpoint: ep, name: "TestMac-\(UUID())", code: code)
        sleep(1)
        server.publish(regionID: "r1", kind: .partial, messageID: 2, text: "live")
        wait(for: [got], timeout: 5)
        XCTAssertEqual(seen, ["earlier:true", "live:false"])
    }

    func testWrongCodeRejected() throws {
        let server = MirrorServer(macName: "TestMac")
        try server.start(port: 47_312)
        defer { server.stop() }
        _ = server.beginPairing()
        let client = MirrorClient(deviceName: "P")
        let failed = expectation(description: "failed")
        client.onConnection = { if case .failed = $0 { failed.fulfill() } }
        client.connect(endpoint: .hostPort(host: "127.0.0.1", port: 47_312), name: "X-\(UUID())", code: "000000")
        wait(for: [failed], timeout: 5)
    }
}

final class VersionTests: XCTestCase {
    func testMessagesFromOlderPeerStillDecode() throws {
        let hello = Data(#"{"hello":{"epoch":"e","seq":3,"macName":"M"}}"#.utf8)
        guard case .hello(_, 3, "M", nil, nil) = try JSONDecoder().decode(ServerMessage.self, from: hello) else { return XCTFail() }
        let resume = Data(#"{"resume":{"epoch":"e","lastSeq":3}}"#.utf8)
        guard case .resume("e", 3, nil, nil) = try JSONDecoder().decode(ClientMessage.self, from: resume) else { return XCTFail() }
    }

    func testCompatibility() {
        XCTAssertEqual(Compatibility.check(peerVersion: nil, peerMinVersion: nil), .ok)
        XCTAssertEqual(Compatibility.check(peerVersion: 3, peerMinVersion: 1), .ok)
        XCTAssertEqual(Compatibility.check(peerVersion: 3, peerMinVersion: 3), .peerTooNew)
        XCTAssertEqual(Compatibility.check(peerVersion: nil, peerMinVersion: nil, version: 3, minVersion: 2), .peerTooOld)
    }
}

final class RegionStepperTests: XCTestCase {
    func testWrapsBothWays() {
        XCTAssertEqual(RegionStepper.id(in: ["a", "b", "c"], from: "c", step: 1), "a")
        XCTAssertEqual(RegionStepper.id(in: ["a", "b", "c"], from: "a", step: -1), "c")
        XCTAssertEqual(RegionStepper.id(in: ["a", "b"], from: "gone", step: 1), "a")
        XCTAssertNil(RegionStepper.id(in: [], from: nil, step: 1))
    }
}

final class HotkeyTests: XCTestCase {
    func testNamesAndDefaults() {
        let d = HotkeySettings.defaults
        XCTAssertEqual(d[.markFocus]?.name, "Control-Option-Command-M")
        XCTAssertEqual(d[.markFocus]?.carbonModifiers, 256 | 2048 | 4096)
        XCTAssertNil(d[.pauseAll])
    }

    func testSaveAndLoadKeepsRemovedShortcuts() {
        var s = HotkeySettings.defaults
        s[.markPointer] = nil
        s[.resend] = Hotkey(keyCode: 96)
        XCTAssertEqual(HotkeySettings(data: s.data), s)
        XCTAssertEqual(HotkeySettings(data: nil), .defaults)
        XCTAssertEqual(HotkeySettings(data: Data("junk".utf8)), .defaults)
    }

    func testProblems() {
        var s = HotkeySettings.defaults
        s[.resend] = s[.markFocus]
        XCTAssertNil(s.problem(for: .markFocus))
        XCTAssertNotNil(s.problem(for: .resend))
        s[.pauseAll] = Hotkey(keyCode: 0, shift: true)
        XCTAssertNotNil(s.problem(for: .pauseAll))
        XCTAssertTrue(Hotkey(keyCode: 96).isUsable)   // F5
        XCTAssertFalse(Hotkey(keyCode: 3).isUsable)   // plain F
    }
}

final class ChangeDetectorRealWorldTests: XCTestCase {
    private func kinds(_ e: [ChangeDetector.Event]) -> [String] { e.map { "\($0.kind):\($0.text)" } }

    func testNewMessageAboveFooter() {
        var d = ChangeDetector()
        _ = d.ingest(["q1", "a1", "Can make mistakes"])
        let e = d.ingest(["q1", "a1", "q2", "Can make mistakes"])
        XCTAssertEqual(kinds(e), ["partial:q2"])
        let grown = d.ingest(["q1", "a1", "q2 more", "Can make mistakes"])
        XCTAssertEqual(grown.map(\.messageID), e.map(\.messageID))
    }

    func testTypingIndicatorReplacedByReply() {
        var d = ChangeDetector()
        _ = d.ingest(["q1", "a1", "q2", "Typing"])
        XCTAssertEqual(kinds(d.ingest(["q1", "a1", "q2", "Hel"])), ["partial:Hel"])
    }

    func testEmptyAndPartialRedrawsAreSilent() {
        var d = ChangeDetector()
        _ = d.ingest(["a", "b", "c"])
        XCTAssertTrue(d.ingest([]).isEmpty)
        XCTAssertTrue(d.ingest(["a"]).isEmpty)
        XCTAssertTrue(d.ingest(["a", "b", "c"]).isEmpty)
    }

    func testRegeneratedReplyIsSent() {
        var d = ChangeDetector()
        _ = d.ingest(["q", "w", "old answer"])
        _ = d.ingest(["q", "w"])
        XCTAssertEqual(kinds(d.ingest(["q", "w", "new answer"])), ["partial:new answer"])
    }

    func testOlderHistoryScrolledInIsNotSent() {
        var d = ChangeDetector()
        _ = d.ingest(["3", "4"])
        XCTAssertTrue(d.ingest(["1", "2", "3", "4"]).isEmpty)
    }

    func testSwitchedChatBetweenFixedHeaderAndFooterIsReset() {
        var d = ChangeDetector()
        _ = d.ingest(["H", "1", "2", "3", "4", "5", "F"])
        XCTAssertEqual(d.ingest(["H", "u", "v", "w", "x", "y", "F"]).map(\.kind), [.reset])
    }

    func testStatusLineChangeIsAnnounced() {
        var d = ChangeDetector()
        _ = d.ingest(["Building"])
        XCTAssertEqual(kinds(d.ingest(["Done"])), ["partial:Done"])
    }

    func testStreamingReformatKeepsMessage() {
        var d = ChangeDetector()
        _ = d.ingest(["q"])
        let a = d.ingest(["q", "The answer is **bo"])
        let b = d.ingest(["q", "The answer is bold now"])
        XCTAssertEqual(a.map(\.messageID), b.map(\.messageID))
    }

    func testMessageIDsStartWhereTold() {
        var d = ChangeDetector(firstMessageID: 1000)
        _ = d.ingest([])
        XCTAssertEqual(d.ingest(["x"]).first?.messageID, 1000)
    }
}

final class ReliabilityTests: XCTestCase {
    private func update(_ seq: UInt64, _ kind: Update.Kind, _ msg: Int) -> Update {
        Update(seq: seq, regionID: "r", kind: kind, messageID: msg, text: "t\(seq)", time: 0)
    }

    func testRingKeepsOnlyTheLatestPartial() {
        var ring = UpdateRing(limit: 3)
        ring.append(update(1, .final, 1))
        for seq in 2...20 { ring.append(update(UInt64(seq), .partial, 2)) }
        XCTAssertEqual(ring.since(0).map(\.seq), [1, 20])
        ring.append(update(21, .final, 2))
        XCTAssertEqual(ring.since(0).map(\.seq), [1, 21])
        ring.append(update(22, .final, 3)); ring.append(update(23, .final, 4))
        XCTAssertEqual(ring.since(21).map(\.seq), [22, 23])
        XCTAssertEqual(ring.since(0).count, 3)
    }

    func testPairingExpiresAndRunsOutOfTries() {
        let t = Date()
        var w = PairingWindow(code: "1", now: t)
        XCTAssertFalse(w.attempt(now: t + 121))
        for _ in 0..<5 { XCTAssertTrue(w.attempt(now: t)) }
        XCTAssertFalse(w.attempt(now: t))
        XCTAssertTrue(w.isUsedUp)
    }

    func testNewEpochRestartsCatchUp() {
        var c = CatchUpCursor()
        c.hello(epoch: "a"); c.saw(40); c.saw(39)
        c.hello(epoch: "a")
        XCTAssertEqual(c.lastSeq, 40)
        c.hello(epoch: "b")
        XCTAssertEqual(c.lastSeq, 0)
    }

    func testLiveness() {
        let t = Date()
        var l = Liveness(now: t)
        XCTAssertFalse(l.isDead(now: t + 5))
        XCTAssertTrue(l.isDead(now: t + 13))
        l.authenticated = true
        XCTAssertFalse(l.isDead(now: t + 1000))   // an older Mac never pings
        l.heard(ping: true, now: t + 20)
        XCTAssertFalse(l.isDead(now: t + 30))
        XCTAssertTrue(l.isDead(now: t + 40))
    }
}

final class ReconnectTests: XCTestCase {
    func testResumeSendsOnlyWhatWasMissed() throws {
        let server = MirrorServer(macName: "TestMac")
        try server.start(port: 47_313)
        defer { server.stop() }
        let code = server.beginPairing()
        let client = MirrorClient(deviceName: "TestPhone")
        let ep = NWEndpoint.hostPort(host: "127.0.0.1", port: 47_313)
        let mac = "Reconnect-\(UUID())"
        defer { client.forget(mac); server.forget(client.deviceID) }
        var seen: [String] = []
        var expected: XCTestExpectation?
        client.onServer = { m in
            if case .update(let u) = m { seen.append(u.text); expected?.fulfill() }
        }
        expected = expectation(description: "first")
        server.publish(regionID: "r", kind: .final, messageID: 1, text: "one")
        client.connect(endpoint: ep, name: mac, code: code)
        wait(for: [expected!], timeout: 5)
        client.disconnect()
        server.publish(regionID: "r", kind: .final, messageID: 2, text: "two")
        expected = expectation(description: "missed")
        client.connect(endpoint: ep, name: mac, code: nil)
        wait(for: [expected!], timeout: 5)
        XCTAssertEqual(seen, ["one", "two"])
    }
}

final class BluetoothTests: XCTestCase {
    /// Two chunked links joined in memory, delivering on the main run loop when pumped.
    private func pair(chunk: Int) -> (ChunkedLink, ChunkedLink, () -> Void) {
        let a = ChunkedLink(), b = ChunkedLink()
        var queue: [(ChunkedLink, Data)] = []
        for (from, to) in [(a, b), (b, a)] {
            from.maxChunk = { chunk }
            from.write = { queue.append((to, $0)); return true }
        }
        return (a, b, { while !queue.isEmpty { let (l, d) = queue.removeFirst(); l.received(d) } })
    }

    func testFramesSurviveChunking() {
        let (a, b, run) = pair(chunk: 7)
        var got: [Data] = []
        b.onFrame = { got.append($0) }
        let big = Data((0..<2000).map { UInt8($0 % 251) })
        a.send(big); a.send(Data("x".utf8))
        run()
        XCTAssertEqual(got, [big, Data("x".utf8)])
    }

    func testBusyRadioIsResumed() {
        let a = ChunkedLink()
        var free = 1, chunks = 0, drained = false
        a.write = { _ in guard free > 0 else { return false }; free -= 1; chunks += 1; return true }
        a.onDrain = { drained = true }
        a.send(Data(count: 40))
        XCTAssertTrue(a.isBusy)
        free = 100; a.pump()
        XCTAssertFalse(a.isBusy); XCTAssertTrue(drained)
        XCTAssertEqual(chunks, 3)   // 44 bytes, 19 per chunk
    }

    func testLostChunkAndCloseEndTheLink() {
        let a = ChunkedLink()
        var closed = 0
        a.onClose = { _ in closed += 1 }
        a.received(Data([1, 0]))
        a.received(Data([0, 0]))
        XCTAssertEqual(closed, 1)
        let (c, d, run) = pair(chunk: 20)
        d.onClose = { _ in closed += 1 }
        c.cancel(); run()
        XCTAssertEqual(closed, 2)
    }

    func testPackingAndDeltas() throws {
        let long = Data(String(repeating: #"{"a":"hello"}"#, count: 40).utf8)
        XCTAssertLessThan(Packing.pack(long).count, long.count)
        XCTAssertEqual(try Packing.unpack(Packing.pack(long)), long)
        XCTAssertEqual(try Packing.unpack(Data("{}".utf8)), Data("{}".utf8))

        var send = DeltaState(), receive = DeltaState()
        for text in ["The quick brown", "The quick brown fox 🦊", "The quick brown fox 🦊 jumps", "Changed"] {
            let u = Update(seq: 1, regionID: "r", kind: .partial, messageID: 1, text: text, time: 0)
            let wire = send.encode(u)
            if text.hasSuffix("jumps") { XCTAssertEqual(wire.text, " jumps") }
            XCTAssertEqual(try receive.decode(wire), u)
        }
        var fresh = DeltaState()
        var bad = Update(seq: 1, regionID: "r", kind: .partial, messageID: 1, text: "x", time: 0)
        bad.keep = 3
        XCTAssertThrowsError(try fresh.decode(bad))
    }

    func testBusyOutboxKeepsOnlyNewestPartial() {
        var box = Outbox()
        let u = { (seq: UInt64, kind: Update.Kind) in
            ServerMessage.update(Update(seq: seq, regionID: "r", kind: kind, messageID: 1, text: "", time: 0))
        }
        XCTAssertTrue(box.offer(u(1, .partial), busy: true).isEmpty)
        XCTAssertTrue(box.offer(u(2, .partial), busy: true).isEmpty)
        XCTAssertEqual(box.held.map(\.seq), [2])
        XCTAssertEqual(box.offer(u(3, .final), busy: true).count, 1)   // the final replaces the held partial
        XCTAssertTrue(box.held.isEmpty)
    }

    func testChooser() {
        let t = Date()
        var c = LinkChooser()
        XCTAssertNil(c.next(network: false, bluetooth: true, current: nil, connecting: false, now: t))
        XCTAssertEqual(c.next(network: false, bluetooth: true, current: nil, connecting: false, now: t + 5), .bluetooth)
        // Network appears: wait until it has been there a while.
        XCTAssertNil(c.next(network: true, bluetooth: true, current: .bluetooth, connecting: false, now: t + 10))
        XCTAssertEqual(c.next(network: true, bluetooth: true, current: .bluetooth, connecting: false, now: t + 15), .network)
        // It fails: straight back to Bluetooth, and stay there for a while.
        c.connectionFailed(.network, now: t + 27)
        XCTAssertEqual(c.next(network: true, bluetooth: true, current: nil, connecting: false, now: t + 28), .bluetooth)
        XCTAssertNil(c.next(network: true, bluetooth: true, current: .bluetooth, connecting: false, now: t + 40))
        XCTAssertEqual(c.next(network: true, bluetooth: true, current: .bluetooth, connecting: false, now: t + 80), .network)
        XCTAssertEqual(c.preferred([.network, .bluetooth], now: t + 30), .bluetooth)
        XCTAssertEqual(c.preferred([.network, .bluetooth], now: t + 100), .network)
        // Without Bluetooth, keep trying the network.
        var d = LinkChooser()
        d.connectionFailed(.network, now: t)
        XCTAssertEqual(d.next(network: true, bluetooth: false, current: nil, connecting: false, now: t + 3), .network)
    }

    func testMergeDiscovery() {
        let id = UUID()
        let both = DiscoveredMac.merge(network: [DiscoveredMac(name: "Studio MacBook Pro")], bluetooth: [id: "Studio MacB"], paired: [])
        XCTAssertEqual(both.map(\.bluetoothID), [id])
        let ble = DiscoveredMac.merge(network: [], bluetooth: [id: "Studio MacB"], paired: ["Studio MacBook Pro"])
        XCTAssertEqual(ble.map(\.name), ["Studio MacBook Pro"])
        XCTAssertEqual(ble[0].routes, [.bluetooth])
    }

    /// The whole protocol over chunked links: pairing, then a streamed message as deltas.
    func testProtocolOverChunkedLink() throws {
        let server = MirrorServer(macName: "TestMac")
        let (mac, phone, run) = pair(chunk: 185)
        server.accept(mac)
        let code = server.beginPairing()
        let key = MirrorCrypto.key(fromCode: code)
        var replies: [Data] = []
        phone.onFrame = { replies.append($0) }
        phone.send(Data([0]) + (try MirrorCrypto.seal(JSONEncoder().encode(PairedDevice(id: "ble-test", name: "P")), key: key)))
        run()
        defer { server.forget("ble-test") }
        XCTAssertEqual(replies.first?.first, 0)
        let session = SymmetricKey(data: try MirrorCrypto.open(try XCTUnwrap(replies.first).dropFirst(), key: key))
        let resume = ClientMessage.resume(epoch: "", lastSeq: 0, version: Wire.version, minVersion: Wire.minVersion)
        phone.send(try MirrorCrypto.seal(JSONEncoder().encode(resume), key: session))
        run()
        replies = []
        let start = String(repeating: "word ", count: 100)
        server.publish(regionID: "r", kind: .partial, messageID: 1, text: start)
        server.publish(regionID: "r", kind: .final, messageID: 1, text: start + "end")
        server.endPairing()   // waits for the server queue
        run()
        var deltas = DeltaState()
        var texts: [String] = []
        for f in replies {
            let msg = try JSONDecoder().decode(ServerMessage.self, from: Packing.unpack(MirrorCrypto.open(f, key: session)))
            if case .update(let u) = msg { texts.append(try deltas.decode(u).text) }
        }
        XCTAssertEqual(texts, [start, start + "end"])
    }
}

/// Bugs found in the December 2026 review.
final class ReviewTests: XCTestCase {
    private func listener(_ port: NWEndpoint.Port, onConnection: @escaping (FramedConnection) -> Void) throws -> NWListener {
        let l = try NWListener(using: .mirror(), on: port)
        l.newConnectionHandler = { onConnection(FramedConnection($0)) }
        l.start(queue: .global())
        return l
    }

    func testImpostorCannotCompletePairing() throws {
        var held: FramedConnection?
        let l = try listener(47_321) { c in
            held = c
            c.onFrame = { [weak c] _ in c?.send(Data([0x01])) }
            c.start(queue: .global())
        }
        defer { l.cancel(); held?.cancel() }
        let client = MirrorClient(deviceName: "P")
        let ended = expectation(description: "ended")
        client.onConnection = {
            if case .connected = $0 { XCTFail("connected to an unverified Mac") }
            if $0 == .idle { ended.fulfill() }
        }
        client.connect(endpoint: .hostPort(host: "127.0.0.1", port: 47_321), name: "X-\(UUID())", code: "123456")
        wait(for: [ended], timeout: 5)
    }

    func testNewsOfAnEndedConnectionIsDropped() throws {
        let server = MirrorServer(macName: "TestMac")
        try server.start(port: 47_322)
        defer { server.stop() }
        let code = server.beginPairing()
        let client = MirrorClient(deviceName: "P")
        let mac = "Stale-\(UUID())"
        defer { client.forget(mac); server.forget(client.deviceID) }
        var states: [MirrorClient.ConnectionState] = []
        client.onConnection = { states.append($0) }
        client.connect(endpoint: .hostPort(host: "127.0.0.1", port: 47_322), name: mac, code: code)
        sleep(1)   // connects, while its callbacks wait for the main queue
        XCTAssertTrue(client.isPaired(with: mac))
        client.disconnect()
        RunLoop.main.run(until: Date() + 0.3)
        XCTAssertEqual(states, [])
    }

    func testClosedConnectionIsReleased() throws {
        let l = try listener(47_323) { _ in }
        defer { l.cancel() }
        weak var gone: FramedConnection?
        let closed = expectation(description: "closed")
        do {
            let c = FramedConnection(NWConnection(host: "127.0.0.1", port: 47_323, using: .mirror()))
            c.onReady = { c.cancel() }
            c.onClose = { _ in closed.fulfill() }
            c.start(queue: .main)
            gone = c
        }
        wait(for: [closed], timeout: 5)
        RunLoop.main.run(until: Date() + 0.3)
        XCTAssertNil(gone)
    }

    func testVeryLongTextStillFitsAFrame() throws {
        XCTAssertEqual(Update.clip("short"), "short")
        for piece in ["\u{1B}", "é/\"\n", "🦊"] {
            let long = String(repeating: piece, count: 5_000_000 / piece.utf8.count) + "end"
            let u = Update(seq: 1, regionID: "r", kind: .reset, messageID: 1, text: Update.clip(long), time: 0)
            XCTAssertTrue(u.text.hasSuffix("end"))
            XCTAssertFalse(u.text.contains("\u{FFFD}"))
            XCTAssertLessThan(try JSONEncoder().encode(ServerMessage.update(u)).count, FrameBuffer.maxFrame - 100)
        }
    }

    func testStreamingMessageIsFinishedWhenItVanishes() {
        let t = Date()
        for (header, next) in [([], ["w", "x", "y", "z"]), (["H", "F"], ["H", "F", "u", "v", "w", "x", "y"])] {
            var d = ChangeDetector()
            _ = d.ingest(header + ["1", "2", "3", "4"], now: t)
            let id = d.ingest(header + ["1", "2", "3", "4", "Hel"], now: t).first?.messageID
            let e = d.ingest(next, now: t)
            XCTAssertEqual(e.map(\.kind), [.final, .reset])
            XCTAssertEqual(e.first, .init(kind: .final, messageID: id ?? -1, text: "Hel"))
        }
        // Scrolled away to older history: nothing new, but the message is over.
        var d = ChangeDetector()
        _ = d.ingest(["3", "4"], now: t)
        _ = d.ingest(["3", "4", "Hel"], now: t)
        XCTAssertEqual(d.ingest(["2", "3", "4"], now: t).map(\.kind), [.final])
        XCTAssertTrue(d.tick(now: t + 5).isEmpty)
    }

    func testReformattedTextIsNotReadAgain() {
        XCTAssertEqual(Delta.newPart(old: "The answer is **bo", new: "The answer is bold now"), "bold now")
        XCTAssertEqual(Delta.newPart(old: "Same text", new: "Same text"), "")
        XCTAssertEqual(Delta.newPart(old: "Building the app", new: "Finished"), "Finished")
    }

    func testFallingBackIsNotANewConnection() {
        var n = ConnectionNews()
        XCTAssertFalse(n.failed(wasConnected: false))
        XCTAssertTrue(n.connected())
        // The network is tried and fails, then Bluetooth connects again.
        XCTAssertFalse(n.failed(wasConnected: false))
        XCTAssertFalse(n.connected())
        // Both fail.
        XCTAssertFalse(n.failed(wasConnected: false))
        XCTAssertTrue(n.failed(wasConnected: false))
        XCTAssertFalse(n.nothingToTry())
        XCTAssertTrue(n.connected())
        // A working link drops.
        XCTAssertTrue(n.failed(wasConnected: true))
        XCTAssertTrue(n.connected())
        XCTAssertFalse(n.nothingToTry())
        XCTAssertFalse(n.failed(wasConnected: false))
        XCTAssertTrue(n.nothingToTry())
    }
}
