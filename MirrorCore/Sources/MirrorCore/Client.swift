import Foundation
import Network
import CryptoKit

public struct DiscoveredMac: Identifiable, Hashable {
    public var id: String { name }
    public let name: String
    public let endpoint: NWEndpoint
    public static func == (a: Self, b: Self) -> Bool { a.name == b.name }
    public func hash(into h: inout Hasher) { h.combine(name) }
}

public enum LinkKind: String, Sendable {
    case direct = "direct peer-to-peer link"
    case wifi = "Wi-Fi network"
    case wired = "wired network"
    case other = "network"
    case none = "no link"
}

/// The phone side.
public final class MirrorClient {
    private let queue = DispatchQueue(label: "regionmirror.client")
    private var browser: NWBrowser?
    private var fc: FramedConnection?
    private var key: SymmetricKey?
    private var pendingPair: (code: String, name: String)?
    private var macName = ""
    private var epoch = ""
    private var lastSeq: UInt64 = 0

    public let deviceID: String
    public let deviceName: String

    /// All callbacks arrive on the main queue.
    public var onMacs: (([DiscoveredMac]) -> Void)?
    public var onServer: ((ServerMessage) -> Void)?
    public var onConnection: ((ConnectionState) -> Void)?
    public var onLink: ((LinkKind) -> Void)?

    public enum ConnectionState: Equatable {
        case idle, connecting(String), connected(String), failed(String), needsPairing(String)
        /// The two apps speak incompatible protocol versions. Do not retry.
        case incompatible(String)
    }

    public init(deviceName: String) {
        self.deviceName = deviceName
        if let id = UserDefaults.standard.string(forKey: "RegionMirror.deviceID") { deviceID = id }
        else { deviceID = UUID().uuidString; UserDefaults.standard.set(deviceID, forKey: "RegionMirror.deviceID") }
        epoch = UserDefaults.standard.string(forKey: "RegionMirror.epoch") ?? ""
        lastSeq = UInt64(UserDefaults.standard.integer(forKey: "RegionMirror.lastSeq"))
    }

    public func isPaired(with mac: String) -> Bool { KeyStore.get(account: "mac.\(mac)") != nil }

    public func forget(_ mac: String) { KeyStore.delete(account: "mac.\(mac)") }

    public func startBrowsing() {
        guard browser == nil else { return }
        let params = NWParameters()
        params.includePeerToPeer = true
        let b = NWBrowser(for: .bonjour(type: Wire.serviceType, domain: nil), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let macs: [DiscoveredMac] = results.compactMap {
                if case .service(let name, _, _, _) = $0.endpoint { return DiscoveredMac(name: name, endpoint: $0.endpoint) }
                return nil
            }.sorted { $0.name < $1.name }
            DispatchQueue.main.async { self?.onMacs?(macs) }
        }
        b.start(queue: queue)
        browser = b
    }

    public func stopBrowsing() { browser?.cancel(); browser = nil }

    /// Connect and pair with the code shown on the Mac.
    public func pair(with mac: DiscoveredMac, code: String) {
        connect(endpoint: mac.endpoint, name: mac.name, code: code)
    }

    /// Reconnect to a Mac that is already paired.
    public func resume(_ mac: DiscoveredMac) {
        connect(endpoint: mac.endpoint, name: mac.name, code: nil)
    }

