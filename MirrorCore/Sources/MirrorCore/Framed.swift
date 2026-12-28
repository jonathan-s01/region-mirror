import Foundation
import Network

/// An NWConnection that sends and receives length-prefixed frames.
final class FramedConnection: FrameLink {
    let conn: NWConnection
    private var buffer = FrameBuffer()
    var onFrame: ((Data) -> Void)?
    var onClose: ((Error?) -> Void)?
    var onReady: (() -> Void)?
    var onKind: ((LinkKind) -> Void)?
    var onActivity: (() -> Void)?
    var onDrain: (() -> Void)?
    var compact: Bool { false }
    var isBusy: Bool { false }
    var peerName: String? { nil }
    private var closed = false

    init(_ conn: NWConnection) { self.conn = conn }

    func start(queue: DispatchQueue) {
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready: self.onReady?(); self.receive()
            case .failed(let e): self.finish(e)
            case .cancelled: self.finish(nil)
            default: break
            }
        }
        conn.pathUpdateHandler = { [weak self] p in self?.onKind?(MirrorClient.link(p)) }
        conn.start(queue: queue)
    }

    func send(_ payload: Data) {
        conn.send(content: FrameBuffer.frame(payload), completion: .contentProcessed { [weak self] err in
            if let err { self?.finish(err) }
        })
    }

    func cancel() { conn.cancel() }

    private func finish(_ e: Error?) {
        guard !closed else { return }
        closed = true
        conn.cancel()
        let closedHandler = onClose
        // The handlers hold on to the connection, so let go of them.
        onReady = nil; onFrame = nil; onClose = nil; onKind = nil; onActivity = nil; onDrain = nil
        closedHandler?(e)
    }

    private func receive() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data { self.buffer.append(data); self.onActivity?() }
            do {
                while let f = try self.buffer.next() { self.onFrame?(f) }
            } catch { self.conn.cancel(); return }
            if let error { self.finish(error); return }
            if isComplete { self.conn.cancel(); return }
            self.receive()
        }
    }
}

extension NWParameters {
    /// TCP over any link, including the direct Apple one, with keepalives so a vanished peer is noticed.
    static func mirror() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        tcp.keepaliveInterval = 3
        tcp.keepaliveCount = 3
        tcp.noDelay = true
        let p = NWParameters(tls: nil, tcp: tcp)
        p.includePeerToPeer = true
        return p
    }
}

enum Coding {
    static let enc = JSONEncoder()
    static let dec = JSONDecoder()
}
