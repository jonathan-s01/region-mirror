import SwiftUI
import AVFoundation
import MirrorCore

enum AnnounceMode: String, CaseIterable, Codable {
    case off = "Silent", announce = "Announce new message", read = "Read full text"
}
enum StreamMode: String, CaseIterable, Codable {
    case partials = "Read as it arrives", final = "Wait for the end"
}

struct RegionSettings: Codable {
    var announce: AnnounceMode = .announce
    var stream: StreamMode = .final
}

struct FeedItem: Identifiable, Equatable {
    var id: Int            // messageID
    var text: String
    var isFinal: Bool
    var isReset = false
    var read = false
    var time: Date
}

@MainActor
final class Model: ObservableObject {
    @Published var macs: [DiscoveredMac] = []
    @Published var state: MirrorClient.ConnectionState = .idle
    @Published var link: LinkKind = .none
    @Published var regions: [RegionInfo] = []
    @Published var feeds: [String: [FeedItem]] = [:]
    @Published var settings: [String: RegionSettings] = [:] { didSet { saveSettings() } }
    @Published var selected: String?
    @AppStorage("keepAwake") var keepAwake = true
    @AppStorage("historyLimit") var historyLimit = 200

    let client = MirrorClient(deviceName: UIDevice.current.name)
    private let synth = AVSpeechSynthesizer()
    private var spoken: Set<String> = []
    private var lastStatus: [String: RegionStatus] = [:]
    private var reconnect: DispatchWorkItem?
    private var target: DiscoveredMac?
    /// Set on a protocol version mismatch, which stops automatic reconnecting until the person retries.
    private var incompatible: String?
    /// Set by Disconnect, so the next Bonjour change does not connect again.
    private var disconnected = false
    private var pairingInProgress = false

    init() {
        if let d = UserDefaults.standard.data(forKey: "regionSettings"),
           let s = try? JSONDecoder().decode([String: RegionSettings].self, from: d) { settings = s }
        client.onMacs = { [weak self] in self?.macsChanged($0) }
        client.onServer = { [weak self] in self?.handle($0) }
        client.onConnection = { [weak self] in self?.connectionChanged($0) }
        client.onLink = { [weak self] k in
            guard let self, k != self.link else { return }
            self.link = k
            if k != .none, case .connected = self.state { self.say("Now on \(k.rawValue)") }
        }
        client.startBrowsing()
    }

    private func saveSettings() {
        UserDefaults.standard.set(try? JSONEncoder().encode(settings), forKey: "regionSettings")
    }

    func settings(for id: String) -> RegionSettings { settings[id] ?? RegionSettings() }

    // MARK: connection

    private func macsChanged(_ list: [DiscoveredMac]) {
        macs = list
        guard case .connected = state else {
            if case .connecting = state { return }
            if incompatible != nil || disconnected { return }
            if case .needsPairing = state { return }
            if let m = list.first(where: { client.isPaired(with: $0.name) }) { connect(m) }
            return
        }
    }

    func connect(_ m: DiscoveredMac) {
        incompatible = nil
        disconnected = false
        pairingInProgress = false
        target = m
        client.resume(m)
    }

    func pair(_ m: DiscoveredMac, code: String) {
        incompatible = nil
        disconnected = false
        pairingInProgress = true
        target = m
        client.pair(with: m, code: code)
    }

    func disconnect() {
        target = nil; disconnected = true
        reconnect?.cancel()
        client.disconnect(); state = .idle; link = .none
    }

    /// Called when the app comes back to the front.
    func becameActive() {
        client.restartBrowsing()
    }

    private func connectionChanged(_ s: MirrorClient.ConnectionState) {
        let was = state
        state = s
        UIApplication.shared.isIdleTimerDisabled = keepAwake && { if case .connected = s { return true }; return false }()
        switch s {
        case .connected(let n):
            pairingInProgress = false
            if was != s { say("Connected to \(n)") }
        case .needsPairing(let n):
            say("\(n) needs pairing again")
        case .incompatible(let m):
            target = nil
            reconnect?.cancel()
            incompatible = m
            say(m)
        case .failed, .idle:
            if case .connected = was { say("Connection lost") }
            // The pairing sheet has closed by now, so say why it failed.
            if pairingInProgress, case .failed(let m) = s { pairingInProgress = false; say(m) }
            scheduleReconnect()
        default: break
        }
    }