    public func connect(endpoint: NWEndpoint, name: String, code: String?) {
        disconnect()
        queue.async {
            self.macName = name
            let params = NWParameters.tcp
            params.includePeerToPeer = true
            let fc = FramedConnection(NWConnection(to: endpoint, using: params))
            self.fc = fc
            var codeKey: SymmetricKey?
            if let code { codeKey = MirrorCrypto.key(fromCode: code) }
            var stage = 0
            self.main { self.onConnection?(.connecting(name)) }
            fc.onPath = { [weak self] p in
                let k = Self.link(p)
                self?.main { self?.onLink?(k) }
            }
            fc.onReady = { [weak self] in
                guard let self else { return }
                do {
                    if let codeKey {
                        let hello = try Coding.enc.encode(PairedDevice(id: self.deviceID, name: self.deviceName))
                        fc.send(Data([0]) + (try MirrorCrypto.seal(hello, key: codeKey)))
                    } else if let raw = KeyStore.get(account: "mac.\(name)") {
                        let k = SymmetricKey(data: raw)
                        let msg = try Coding.enc.encode(self.resumeMessage())
                        fc.send(Data([1]) + Data(self.deviceID.utf8) + (try MirrorCrypto.seal(msg, key: k)))
                        self.key = k
                    } else {
                        self.main { self.onConnection?(.needsPairing(name)) }
                        fc.cancel()
                    }
                } catch { fc.cancel() }
            }
            fc.onFrame = { [weak self] data in
                guard let self else { return }
                if stage == 0 {
                    stage = 1
                    guard let status = data.first else { fc.cancel(); return }
                    switch status {
                    case 0x00:
                        guard let codeKey, let raw = try? MirrorCrypto.open(data.dropFirst(), key: codeKey) else { fc.cancel(); return }
                        KeyStore.set(raw, account: "mac.\(name)")
                        let k = SymmetricKey(data: raw)
                        self.key = k
                        self.sendSealed(self.resumeMessage())
                    case 0x01: break
                    default:
                        self.main { self.onConnection?(codeKey == nil ? .needsPairing(name) : .failed("Wrong or expired code")) }
                        self.fc = nil
                        fc.onClose = nil
                        fc.cancel()
                        return
                    }
                    self.main { self.onConnection?(.connected(name)) }
                    return
                }
                guard let key = self.key, let plain = try? MirrorCrypto.open(data, key: key),
                      let msg = try? Coding.dec.decode(ServerMessage.self, from: plain) else { return }
                switch msg {
                case .hello(let ep, _, _, let v, let m):
                    let compat = Compatibility.check(peerVersion: v, peerMinVersion: m)
                    guard compat == .ok else {
                        let text = compat == .peerTooNew
                            ? "\(name) runs a newer version. Update Region Mirror on this device."
                            : "\(name) runs an older version. Update Region Mirror on the Mac."
                        self.fc = nil
                        fc.onClose = nil
                        fc.cancel()
                        self.main { self.onLink?(.none); self.onConnection?(.incompatible(text)) }
                        return
                    }
                    self.epoch = ep
                    UserDefaults.standard.set(ep, forKey: "RegionMirror.epoch")
                case .update(let u):
                    if u.seq > self.lastSeq {
                        self.lastSeq = u.seq
                        UserDefaults.standard.set(Int(u.seq), forKey: "RegionMirror.lastSeq")
                    }
                default: break
                }
                self.main { self.onServer?(msg) }
            }
            fc.onClose = { [weak self] err in
                guard let self, self.fc === fc else { return }
                self.fc = nil
                self.main {
                    self.onLink?(.none)
                    self.onConnection?(err == nil ? .idle : .failed("Connection lost"))
                }
            }
            fc.start(queue: self.queue)
        }
    }

    private func resumeMessage() -> ClientMessage {
        .resume(epoch: epoch, lastSeq: lastSeq, version: Wire.version, minVersion: Wire.minVersion)
    }

    public func requestResend(regionID: String) { queue.async { self.sendSealed(.resend(regionID: regionID)) } }

    public func disconnect() {
        queue.sync {
            let f = fc; fc = nil
            f?.onClose = nil
            f?.cancel()
        }
    }

    private func sendSealed(_ m: ClientMessage) {
        guard let fc, let key, let d = try? Coding.enc.encode(m), let s = try? MirrorCrypto.seal(d, key: key) else { return }
        fc.send(s)
    }

    private func main(_ f: @escaping () -> Void) { DispatchQueue.main.async(execute: f) }

    static func link(_ p: NWPath) -> LinkKind {
        guard let i = p.availableInterfaces.first else { return .none }
        if i.name.hasPrefix("awdl") || i.name.hasPrefix("llw") { return .direct }
        switch i.type {
        case .wifi: return .wifi
        case .wiredEthernet: return .wired
        default: return .other
        }
    }
}
