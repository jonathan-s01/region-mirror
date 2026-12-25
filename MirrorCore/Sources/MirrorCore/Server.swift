import Foundation
import Network
import CryptoKit

public struct PairedDevice: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
}

/// The Mac side. Advertises over Bonjour with peer-to-peer enabled, so it works on the same
/// network and over the direct Apple wireless link.
public final class MirrorServer {
    public let epoch = UUID().uuidString
    public let macName: String
    private let queue = DispatchQueue(label: "regionmirror.server")
    private var listener: NWListener?
    private var sessions: [ObjectIdentifier: Session] = [:]
    private var pairing: (code: String, key: SymmetricKey, expires: Date, attempts: Int)?
    private var regions: [RegionInfo] = []
    private var ring: [Update] = []
    private var seq: UInt64 = 0
    private let ringLimit = 500

    /// Called on the main queue.
    public var onConnectedDevices: (([String]) -> Void)?
    public var onPaired: ((String) -> Void)?
    public var onResendRequest: ((String) -> Void)?
    public var onState: ((String) -> Void)?
    public var onVersionMismatch: ((String, Compatibility) -> Void)?

    private static let devicesKey = "RegionMirror.pairedDevices"

    public init(macName: String) { self.macName = macName }

    public var pairedDevices: [PairedDevice] {
        get {
            guard let d = UserDefaults.standard.data(forKey: Self.devicesKey),
                  let v = try? JSONDecoder().decode([PairedDevice].self, from: d) else { return [] }
            return v
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: Self.devicesKey) }
    }

    public func forget(_ id: String) {
        pairedDevices.removeAll { $0.id == id }
        KeyStore.delete(account: "device.\(id)")
    }

    /// `port` is only for tests. Normal use leaves it nil and relies on Bonjour.
    public func start(port: NWEndpoint.Port? = nil) throws {
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let l = try port.map { try NWListener(using: params, on: $0) } ?? NWListener(using: params)
        if port == nil { l.service = NWListener.Service(name: macName, type: Wire.serviceType) }
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        l.stateUpdateHandler = { [weak self] st in
            let text: String
            switch st {
            case .ready: text = "Ready"
            case .failed(let e): text = "Failed: \(e)"
            case .waiting(let e): text = "Waiting: \(e)"
            default: return
            }
            DispatchQueue.main.async { self?.onState?(text) }
        }
        l.start(queue: queue)
        listener = l
    }

    public var boundPort: NWEndpoint.Port? { listener?.port }

    public func stop() {
        queue.sync {
            listener?.cancel(); listener = nil
            sessions.values.forEach { $0.fc.cancel() }
            sessions.removeAll()
        }
    }

    /// Starts a pairing window and returns the 6-digit code.
    public func beginPairing() -> String {
        let code = MirrorCrypto.randomCode()
        queue.sync { pairing = (code, MirrorCrypto.key(fromCode: code), Date().addingTimeInterval(120), 0) }
        return code
    }

    public func endPairing() { queue.sync { pairing = nil } }

    // MARK: publishing

    public func setRegions(_ r: [RegionInfo]) {
        queue.async {
            self.regions = r
            self.broadcast(.regions(r))
        }
    }

    public func setStatus(regionID: String, status: RegionStatus) {
        queue.async { self.broadcast(.status(regionID: regionID, status: status)) }
    }

    public func publish(regionID: String, kind: Update.Kind, messageID: Int, text: String) {
        queue.async {
            self.seq += 1
            let u = Update(seq: self.seq, regionID: regionID, kind: kind, messageID: messageID,
                           text: text, time: Date().timeIntervalSince1970)
            self.ring.append(u)
            if self.ring.count > self.ringLimit { self.ring.removeFirst(self.ring.count - self.ringLimit) }
            self.broadcast(.update(u))
        }
    }

    // MARK: connections

    fileprivate final class Session {
        let fc: FramedConnection
        var key: SymmetricKey?
        var deviceName = ""
        var gotFirst = false
        /// Set once catch-up has been sent, so live updates cannot overtake it.
        var live = false
        init(_ fc: FramedConnection) { self.fc = fc }
    }

    private func accept(_ c: NWConnection) {
        let fc = FramedConnection(c)
        let s = Session(fc)
        let id = ObjectIdentifier(s)
        sessions[id] = s
        fc.onFrame = { [weak self, weak s] data in
            guard let self, let s else { return }
            self.handle(data, session: s)
        }
        fc.onClose = { [weak self] _ in
            self?.queue.async { self?.sessions[id] = nil; self?.notifyDevices() }
        }
        fc.start(queue: queue)
    }

    private func handle(_ data: Data, session s: Session) {
        if !s.gotFirst {
            s.gotFirst = true
            authenticate(data, session: s)
            return
        }
        guard let key = s.key, let plain = try? MirrorCrypto.open(data, key: key),
              let msg = try? Coding.dec.decode(ClientMessage.self, from: plain) else {
            s.fc.cancel(); return
        }
        switch msg {
        case .resume(let ep, let last, let v, let m): sendCatchUp(s, epoch: ep, lastSeq: last, version: v, minVersion: m)
        case .resend(let id): DispatchQueue.main.async { self.onResendRequest?(id) }
        case .ping: break
        }
    }

    private func reject(_ s: Session) {
        s.fc.send(Data([0xFF]))
        queue.asyncAfter(deadline: .now() + 0.3) { s.fc.cancel() }
    }

    private func authenticate(_ data: Data, session s: Session) {
        guard let mode = data.first else { reject(s); return }
        let rest = data.dropFirst()
        if mode == 0 {
            guard var p = pairing, p.expires > Date(), p.attempts < 5 else { reject(s); return }
            p.attempts += 1
            pairing = p
            guard let plain = try? MirrorCrypto.open(Data(rest), key: p.key),
                  let hello = try? Coding.dec.decode(PairedDevice.self, from: plain) else { reject(s); return }
            let session = MirrorCrypto.newSessionKey()
            let raw = session.withUnsafeBytes { Data($0) }
            KeyStore.set(raw, account: "device.\(hello.id)")
            var list = pairedDevices.filter { $0.id != hello.id }
            list.append(hello)
            pairedDevices = list
            guard let sealed = try? MirrorCrypto.seal(raw, key: p.key) else { reject(s); return }
            pairing = nil
            s.key = session
            s.deviceName = hello.name
            s.fc.send(Data([0x00]) + sealed)
            DispatchQueue.main.async { self.onPaired?(hello.name) }
        } else if mode == 1 {
            guard rest.count > 36, let id = String(data: rest.prefix(36), encoding: .utf8),
                  let raw = KeyStore.get(account: "device.\(id)") else { reject(s); return }
            let key = SymmetricKey(data: raw)
            guard let plain = try? MirrorCrypto.open(Data(rest.dropFirst(36)), key: key),
                  let msg = try? Coding.dec.decode(ClientMessage.self, from: plain),
                  case .resume(let ep, let last, let v, let m) = msg else { reject(s); return }
            s.key = key
            s.deviceName = pairedDevices.first { $0.id == id }?.name ?? "Phone"
            s.fc.send(Data([0x01]))
            sendCatchUp(s, epoch: ep, lastSeq: last, version: v, minVersion: m)
        } else {
            reject(s)
        }
        notifyDevices()
    }

    private func sendCatchUp(_ s: Session, epoch: String, lastSeq: UInt64, version: Int?, minVersion: Int?) {
        send(.hello(epoch: self.epoch, seq: seq, macName: macName, version: Wire.version, minVersion: Wire.minVersion), to: s)
        let compat = Compatibility.check(peerVersion: version, peerMinVersion: minVersion)
        guard compat == .ok else {
            // The phone reads our version from the hello and says which app to update.
            let name = s.deviceName
            s.key = nil
            queue.asyncAfter(deadline: .now() + 0.5) { s.fc.cancel() }
            DispatchQueue.main.async { self.onVersionMismatch?(name, compat) }
            return
        }
        s.live = true
        send(.regions(regions), to: s)
        let from = epoch == self.epoch ? lastSeq : 0
        for var u in ring where u.seq > from {
            u.replay = true
            send(.update(u), to: s)
        }
    }

    private func send(_ m: ServerMessage, to s: Session) {
        guard let key = s.key, let d = try? Coding.enc.encode(m), let sealed = try? MirrorCrypto.seal(d, key: key) else { return }
        s.fc.send(sealed)
    }

    private func broadcast(_ m: ServerMessage) {
        for s in sessions.values where s.key != nil && s.live { send(m, to: s) }
    }

    private func notifyDevices() {
        let names = sessions.values.filter { $0.key != nil }.map { $0.deviceName }
        DispatchQueue.main.async { self.onConnectedDevices?(names) }
    }
}
