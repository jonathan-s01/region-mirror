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
        // The global shortcut is part of the title, so VoiceOver reads the one actually in use.
        Button(title(.markFocus)) { state.mark(pointer: false) }
        Button(title(.markPointer)) { state.mark(pointer: true) }
        Divider()
        if state.regions.isEmpty {
            Text("No regions yet")
        } else {
            ForEach(state.regions) { r in RegionMenu(region: r) }
            Button(state.allPaused ? "Resume all" : "Pause all") { state.setAllPaused(!state.allPaused) }
            Button("Resend last update for all") { state.regions.forEach { $0.resendLatest() } }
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

    private func title(_ a: HotkeyAction) -> String {
        guard let k = state.hotkeys[a], state.hotkeys.problem(for: a) == nil else { return a.title }
        return "\(a.title) (\(k.name))"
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
            } else if let problem = state.pairingProblem {
                Text(problem).font(.headline)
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
            Toggle("Use Bluetooth when a phone cannot connect over the network", isOn: $state.bluetooth)
                .onChange(of: state.bluetooth) { _, on in state.server.setBluetooth(on) }
            ForEach(HotkeyAction.allCases, id: \.self) { HotkeyEditor(action: $0) }
            Text("Server: \(state.serverState)").font(.caption)
        }
        .formStyle(.grouped)
        .frame(width: 480, height: 560)
        .onAppear { NSApp.activate(ignoringOtherApps: true) }
    }
}

/// Edits one shortcut with ordinary controls, so it needs no key recorder and works by keyboard and VoiceOver.
struct HotkeyEditor: View {
    @ObservedObject var state = AppState.shared
    let action: HotkeyAction

    var body: some View {
        Section("Shortcut: \(action.title)") {
            Picker("Key", selection: keyCode) {
                Text("No shortcut").tag(-1)
                ForEach(Hotkey.keys, id: \.code) { Text($0.name).tag($0.code) }
            }
            .accessibilityLabel("Key for \(action.title)")
            if state.hotkeys[action] != nil {
                modifier("Control", \.control)
                modifier("Option", \.option)
                modifier("Shift", \.shift)
                modifier("Command", \.command)
            }
            if let p = state.hotkeyProblems[action] {
                Label(p, systemImage: "exclamationmark.triangle").accessibilityLabel("Problem: \(p)")
            }
        }
    }

    private var keyCode: Binding<Int> {
        Binding(get: { state.hotkeys[action]?.keyCode ?? -1 }, set: { code in
            guard code >= 0 else { state.setHotkey(nil, for: action); return }
            var k = state.hotkeys[action] ?? Hotkey(keyCode: code, control: true, option: true, command: true)
            k.keyCode = code
            state.setHotkey(k, for: action)
        })
    }

    private func modifier(_ name: String, _ path: WritableKeyPath<Hotkey, Bool>) -> some View {
        Toggle(name, isOn: Binding(get: { state.hotkeys[action]?[keyPath: path] ?? false }, set: { on in
            guard var k = state.hotkeys[action] else { return }
            k[keyPath: path] = on
            state.setHotkey(k, for: action)
        }))
        .accessibilityLabel("\(name) for \(action.title)")
    }
}
