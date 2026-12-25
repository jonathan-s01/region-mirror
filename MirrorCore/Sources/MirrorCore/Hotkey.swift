import Foundation

/// A global keyboard shortcut, kept free of Carbon and AppKit so it can be tested.
public struct Hotkey: Codable, Equatable, Sendable {
    /// macOS virtual key code.
    public var keyCode: Int
    public var control: Bool
    public var option: Bool
    public var shift: Bool
    public var command: Bool

    public init(keyCode: Int, control: Bool = false, option: Bool = false, shift: Bool = false, command: Bool = false) {
        self.keyCode = keyCode; self.control = control; self.option = option; self.shift = shift; self.command = command
    }

    /// The modifier mask Carbon's RegisterEventHotKey and the symbolic hotkey list use.
    public var carbonModifiers: Int {
        (command ? 256 : 0) | (shift ? 512 : 0) | (option ? 2048 : 0) | (control ? 4096 : 0)
    }

    public var keyName: String { Self.keys.first { $0.code == keyCode }?.name ?? "Key \(keyCode)" }

    /// For display and speech, for example "Control-Option-Command-M".
    public var name: String {
        var parts: [String] = []
        if control { parts.append("Control") }
        if option { parts.append("Option") }
        if shift { parts.append("Shift") }
        if command { parts.append("Command") }
        parts.append(keyName)
        return parts.joined(separator: "-")
    }

    /// Function keys can be used alone. Anything else needs Control, Option or Command, or it would swallow typing.
    public var isUsable: Bool { control || option || command || keyName.hasPrefix("F") && keyName.count > 1 }

    public static let keys: [(code: Int, name: String)] = {
        let letters: [(Int, String)] = [
            (0, "A"), (11, "B"), (8, "C"), (2, "D"), (14, "E"), (3, "F"), (5, "G"), (4, "H"), (34, "I"),
            (38, "J"), (40, "K"), (37, "L"), (46, "M"), (45, "N"), (31, "O"), (35, "P"), (12, "Q"), (15, "R"),
            (1, "S"), (17, "T"), (32, "U"), (9, "V"), (13, "W"), (7, "X"), (16, "Y"), (6, "Z"),
        ]
        let digits: [(Int, String)] = [(29, "0"), (18, "1"), (19, "2"), (20, "3"), (21, "4"), (23, "5"), (22, "6"), (26, "7"), (28, "8"), (25, "9")]
        let function: [(Int, String)] = [(122, "F1"), (120, "F2"), (99, "F3"), (118, "F4"), (96, "F5"), (97, "F6"),
                                         (98, "F7"), (100, "F8"), (101, "F9"), (109, "F10"), (103, "F11"), (111, "F12")]
        let other: [(Int, String)] = [(49, "Space"), (27, "Minus"), (24, "Equals"), (33, "Left Bracket"), (30, "Right Bracket"),
                                      (41, "Semicolon"), (39, "Quote"), (43, "Comma"), (47, "Period"), (44, "Slash")]
        return (letters + digits + function + other).map { (code: $0.0, name: $0.1) }
    }()
}

public enum HotkeyAction: String, CaseIterable, Codable, Sendable {
    case markFocus, markPointer, pauseAll, resend

    public var title: String {
        switch self {
        case .markFocus: "Mark region at keyboard focus"
        case .markPointer: "Mark region under pointer"
        case .pauseAll: "Pause or resume all"
        case .resend: "Resend last update"
        }
    }
}

/// The saved shortcuts. An action missing from `keys` has none.
public struct HotkeySettings: Equatable, Sendable {
    public private(set) var keys: [HotkeyAction: Hotkey]

    public static let defaults = HotkeySettings(keys: [
        .markFocus: Hotkey(keyCode: 46, control: true, option: true, command: true),
        .markPointer: Hotkey(keyCode: 35, control: true, option: true, command: true),
    ])

    public init(keys: [HotkeyAction: Hotkey]) { self.keys = keys }

    public init(data: Data?) {
        guard let data, let saved = try? JSONDecoder().decode([String: Hotkey].self, from: data) else { self = .defaults; return }
        keys = [:]
        for (k, v) in saved { if let a = HotkeyAction(rawValue: k) { keys[a] = v } }
    }

    public var data: Data {
        (try? JSONEncoder().encode(Dictionary(uniqueKeysWithValues: keys.map { ($0.key.rawValue, $0.value) }))) ?? Data()
    }

    public subscript(_ a: HotkeyAction) -> Hotkey? {
        get { keys[a] }
        set { keys[a] = newValue }
    }

    /// Why this action's shortcut cannot be registered, or nil if it can. Of two equal shortcuts,
    /// the action listed first keeps it.
    public func problem(for a: HotkeyAction) -> String? {
        guard let k = keys[a] else { return nil }
        if !k.isUsable { return "Add Control, Option or Command" }
        for other in HotkeyAction.allCases {
            if other == a { break }
            if keys[other] == k { return "\(k.name) is already used for \(other.title)" }
        }
        return nil
    }
}