    private func scheduleReconnect() {
        reconnect?.cancel()
        guard let t = target, client.isPaired(with: t.name) else { return }
        let w = DispatchWorkItem { [weak self] in
            guard let self, let m = self.macs.first(where: { $0.name == t.name }) else { return }
            if case .connected = self.state { return }
            self.client.resume(m)
        }
        reconnect = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: w)
    }

    // MARK: messages

    private func handle(_ m: ServerMessage) {
        switch m {
        case .hello: break
        case .regions(let r):
            regions = r
            for x in r where lastStatus[x.id] == nil { lastStatus[x.id] = x.status }
            if selected == nil { selected = r.first?.id }
        case .status(let id, let s):
            if let i = regions.firstIndex(where: { $0.id == id }) { regions[i].status = s }
            if lastStatus[id] != s, let name = regions.first(where: { $0.id == id })?.name {
                say("\(name), \(s.spoken)")
            }
            lastStatus[id] = s
        case .update(let u): apply(u)
        case .ping: break
        }
    }

    private func apply(_ u: Update) {
        var feed = feeds[u.regionID] ?? []
        let isNew = !feed.contains { $0.id == u.messageID }
        let old = feed.first { $0.id == u.messageID }?.text
        let viewing = selected == u.regionID && UIApplication.shared.applicationState == .active
        var item = FeedItem(id: u.messageID, text: u.text, isFinal: u.kind != .partial,
                            isReset: u.kind == .reset, read: u.kind == .reset || viewing, time: Date(timeIntervalSince1970: u.time))
        if let i = feed.firstIndex(where: { $0.id == u.messageID }) {
            item.read = feed[i].read || viewing
            feed[i] = item
        } else { feed.append(item) }
        if feed.count > historyLimit { feed.removeFirst(feed.count - historyLimit) }
        feeds[u.regionID] = feed

        guard !u.replay, u.kind != .reset else { return }
        let s = settings(for: u.regionID)
        let name = regions.first { $0.id == u.regionID }?.name ?? "region"
        switch s.announce {
        case .off: break
        case .announce:
            if isNew { say("New message in \(name)") }
        case .read:
            if s.stream == .partials {
                let d = Delta.newPart(old: old, new: u.text)
                if !d.isEmpty { say(d) }
            } else if u.kind == .final {
                say(u.text)
            }
        }
    }

    // MARK: reading

    /// Shows the next (or previous) region and says which it is.
    func stepRegion(_ step: Int) {
        guard let id = RegionStepper.id(in: regions.map(\.id), from: selected, step: step),
              let r = regions.first(where: { $0.id == id }) else { return }
        selected = id
        var s = "\(r.name), \(r.status.spoken)"
        if unread(id) > 0 { s += ", \(unread(id)) unread" }
        // Let the new screen settle, or its focus change cuts the announcement off.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.say(s) }
    }

    func unread(_ id: String) -> Int { feeds[id]?.filter { !$0.read }.count ?? 0 }

    func markAllRead(_ id: String) {
        guard var f = feeds[id] else { return }
        for i in f.indices { f[i].read = true }
        feeds[id] = f
    }

    func markRead(_ region: String, _ msg: Int) {
        guard var f = feeds[region], let i = f.firstIndex(where: { $0.id == msg }) else { return }
        f[i].read = true
        feeds[region] = f
    }

    func say(_ text: String) {
        if UIAccessibility.isVoiceOverRunning {
            let a = NSMutableAttributedString(string: text)
            a.addAttribute(.accessibilitySpeechQueueAnnouncement, value: true, range: NSRange(location: 0, length: a.length))
            UIAccessibility.post(notification: .announcement, argument: a)
        } else {
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
            synth.speak(AVSpeechUtterance(string: text))
        }
    }
}
