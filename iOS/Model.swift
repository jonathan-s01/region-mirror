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
    @Published var state: MirrorClient.ConnectionState = .idle { didSet { updateIdleTimer() } }
    @Published var link: LinkKind = .none
    @Published var regions: [RegionInfo] = []
    @Published var feeds: [String: [FeedItem]] = [:]
    @Published var settings: [String: RegionSettings] = [:] { didSet { saveSettings() } }
    @Published var selected: String?
    @AppStorage("keepAwake") var keepAwake = true
    @AppStorage("historyLimit") var historyLimit = 200
    @AppStorage("bluetooth") var bluetooth = true
    private var chooser = LinkChooser()
    /// The route of the current or last attempt.
    private var route: Route?
    private var ticker: Timer?
    private var spokenLink: LinkKind = .none
    private var news = ConnectionNews()

    let client = MirrorClient(deviceName: UIDevice.current.name)
    private let synth = AVSpeechSynthesizer()
    private var spoken: Set<String> = []
    private var lastStatus: [String: RegionStatus] = [:]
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
            self.announceLink()
        }
        client.startBrowsing()
        client.setBluetooth(bluetooth)
        ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.chooseLink() }
        }
    }

    private func saveSettings() {
        UserDefaults.standard.set(try? JSONEncoder().encode(settings), forKey: "regionSettings")
    }

    func updateIdleTimer() {
        var connected = false
        if case .connected = state { connected = true }
        UIApplication.shared.isIdleTimerDisabled = keepAwake && connected
    }

    func settings(for id: String) -> RegionSettings { settings[id] ?? RegionSettings() }

    // MARK: connection

    private func macsChanged(_ list: [DiscoveredMac]) {
        macs = list
        chooseLink()
    }

    /// Connects, reconnects and moves between links. `LinkChooser` makes the decisions.
    private func chooseLink() {
        if incompatible != nil || disconnected { return }
        if case .needsPairing = state { return }
        // The Mac last used, or any paired one.
        let paired = macs.filter { client.isPaired(with: $0.name) }
        guard let mac = paired.first(where: { $0.name == target?.name }) ?? paired.first else {
            if news.nothingToTry() { say("Connection lost") }
            return
        }
        var current: Route?
        var connecting = false
        if case .connected = state { current = route }
        if case .connecting = state { connecting = true }
        guard let next = chooser.next(network: mac.routes.contains(.network), bluetooth: mac.routes.contains(.bluetooth),
                                      current: current, connecting: connecting) else { return }
        start(mac, over: next)
    }

    private func start(_ m: DiscoveredMac, over r: Route, code: String? = nil) {
        target = m
        route = r
        state = .connecting(m.name)
        client.connect(m, over: r, code: code)
    }

    func connect(_ m: DiscoveredMac) {
        incompatible = nil
        disconnected = false
        pairingInProgress = false
        news.reset()
        start(m, over: chooser.preferred(m.routes))
    }

    func pair(_ m: DiscoveredMac, code: String) {
        incompatible = nil
        disconnected = false
        pairingInProgress = true
        news.reset()
        start(m, over: chooser.preferred(m.routes), code: code)
    }

    func disconnect() {
        target = nil; disconnected = true
        news.reset()
        client.disconnect(); state = .idle; link = .none; spokenLink = .none
    }

    func setBluetooth(_ on: Bool) {
        bluetooth = on
        client.setBluetooth(on)
        if !on && route == .bluetooth { news.reset(); client.disconnect(); state = .idle; link = .none }
    }

    /// Called when the app comes back to the front.
    func becameActive() {
        client.restartBrowsing()
    }

    private func announceLink() {
        guard case .connected = state, link != .none, link != spokenLink else { return }
        if spokenLink != .none || link == .bluetooth { say("Now on \(link.rawValue)") }
        spokenLink = link
    }

    private func connectionChanged(_ s: MirrorClient.ConnectionState) {
        let was = state
        state = s
        switch s {
        case .connected(let n):
            pairingInProgress = false
            if let route { chooser.connectionSucceeded(route) }
            // Bluetooth may only now have given the full name. Without it, another paired Mac could be picked next.
            if target?.name != n { target = DiscoveredMac(name: n) }
            if news.connected() { say("Connected to \(n)") }
            announceLink()
        case .needsPairing(let n):
            news.reset()
            say("\(n) needs pairing again")
        case .incompatible(let m):
            target = nil
            incompatible = m
            news.reset()
            say(m)
        case .failed, .idle:
            if let route { chooser.connectionFailed(route) }
            var wasConnected = false
            if case .connected = was { wasConnected = true }
            if news.failed(wasConnected: wasConnected) { say("Connection lost") }
            // The pairing sheet has closed by now, so say why it failed.
            if pairingInProgress, case .failed(let m) = s { pairingInProgress = false; say(m) }
        default: break
        }
    }

    // MARK: messages

    private func handle(_ m: ServerMessage) {
        switch m {
        case .hello: break
        case .regions(let r):
            regions = r
            // A status that changed while disconnected arrives only here.
            for x in r where lastStatus[x.id] != x.status {
                if lastStatus[x.id] != nil { say("\(x.name), \(x.status.spoken)") }
                lastStatus[x.id] = x.status
            }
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
