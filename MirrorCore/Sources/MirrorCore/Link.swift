import Foundation

/// Carries whole frames between the Mac and a phone, whatever is underneath.
/// Everything is called on the queue passed to `start`.
protocol FrameLink: AnyObject {
    var onReady: (() -> Void)? { get set }
    var onFrame: ((Data) -> Void)? { get set }
    var onClose: ((Error?) -> Void)? { get set }
    /// The kind of link in use, once known or when it changes.
    var onKind: ((LinkKind) -> Void)? { get set }
    /// Bytes arrived, even if not yet a whole frame.
    var onActivity: (() -> Void)? { get set }
    /// Everything queued has been handed to the radio.
    var onDrain: (() -> Void)? { get set }
    /// True on slow links, where messages should be made as small as possible.
    var compact: Bool { get }
    var isBusy: Bool { get }
    /// The full name of the Mac, if the link learns it while connecting.
    var peerName: String? { get }
    func start(queue: DispatchQueue)
    func send(_ frame: Data)
    func cancel()
}

/// Turns a stream of frames into small numbered chunks and back.
struct ChunkWriter {
    static let close: UInt8 = 0x80
    private var pending = Data()
    private var counter: UInt8 = 0

    var isEmpty: Bool { pending.isEmpty }
    mutating func add(_ frame: Data) { pending.append(FrameBuffer.frame(frame)) }

    /// The next chunk of at most `limit` bytes. Call `sent` once it has gone.
    func peek(limit: Int) -> Data? {
        guard !pending.isEmpty, limit > 1 else { return nil }
        return Data([counter]) + pending.prefix(limit - 1)
    }

    mutating func sent(_ chunk: Data) {
        pending = Data(pending.dropFirst(chunk.count - 1))
        counter = (counter + 1) & 0x7F
    }
}

struct ChunkReader {
    private var buffer = FrameBuffer()
    private var expected: UInt8 = 0

    /// The frames completed by this chunk. Throws if the peer closed or a chunk went missing.
    mutating func read(_ chunk: Data) throws -> [Data] {
        guard let n = chunk.first, n == expected else { throw MirrorError.protocolViolation }
        expected = (expected + 1) & 0x7F
        buffer.append(Data(chunk.dropFirst()))
        var out: [Data] = []
        while let f = try buffer.next() { out.append(f) }
        return out
    }
}

/// A frame link over anything that moves small packets in order, such as a Bluetooth characteristic.
class ChunkedLink: FrameLink {
    var onReady: (() -> Void)?
    var onFrame: ((Data) -> Void)?
    var onClose: ((Error?) -> Void)?
    var onKind: ((LinkKind) -> Void)?
    var onActivity: (() -> Void)?
    var onDrain: (() -> Void)?
    var compact: Bool { true }
    var peerName: String?

    /// The largest packet the radio takes.
    var maxChunk: () -> Int = { 20 }
    /// Sends one packet, or returns false if the radio is busy. Call `pump` when it is free again.
    var write: (Data) -> Bool = { _ in false }
    var disconnect: () -> Void = {}

    private var writer = ChunkWriter()
    private var reader = ChunkReader()
    private(set) var closed = false

    var isBusy: Bool { !writer.isEmpty }
    func start(queue: DispatchQueue) {}

    func ready() {
        guard !closed else { return }
        onKind?(.bluetooth)
        onReady?()
    }

    func send(_ frame: Data) {
        guard !closed else { return }
        writer.add(frame)
        pump()
    }

    func pump() {
        guard !closed, !writer.isEmpty else { return }
        while let chunk = writer.peek(limit: maxChunk()), write(chunk) { writer.sent(chunk) }
        if writer.isEmpty { onDrain?() }
    }

    func received(_ chunk: Data) {
        guard !closed else { return }
        if chunk.first == ChunkWriter.close { finish(nil); return }
        do {
            let frames = try reader.read(chunk)
            onActivity?()
            frames.forEach { onFrame?($0) }
        } catch { finish(error) }
    }

    func cancel() {
        guard !closed else { return }
        _ = write(Data([ChunkWriter.close]))
        finish(nil)
    }

    /// The radio connection is gone, or the link is being dropped.
    func finish(_ error: Error?) {
        guard !closed else { return }
        closed = true
        disconnect()
        let closedHandler = onClose
        // The handlers hold on to the link, so let go of them.
        onReady = nil; onFrame = nil; onClose = nil; onKind = nil; onActivity = nil; onDrain = nil
        closedHandler?(error)
    }
}
