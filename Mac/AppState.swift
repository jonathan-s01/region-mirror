import AppKit
import SwiftUI
import MirrorCore

@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()

    @Published var regions: [RegionTracker] = []
    @Published var connected: [String] = []
    @Published var serverState = "Starting"
    @Published var pairingCode: String?
    /// Why the last code stopped working, if nobody paired with it.
    @Published var pairingProblem: String?
    private var activity: NSObjectProtocol?
    /// When each phone last disconnected.
    private var lastSeen: [String: Date] = [:]

    @AppStorage("pollMs") var pollMs = 250
    @AppStorage("stability") var stability = 1.5
    @AppStorage("ocrEnabled") var ocrEnabled = true
    @AppStorage("announceOnMac") var announceOnMac = true
    @AppStorage("bluetooth") var bluetooth = true

    let server = MirrorServer(macName: Host.current().localizedName ?? "Mac")
    private var timer: Timer?
    private let marker = Marker()

    private var storeURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("RegionMirror")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("regions.json")
    }

    func start() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(opts) { Speech.say("Region Mirror needs Accessibility permission in System Settings.") }

        server.onConnectedDevices = { [weak self] names in
            guard let self else { return }
            let new = Set(names).subtracting(self.connected)
            for gone in Set(self.connected).subtracting(names) { self.lastSeen[gone] = Date() }
            self.connected = names
            // A phone changing links is away for up to 12 seconds. That is not news.
            if let n = new.first(where: { self.lastSeen[$0].map { Date().timeIntervalSince($0) > 30 } ?? true }), self.announceOnMac { Speech.say("\(n) connected") }
        }
        server.onPaired = { [weak self] name in
            self?.pairingCode = nil
            Speech.say("Paired with \(name)")
        }
        server.onVersionMismatch = { name, compat in
            Speech.say(compat == .peerTooNew
                ? "\(name) runs a newer version. Update Region Mirror on this Mac."
                : "\(name) runs an older version. Update Region Mirror on that device.")
        }
        server.onPairingEnded = { [weak self] reason in
            self?.pairingCode = nil
            self?.pairingProblem = reason
            Speech.say(reason)
        }
        server.onState = { [weak self] s in self?.serverState = s }
        server.onResendRequest = { [weak self] id in self?.regions.first { $0.id == id }?.resendLatest() }
        // Without this, App Nap slows the timers of a menu bar app that has no window.
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                         reason: "Reading marked regions")
        do { try server.start() } catch { serverState = "Failed: \(error.localizedDescription)" }
        server.setBluetooth(bluetooth)

        load()
        restartTimer()

        applyHotkeys()
    }

    // MARK: hotkeys

    private static let hotkeyDefaultsKey = "hotkeys"
    @Published private(set) var hotkeys = HotkeySettings(data: UserDefaults.standard.data(forKey: hotkeyDefaultsKey))
    /// What is wrong with each shortcut, if anything.
    @Published private(set) var hotkeyProblems: [HotkeyAction: String] = [:]
    private var hotkeyIDs: [UInt32] = []

    func setHotkey(_ key: Hotkey?, for action: HotkeyAction) {
        guard hotkeys[action] != key else { return }
        hotkeys[action] = key
        UserDefaults.standard.set(hotkeys.data, forKey: Self.hotkeyDefaultsKey)
        applyHotkeys()
        if let p = hotkeyProblems[action] { Speech.say(p) }
        else if let key { Speech.say("\(action.title): \(key.name)") }
        else { Speech.say("\(action.title): no shortcut") }
    }

    private func applyHotkeys() {
        hotkeyIDs.forEach { Hotkeys.shared.unregister($0) }
        hotkeyIDs = []
        hotkeyProblems = [:]
        for action in HotkeyAction.allCases {
            guard let key = hotkeys[action] else { continue }
            if let p = hotkeys.problem(for: action) { hotkeyProblems[action] = p; continue }
            guard let id = Hotkeys.shared.register(keyCode: key.keyCode, modifiers: key.carbonModifiers, { [weak self] in self?.run(action) }) else {
                hotkeyProblems[action] = "\(key.name) is taken by another app"
                continue
            }
            hotkeyIDs.append(id)
            // Registered, but macOS may act on it first.
            if Hotkeys.usedBySystem(key) { hotkeyProblems[action] = "\(key.name) is also a macOS shortcut and may not reach Region Mirror" }
        }
    }

    private func run(_ action: HotkeyAction) {
        switch action {
        case .markFocus: mark(pointer: false)
        case .markPointer: mark(pointer: true)
        case .pauseAll:
            guard !regions.isEmpty else { Speech.say("No regions"); return }
            let pause = !allPaused
            setAllPaused(pause)
            if !announceOnMac { Speech.say(pause ? "Paused all" : "Resumed all") }
        case .resend:
            guard !regions.isEmpty else { Speech.say("No regions"); return }
            regions.forEach { $0.resendLatest() }
            Speech.say("Resent")
        }
    }

    func restartTimer() {
        timer?.invalidate()
        let t = Timer(timeInterval: Double(max(100, pollMs)) / 1000, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                for r in self.regions { r.stability = self.stability; r.poll() }
            }
        }
        // Common modes, so reading carries on while a menu or dialog is open.
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    // MARK: regions

    func mark(pointer: Bool) {
        marker.start(pointer: pointer) { [weak self] desc, el, win in
            guard let self else { return }
            let t = RegionTracker(descriptor: desc)
            self.wire(t)
            t.attach(element: el, window: win)
            self.regions.append(t)
            self.regionsChanged()
            Speech.say("Marked \(desc.name)")
        }
    }

    private func wire(_ t: RegionTracker) {
        t.stability = stability
        t.onEvent = { [weak self] r, e in
            self?.server.publish(regionID: r.id, kind: e.kind, messageID: e.messageID, text: e.text)
            #if DEBUG
            print("[\(r.name)] \(e.kind) #\(e.messageID): \(e.text.prefix(200))")
            #endif
        }
        t.onStatus = { [weak self] r, s in
            guard let self else { return }
            self.server.setStatus(regionID: r.id, status: s)
            self.regionsChanged(save: false)
            if self.announceOnMac { Speech.say("\(r.name), \(s.spoken)") }
        }
        t.onChange = { [weak self] in self?.regionsChanged() }
    }

    func remove(_ r: RegionTracker) {
        r.detach()
        regions.removeAll { $0.id == r.id }
        regionsChanged()
    }

    func setAllPaused(_ p: Bool) { regions.forEach { $0.paused = p } }
    var allPaused: Bool { !regions.isEmpty && regions.allSatisfy(\.paused) }

    func regionsChanged(save: Bool = true) {
        server.setRegions(regions.map { RegionInfo(id: $0.id, name: $0.name, status: $0.status) })
        if save { persist() }
        objectWillChange.send()
    }

    private func persist() {
        let d = regions.map { r -> RegionDescriptor in var x = r.descriptor; x.name = r.name; x.mode = r.mode; return x }
        try? JSONEncoder().encode(d).write(to: storeURL)
    }

    private func load() {
        guard let data = try? Data(contentsOf: storeURL),
              let list = try? JSONDecoder().decode([RegionDescriptor].self, from: data) else { return }
        for d in list {
            let t = RegionTracker(descriptor: d)
            wire(t)
            regions.append(t)
        }
        regionsChanged(save: false)
    }

    // MARK: pairing

    func beginPairing() {
        let code = server.beginPairing()
        pairingCode = code
        pairingProblem = nil
        Speech.say("Pairing code \(code.map(String.init).joined(separator: " "))")
    }
}
