import SwiftUI
import MirrorCore

@main
struct RegionMirrorApp: App {
    @StateObject private var model = Model()
    var body: some Scene {
        WindowGroup { RootView().environmentObject(model) }
    }
}

struct RootView: View {
    @EnvironmentObject var model: Model
    @State private var showConnect = false
    @State private var showSettings = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationSplitView {
            List(selection: $model.selected) {
                Section {
                    Button { showConnect = true } label: {
                        Label(statusText, systemImage: statusIcon)
                    }
                    .accessibilityHint("Opens connection and pairing")
                }
                Section("Regions") {
                    if model.regions.isEmpty { Text("No regions yet. Mark one on the Mac.").foregroundStyle(.secondary) }
                    ForEach(model.regions) { r in
                        NavigationLink(value: r.id) { RegionRow(region: r) }
                    }
                }
            }
            .navigationTitle("Region Mirror")
            .toolbar { Button { showSettings = true } label: { Image(systemName: "gearshape") }.accessibilityLabel("Settings") }
        } detail: {
            if let id = model.selected, let r = model.regions.first(where: { $0.id == id }) {
                FeedView(region: r)
            } else {
                Text("Pick a region").foregroundStyle(.secondary)
            }
        }
        .onChange(of: scenePhase) { _, p in if p == .active { model.becameActive() } }
        .background(RegionRotor { model.stepRegion($0) })
        .sheet(isPresented: $showConnect) { ConnectView() }
        .sheet(isPresented: $showSettings) { SettingsSheet() }
    }

    var statusText: String {
        switch model.state {
        case .idle: return "Not connected"
        case .connecting(let n): return "Connecting to \(n)"
        case .connected(let n): return "Connected to \(n), \(model.link.rawValue)"
        case .failed(let m): return m
        case .needsPairing(let n): return "\(n) needs pairing"
        case .incompatible(let m): return m
        }
    }
    var statusIcon: String {
        if case .connected = model.state { return "checkmark.circle" }
        return "wifi.slash"
    }
}

