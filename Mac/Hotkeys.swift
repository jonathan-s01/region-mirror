import Carbon
import AppKit
import MirrorCore

/// Global hotkeys through Carbon, which needs no extra permission.
final class Hotkeys {
    static let shared = Hotkeys()
    private var handlers: [UInt32: () -> Void] = [:]
    private var refs: [UInt32: EventHotKeyRef] = [:]
    private var next: UInt32 = 1
    private var installed = false

    /// Returns an id to unregister with, or nil if macOS refused the shortcut.
    @discardableResult
    func register(keyCode: Int, modifiers: Int, _ action: @escaping () -> Void) -> UInt32? {
        install()
        let id = next; next += 1
        var ref: EventHotKeyRef?
        let hkID = EventHotKeyID(signature: OSType(0x524D4952), id: id)
        RegisterEventHotKey(UInt32(keyCode), UInt32(modifiers), hkID, GetApplicationEventTarget(), 0, &ref)
        guard let ref else { return nil }
        refs[id] = ref
        handlers[id] = action
        return id
    }

    func unregister(_ id: UInt32) {
        if let r = refs[id] { UnregisterEventHotKey(r) }
        refs[id] = nil; handlers[id] = nil
    }

    /// True when macOS itself has this shortcut switched on, for example for Spotlight or screenshots.
    static func usedBySystem(_ key: Hotkey) -> Bool {
        var list: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&list) == noErr,
              let all = list?.takeRetainedValue() as? [[String: Any]] else { return false }
        return all.contains {
            ($0[kHISymbolicHotKeyEnabled as String] as? Bool) == true &&
            ($0[kHISymbolicHotKeyCode as String] as? Int) == key.keyCode &&
            ($0[kHISymbolicHotKeyModifiers as String] as? Int) == key.carbonModifiers
        }
    }

    private func install() {
        guard !installed else { return }
        installed = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            // Not through the main dispatch queue: marking opens a dialog, and that queue would stand still until it closed.
            let id = hk.id
            RunLoop.main.perform(inModes: [.common]) { Hotkeys.shared.handlers[id]?() }
            return noErr
        }, 1, &spec, nil, nil)
    }
}
