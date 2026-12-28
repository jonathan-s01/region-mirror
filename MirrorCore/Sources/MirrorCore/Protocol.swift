import Foundation

/// Wire protocol, version 2 (see docs/protocol.md). JSON messages, each sealed with AES-GCM and length-prefixed.
public enum Wire {
    public static let version = 2
    /// The oldest peer version this build can talk to.
    public static let minVersion = 1
    public static let serviceType = "_regionmirror._tcp"
}

/// Whether two builds can talk. A peer that sends no version predates versioning and speaks version 1.
public enum Compatibility: Equatable {
    case ok, peerTooOld, peerTooNew

    public static func check(peerVersion: Int?, peerMinVersion: Int?,
                             version: Int = Wire.version, minVersion: Int = Wire.minVersion) -> Compatibility {
        let theirs = peerVersion ?? 1
        if theirs < minVersion { return .peerTooOld }
        if version < (peerMinVersion ?? 1) { return .peerTooNew }
        return .ok
    }
}

public enum RegionStatus: String, Codable, Sendable {
    case tracking, ocr, lost, paused

    public var spoken: String {
        switch self {
        case .tracking: return "tracking"
        case .ocr: return "reading by screen capture"
        case .lost: return "lost"
        case .paused: return "paused"
        }
    }
}

public struct RegionInfo: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var status: RegionStatus
    public init(id: String, name: String, status: RegionStatus) {
        self.id = id; self.name = name; self.status = status
    }
}

public struct Update: Codable, Equatable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable { case partial, final, reset }
    public var seq: UInt64
    public var regionID: String
    public var kind: Kind
    /// Identifies one message inside a region. Partials and the final for the same message share it.
    public var messageID: Int
    /// Full current text of the message (not a delta).
    public var text: String
    public var time: Double
    /// True when sent as catch-up after a reconnect. The phone must not read these aloud.
    public var replay: Bool
    /// Compact links only: keep this many characters of the message's last text, then add `text`.
    public var keep: Int?
    public var id: UInt64 { seq }
    public init(seq: UInt64, regionID: String, kind: Kind, messageID: Int, text: String, time: Double, replay: Bool = false) {
        self.seq = seq; self.regionID = regionID; self.kind = kind
        self.messageID = messageID; self.text = text; self.time = time; self.replay = replay
    }
}

/// Mac to phone.
public enum ServerMessage: Codable, Sendable {
    case hello(epoch: String, seq: UInt64, macName: String, version: Int?, minVersion: Int?)
    case regions([RegionInfo])
    case update(Update)
    case status(regionID: String, status: RegionStatus)
    case ping
}

/// Phone to Mac.
public enum ClientMessage: Codable, Sendable {
    case resume(epoch: String, lastSeq: UInt64, version: Int?, minVersion: Int?)
    case resend(regionID: String)
    case ping
}

public enum RegionStepper {
    /// The region `step` places after `current`, wrapping round. With no current region, the first or last.
    public static func id(in ids: [String], from current: String?, step: Int) -> String? {
        guard !ids.isEmpty else { return nil }
        guard let current, let i = ids.firstIndex(of: current) else { return step < 0 ? ids.last : ids.first }
        return ids[((i + step) % ids.count + ids.count) % ids.count]
    }
}

public enum Delta {
    /// The part of `new` that was not in `old`, when `new` extends `old`. Otherwise all of `new`.
    public static func newPart(old: String?, new: String) -> String {
        guard let old, !old.isEmpty else { return new }
        guard new.hasPrefix(old) else {
            // Only the last characters changed, such as markdown markers vanishing: start at the word that changed.
            let common = zip(old, new).prefix { $0 == $1 }.count
            guard common >= 8, old.count - common <= max(8, old.count / 5) else { return new }
            let start = new.prefix(common).lastIndex(where: \.isWhitespace) ?? new.startIndex
            return new[start...].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return String(new.dropFirst(old.count)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
