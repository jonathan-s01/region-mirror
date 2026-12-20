import SwiftUI
import MirrorCore

@main
struct RegionMirrorApp: App {
    @StateObject private var state = AppState.shared
    @Environment(\.openWindow) private var openWindow

    init() { DispatchQueue.main.async { AppState.shared.start() } }

    var body: some Scene {
        MenuBarExtra("Region Mirror", systemImage: "rectangle.dashed.badge.record") {
            MenuContent()
        }
        Window("Pair a phone", id: "pair") { PairView() }
            .windowResizability(.contentSize)
        Settings { SettingsView() }
    }
}

struct MenuContent: View {
    @ObservedObject var state = AppState.shared
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Mark region at keyboard focus") { state.mark(pointer: false) }
            .keyboardShortcut("m", modifiers: [.control, .option, .command])
        Button("Mark region under pointer") { state.mark(pointer: true) }
            .keyboardShortcut("p", modifiers: [.control, .option, .command])
        Divider()
        if state.regions.isEmpty {
            Text("No regions yet")
        } else {
            ForEach(state.regions) { r in RegionMenu(region: r) }
            Button(state.allPaused ? "Resume all" : "Pause all") { state.setAllPaused(!state.allPaused) }
        }
        Divider()
        Text(state.connected.isEmpty ? "No phone connected" : "Connected: \(state.connected.joined(separator: ", "))")
        Button("Pair a phone…") {
            state.beginPairing()
            openWindow(id: "pair")
            NSApp.activate(ignoringOtherApps: true)
        }
        SettingsLink { Text("Settings…") }
        Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}

struct RegionMenu: View {
    @ObservedObject var region: RegionTracker
    var body: some View {
        Menu("\(region.name), \(region.status.spoken)") {
            Button(region.paused ? "Resume" : "Pause") { region.paused.toggle() }
            Button("Resend last update") { region.resendLatest() }
            Picker("Reading method", selection: $region.mode) {
                ForEach(RegionTracker.Mode.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            Button("Remove region") { AppState.shared.remove(region) }
        }
    }
}

struct PairView: View {
    @ObservedObject var state = AppState.shared
    var body: some View {
        VStack(spacing: 12) {
            if let code = state.pairingCode {
                Text("Enter this code on the phone").font(.headline)
                Text(code).font(.system(size: 48, weight: .bold, design: .monospaced))
                    .accessibilityLabel(code.map(String.init).joined(separator: " "))
                Text("Valid for two minutes.").font(.caption)
                Button("Speak again") { Speech.say("Pairing code \(code.map(String.init).joined(separator: " "))") }
                Button("New code") { state.beginPairing() }
            } else {
                Text("Paired").font(.headline)
                Button("Pair another phone") { state.beginPairing() }
            }
        }
        .padding(24).frame(minWidth: 320)
    }
}

struct SettingsView: View {
    @ObservedObject var state = AppState.shared
    var body: some View {
        Form {
            Stepper("Polling interval: \(state.pollMs) ms", value: $state.pollMs, in: 100...2000, step: 50)
                .onChange(of: state.pollMs) { _, _ in state.restartTimer() }
            Stepper("Stable for \(state.stability, specifier: "%.1f") s before a message is final",
                    value: $state.stability, in: 0.5...5, step: 0.5)
            Toggle("Allow screen capture (OCR) fallback", isOn: $state.ocrEnabled)
            Button("Request screen recording permission") { OCR.requestAccess() }
            Toggle("Speak status changes on this Mac", isOn: $state.announceOnMac)
            Text("Hotkeys: Control-Option-Command-M marks at keyboard focus, -P marks under the pointer.")
                .font(.caption)
            Text("Server: \(state.serverState)").font(.caption)
        }
        .padding(20).frame(width: 440)
    }
}
