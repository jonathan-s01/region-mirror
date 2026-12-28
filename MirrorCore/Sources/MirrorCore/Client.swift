import Foundation
import Network
import CryptoKit

public struct DiscoveredMac: Identifiable, Hashable {
    public var id: String { name }
    public let name: String
    public var endpoint: NWEndpoint?
    public var bluetoothID: UUID?

    public init(name: String, endpoint: NWEndpoint? = nil, bluetoothID: UUID? = nil) {
        self.name = name; self.endpoint = endpoint; self.bluetoothID = bluetoothID
    }

    public var routes: [Route] { (endpoint == nil ? [] : [.network]) + (bluetoothID == nil ? [] : [.bluetooth]) }

    /// One entry per Mac. A Bluetooth name may be cut short, so it matches any full name it starts.
    public static func merge(network: [DiscoveredMac], bluetooth: [UUID: String], paired: [String]) -> [DiscoveredMac] {
        var out = network
        for (id, short) in bluetooth.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            let fits = { (full: String) in full == short || (short.utf8.count >= 8 && full.hasPrefix(short)) }
            if let i = out.firstIndex(where: { fits($0.name) }) { out[i].bluetoothID = id }
            else { out.append(DiscoveredMac(name: paired.first(where: fits) ?? short, bluetoothID: id)) }
        }
        return out.sorted { $0.name < $1.name }
    }
}

public enum LinkKind: String, Sendable {
    case direct = "direct peer-to-peer link"
    case wifi = "Wi-Fi network"
    case wired = "wired network"
    case other = "network"
    case bluetooth = "Bluetooth"
    case none = "no link"
}

