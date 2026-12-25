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

    @AppStorage("pollMs") var pollMs = 250
    @AppStorage("stability") var stability = 1.5
    @AppStorage("ocrEnabled") var ocrEnabled = true
    @AppStorage("announceOnMac") var announceOnMac = true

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
            self.connected = names
            if let n = new.first, self.announceOnMac { Speech.say("\(n) connected") }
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
        server.onState = { [weak self] s in self?.serverState = s }
        server.onResendRequest = { [weak self] id in self?.regions.first { $0.id == id }?.resendLatest() }
        do { try server.start() } catch { serverState = "Failed: \(error.localizedDescription)" }

        load()
        restartTimer()

        let mods = 256 | 2048 | 4096   // cmd + option + control
        Hotkeys.shared.register(keyCode: 46, modifiers: mods) { [weak self] in self?.mark(pointer: false) }
        Hotkeys.shared.register(keyCode: 35, modifiers: mods) { [weak self] in self?.mark(pointer: true) }
    }

    func restartTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: Double(max(100, pollMs)) / 1000, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                for r in self.regions { r.stability = self.stability; r.poll() }
            }
        }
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
        Speech.say("Pairing code \(code.map(String.init).joined(separator: " "))")
    }
}
