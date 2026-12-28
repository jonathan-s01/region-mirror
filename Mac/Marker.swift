import AppKit
import ApplicationServices

/// Mark flow: pick an element, adjust with arrow keys, confirm with Return.
@MainActor
final class Marker {
    private var current: AXUIElement?
    private var stack: [AXUIElement] = []
    private var keys: [UInt32] = []
    private let highlight = Highlight()
    private var done: ((RegionDescriptor, AXUIElement, AXUIElement) -> Void)?

    func start(pointer: Bool, done: @escaping (RegionDescriptor, AXUIElement, AXUIElement) -> Void) {
        finish()
        let el: AXUIElement? = pointer
            ? AX.element(at: CGPoint(x: NSEvent.mouseLocation.x,
                                     y: (NSScreen.screens.first?.frame.height ?? 0) - NSEvent.mouseLocation.y))
            : AX.focused()
        guard let el else { Speech.say("Nothing to mark here"); return }
        AX.enableTree(pid: AX.pid(el))
        self.done = done
        current = el; stack = []
        announce()
        keys = [
            Hotkeys.shared.register(keyCode: 126, modifiers: 0) { [weak self] in self?.up() },
            Hotkeys.shared.register(keyCode: 125, modifiers: 0) { [weak self] in self?.down() },
            Hotkeys.shared.register(keyCode: 36, modifiers: 0) { [weak self] in self?.confirm() },
            Hotkeys.shared.register(keyCode: 53, modifiers: 0) { [weak self] in self?.cancel() },
        ].compactMap { $0 }
    }

    private func announce() {
        guard let c = current else { return }
        if let f = AX.frame(c) { highlight.show(f) }
        Speech.say(AX.describe(c))
    }

    private func up() {
        guard let c = current, let p = AX.parent(c), AX.role(p) != "AXApplication" else { Speech.say("Top of the window"); return }
        stack.append(c); current = p; announce()
    }

    private func down() {
        guard let prev = stack.popLast() else { Speech.say("Smallest choice"); return }
        current = prev; announce()
    }

    private func cancel() { finish(); Speech.say("Cancelled") }

    private func finish() {
        keys.forEach { Hotkeys.shared.unregister($0) }
        keys = []
        highlight.hide()
    }

    private func confirm() {
        guard let el = current else { finish(); return }
        finish()
        var win = AX.role(el) == "AXWindow" ? el : AX.window(of: el)
        if win == nil {   // walk up to the window
            var c = el
            while let p = AX.parent(c) { if AX.role(p) == "AXWindow" { win = p; break }; c = p }
        }
        guard let window = win, let path = AX.path(from: window, to: el) else { Speech.say("Could not mark this one"); return }
        let pid = AX.pid(el)
        let app = NSRunningApplication(processIdentifier: pid)
        let title = AX.string(window, kAXTitleAttribute) ?? ""
        let appName = app?.localizedName ?? "App"
        let defaultName = title.isEmpty ? appName : "\(appName) – \(title)"

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Name this region"
        alert.informativeText = AX.describe(el)
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.stringValue = defaultName
        field.setAccessibilityLabel("Region name")
        alert.accessoryView = field
        alert.addButton(withTitle: "Mark")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { Speech.say("Cancelled"); return }
        let name = field.stringValue.isEmpty ? defaultName : field.stringValue
        let desc = RegionDescriptor(id: UUID().uuidString, name: name, bundleID: app?.bundleIdentifier ?? "",
                                    windowTitle: title, path: path, frame: AX.frame(el) ?? .zero, mode: .auto)
        done?(desc, el, window)
    }
}