/// The phone side.
public final class MirrorClient {
    private let queue = DispatchQueue(label: "regionmirror.client")
    private var browser: NWBrowser?
    private var fc: FrameLink?
    private var central: BLECentral?
    private var networkMacs: [DiscoveredMac] = []
    private var bluetoothMacs: [UUID: String] = [:]
    private var deltas = DeltaState()
    private static let pairedKey = "RegionMirror.pairedMacs"
    private var key: SymmetricKey?
    private var pendingPair: (code: String, name: String)?
    private var macName = ""
    /// Held in memory only: a relaunched phone app has an empty feed, so it wants everything again.
    private var cursor = CatchUpCursor()
    private var liveness = Liveness()
    private var watchdog: DispatchSourceTimer?
    /// Main queue only. Goes up with each connect or disconnect, so news about an earlier connection is dropped.
    private var attempt = 0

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
    }

    public func isPaired(with mac: String) -> Bool { KeyStore.get(account: "mac.\(mac)") != nil }

    public func forget(_ mac: String) {
        KeyStore.delete(account: "mac.\(mac)")
        UserDefaults.standard.set(pairedNames.filter { $0 != mac }, forKey: Self.pairedKey)
    }

    /// Kept to recognise a Mac whose Bluetooth name is cut short.
    private var pairedNames: [String] { UserDefaults.standard.stringArray(forKey: Self.pairedKey) ?? [] }

    private func remember(_ mac: String) {
        if !pairedNames.contains(mac) { UserDefaults.standard.set(pairedNames + [mac], forKey: Self.pairedKey) }
    }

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
            self?.networkMacs = macs
            self?.reportMacs()
        }
        b.start(queue: queue)
        browser = b
    }

    public func stopBrowsing() { browser?.cancel(); browser = nil }

    private func reportMacs() {
        let macs = DiscoveredMac.merge(network: networkMacs, bluetooth: bluetoothMacs, paired: pairedNames)
        main { self.onMacs?(macs) }
    }

    /// Turns the Bluetooth fallback on or off. Turning it on asks for Bluetooth permission the first time.
    public func setBluetooth(_ on: Bool) {
        queue.async {
            if on, self.central == nil {
                let c = BLECentral(queue: self.queue)
                c.onFound = { [weak self] found in self?.bluetoothMacs = found; self?.reportMacs() }
                self.central = c
            } else if !on {
                self.central?.stop()
                self.central = nil
                self.bluetoothMacs = [:]
                self.reportMacs()
            }
        }
    }

    /// Browsing can die while the app is suspended, so start it afresh on return.
    public func restartBrowsing() {
        stopBrowsing(); startBrowsing()
        queue.async { self.central?.restart() }
    }

    /// Connect over `route`, pairing first if a code is given.
    public func connect(_ mac: DiscoveredMac, over route: Route, code: String? = nil) {
        disconnect()
        let attempt = attempt
        queue.async {
            switch route {
            case .network:
                guard let e = mac.endpoint else { break }
                self.open(FramedConnection(NWConnection(to: e, using: .mirror())), name: mac.name, code: code, attempt: attempt)
                return
            case .bluetooth:
                guard let id = mac.bluetoothID, let link = self.central?.open(id) else { break }
                self.open(link, name: mac.name, code: code, attempt: attempt)
                return
            }
            self.report(attempt) { self.onConnection?(.failed("Could not connect")) }
        }
    }

    public func connect(endpoint: NWEndpoint, name: String, code: String?) {
        connect(DiscoveredMac(name: name, endpoint: endpoint), over: .network, code: code)
    }

    private func open(_ link: FrameLink, name shortName: String, code: String?, attempt: Int) {
        var name = shortName
        let fc = link
        self.fc = fc
        self.deltas = DeltaState()
        var codeKey: SymmetricKey?
        if let code { codeKey = MirrorCrypto.key(fromCode: code) }
        var stage = 0
        self.report(attempt) { self.onConnection?(.connecting(name)) }
        fc.onKind = { [weak self] k in self?.report(attempt) { self?.onLink?(k) } }
        fc.onActivity = { [weak self] in self?.liveness.heard(ping: false) }
        fc.onReady = { [weak self] in
            guard let self else { return }
            if let full = fc.peerName { name = full }
            self.macName = name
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
                    self.report(attempt) { self.onConnection?(.needsPairing(name)) }
                    self.fc = nil
                    fc.onClose = nil
                    fc.cancel()
                }
            } catch { fc.cancel() }
        }
        fc.onFrame = { [weak self] data in
            guard let self, self.fc === fc else { return }
            self.liveness.heard(ping: false)
            if stage == 0 {
                stage = 1
                guard let status = data.first else { fc.cancel(); return }
                switch status {
                case 0x00:
                    guard let codeKey, let raw = try? MirrorCrypto.open(data.dropFirst(), key: codeKey) else { fc.cancel(); return }
                    KeyStore.set(raw, account: "mac.\(name)")
                    self.remember(name)
                    let k = SymmetricKey(data: raw)
                    self.key = k
                    self.sendSealed(self.resumeMessage())
                case 0x01:
                    // Only answers a resume. Anyone can send this byte, so it does not complete a pairing.
                    guard codeKey == nil else { fc.cancel(); return }
                default:
                    self.report(attempt) { self.onConnection?(codeKey == nil ? .needsPairing(name) : .failed("Wrong or expired code")) }
                    self.fc = nil
                    fc.onClose = nil
                    fc.cancel()
                    return
                }
                self.liveness.authenticated = true
                self.report(attempt) { self.onConnection?(.connected(name)) }
                return
            }
            // Not from the paired Mac, or damaged. The Mac treats the phone the same way.
            guard let key = self.key, let packed = try? MirrorCrypto.open(data, key: key) else { fc.cancel(); return }
            guard let plain = try? Packing.unpack(packed),
                  var msg = try? Coding.dec.decode(ServerMessage.self, from: plain) else { return }
            if case .update(let u) = msg {
                // A delta that does not fit means the two ends disagree. Reconnecting starts afresh.
                guard let whole = try? self.deltas.decode(u) else { fc.cancel(); return }
                msg = .update(whole)
            }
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
                    self.report(attempt) { self.onLink?(.none); self.onConnection?(.incompatible(text)) }
                    return
                }
                self.cursor.hello(epoch: ep)
            case .update(let u):
                self.cursor.saw(u.seq)
            case .ping:
                self.liveness.heard(ping: true)
                self.sendSealed(.ping)
                return
            default: break
            }
            self.main { self.onServer?(msg) }
        }
        fc.onClose = { [weak self] err in
            guard let self, self.fc === fc else { return }
            self.fc = nil
            self.report(attempt) {
                self.onLink?(.none)
                self.onConnection?(err == nil ? .idle : .failed("Connection lost"))
            }
        }
        fc.start(queue: self.queue)
        self.watch(fc, attempt)
    }

    private func watch(_ watched: FrameLink, _ attempt: Int) {
        watchdog?.cancel()
        liveness = Liveness()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in
            guard let self, self.fc === watched else { t.cancel(); return }
            guard self.liveness.isDead() else { return }
            let text = self.liveness.authenticated ? "Connection lost" : "Could not connect"
            t.cancel()
            self.fc = nil
            watched.onClose = nil
            watched.cancel()
            self.report(attempt) { self.onLink?(.none); self.onConnection?(.failed(text)) }
        }
        t.resume()
        watchdog = t
    }

    private func resumeMessage() -> ClientMessage {
        .resume(epoch: cursor.epoch, lastSeq: cursor.lastSeq, version: Wire.version, minVersion: Wire.minVersion)
    }

    public func requestResend(regionID: String) { queue.async { self.sendSealed(.resend(regionID: regionID)) } }

    public func disconnect() {
        attempt += 1
        queue.sync {
            watchdog?.cancel(); watchdog = nil
            let f = fc; fc = nil
            f?.onActivity = nil
            f?.onClose = nil
            f?.cancel()
        }
    }

    private func sendSealed(_ m: ClientMessage) {
        guard let fc, let key, let d = try? Coding.enc.encode(m), let s = try? MirrorCrypto.seal(d, key: key) else { return }
        fc.send(s)
    }

    private func report(_ attempt: Int, _ f: @escaping () -> Void) {
        main { if self.attempt == attempt { f() } }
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