struct RegionRow: View {
    @EnvironmentObject var model: Model
    let region: RegionInfo
    var body: some View {
        let u = model.unread(region.id)
        HStack {
            VStack(alignment: .leading) {
                Text(region.name).font(.headline)
                Text(region.status.spoken).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if u > 0 { Badge(count: u) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label(unread: u))
    }
    func label(unread u: Int) -> String {
        var s = region.name + ", " + region.status.spoken
        if u > 0 { s += ", \(u) unread" }
        return s
    }
}

struct FeedView: View {
    @EnvironmentObject var model: Model
    @Namespace private var ns
    let region: RegionInfo

    var body: some View {
        let items = model.feeds[region.id] ?? []
        ScrollViewReader { proxy in
            List {
                if items.isEmpty {
                    Text("Waiting for new text…").foregroundStyle(.secondary)
                        .accessibilityAction(named: "Next region") { model.stepRegion(1) }
                        .accessibilityAction(named: "Previous region") { model.stepRegion(-1) }
                }
                ForEach(items) { item in
                    Row(region: region.id, item: item)
                        .id(item.id)
                        .accessibilityRotorEntry(id: item.id, in: ns)
                }
            }
            .accessibilityRotor("Unread", entries: items.filter { !$0.read }, entryID: \.id, entryLabel: \.text)
            .accessibilityRotor("Latest", entries: Array(items.suffix(1)), entryID: \.id, entryLabel: \.text)
            .onChange(of: items.last?.text) { _, _ in
                if let l = items.last { withAnimation { proxy.scrollTo(l.id, anchor: .bottom) } }
            }
        }
        .navigationTitle(region.name)
        .toolbar {
            Button("Resend latest") { model.client.requestResend(regionID: region.id) }
            Button("Mark all read") { model.markAllRead(region.id) }
        }
        .onAppear { model.markAllRead(region.id) }
        .onChange(of: items.count) { _, _ in model.markAllRead(region.id) }
    }

    struct Row: View {
        @EnvironmentObject var model: Model
        let region: String
        let item: FeedItem
        @State private var sharing = false
        var spokenLabel: String {
            var s = item.text
            if item.isReset { s = "Reset. " + s }
            if !item.isFinal { s += ", still streaming" }
            return s
        }
        var body: some View {
            VStack(alignment: .leading, spacing: 4) {
                if item.isReset { Text("Reset, full text").font(.caption).foregroundStyle(.orange) }
                Text(item.text).font(.body)
                if !item.isFinal { Text("Streaming…").font(.caption).foregroundStyle(.secondary) }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(spokenLabel)
            .accessibilityAddTraits(item.read ? [] : .isHeader)
            .accessibilityAction(named: "Copy") { UIPasteboard.general.string = item.text }
            .accessibilityAction(named: "Share") { sharing = true }
            .accessibilityAction(named: "Mark read") { model.markRead(region, item.id) }
            .accessibilityAction(named: "Next region") { model.stepRegion(1) }
            .accessibilityAction(named: "Previous region") { model.stepRegion(-1) }
            .sheet(isPresented: $sharing) { ShareSheet(text: item.text) }
            .contextMenu {
                Button("Copy") { UIPasteboard.general.string = item.text }
                ShareLink(item: item.text)
            }
        }
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let text: String
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [text], applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

/// A "Next region" VoiceOver rotor. SwiftUI rotors can only move between elements on screen, so this
/// uses UIKit's, set on the window: swiping down shows the next region, swiping up the previous one.
struct RegionRotor: UIViewRepresentable {
    let step: (Int) -> Void

    func makeUIView(context: Context) -> Probe { Probe() }
    func updateUIView(_ v: Probe, context: Context) { v.step = step; v.install() }

    final class Probe: UIView {
        var step: ((Int) -> Void)?

        override func didMoveToWindow() { super.didMoveToWindow(); install() }

        func install() {
            guard let window else { return }
            let rotor = UIAccessibilityCustomRotor(name: "Next region") { [weak self] predicate in
                self?.step?(predicate.searchDirection == .next ? 1 : -1)
                guard let target = predicate.currentItem.targetElement else { return nil }
                return UIAccessibilityCustomRotorItemResult(targetElement: target, targetRange: nil)
            }
            var rotors = (window.accessibilityCustomRotors ?? []).filter { $0.name != rotor.name }
            rotors.append(rotor)
            window.accessibilityCustomRotors = rotors
        }
    }
}

struct ConnectView: View {
    @EnvironmentObject var model: Model
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var pairing: DiscoveredMac?

    var body: some View {
        NavigationStack {
            List {
                Section("Macs nearby") {
                    if model.macs.isEmpty { Text("Searching… Make sure Region Mirror is running on the Mac.").foregroundStyle(.secondary) }
                    ForEach(model.macs) { mac in
                        Button {
                            if model.client.isPaired(with: mac.name) && !rejected(mac) { model.connect(mac); dismiss() } else { pairing = mac }
                        } label: {
                            HStack {
                                Text(mac.name)
                                Spacer()
                                Text(model.client.isPaired(with: mac.name) && !rejected(mac) ? "Paired" : "Needs code").foregroundStyle(.secondary)
                            }
                        }
                        .swipeActions { if model.client.isPaired(with: mac.name) {
                            Button("Forget", role: .destructive) { model.client.forget(mac.name) } } }
                    }
                }
                if let p = pairing {
                    Section("Pair with \(p.name)") {
                        TextField("6-digit code from the Mac", text: $code)
                            .keyboardType(.numberPad).textContentType(.oneTimeCode)
                        Button("Pair") { model.pair(p, code: code); dismiss() }.disabled(code.count != 6)
                    }
                }
                Section {
                    if case .failed(let m) = model.state { Text(m).foregroundStyle(.red) }
                    if case .incompatible(let m) = model.state { Text(m).foregroundStyle(.red) }
                }
                Section { Button("Disconnect") { model.disconnect() } }
            }
            .navigationTitle("Connect")
            .toolbar { Button("Done") { dismiss() } }
        }
    }

    /// The Mac refused the saved key, so a new code is needed.
    private func rejected(_ mac: DiscoveredMac) -> Bool { model.state == .needsPairing(mac.name) }
}

struct SettingsSheet: View {
    @EnvironmentObject var model: Model
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Form {
                ForEach(model.regions) { r in
                    Section(r.name) {
                        Picker("When new text arrives", selection: bind(r.id).announce) {
                            ForEach(AnnounceMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        Picker("Streaming replies", selection: bind(r.id).stream) {
                            ForEach(StreamMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                    }
                }
                Section {
                    Toggle("Keep screen on while connected", isOn: model.$keepAwake)
                        .onChange(of: model.keepAwake) { _, _ in model.updateIdleTimer() }
                    Toggle("Use Bluetooth when there is no network", isOn: Binding(get: { model.bluetooth }, set: { model.setBluetooth($0) }))
                    Stepper("History: \(model.historyLimit) messages per region", value: model.$historyLimit, in: 20...1000, step: 20)
                    Text("iOS pauses the app when it is in the background or the screen locks, so keep it open.").font(.caption)
                }
            }
            .navigationTitle("Settings")
            .toolbar { Button("Done") { dismiss() } }
        }
    }
    func bind(_ id: String) -> Binding<RegionSettings> {
        Binding(get: { model.settings(for: id) }, set: { model.settings[id] = $0 })
    }
}

struct Badge: View {
    let count: Int
    var body: some View {
        Text("\(count)")
            .padding(6)
            .background(Capsule().fill(Color.accentColor))
            .foregroundColor(.white)
    }
}
