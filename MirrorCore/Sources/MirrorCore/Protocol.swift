import Foundation

/// Wire protocol, version 1. JSON messages, each sealed with AES-GCM and length-prefixed.
public enum Wire {
    public static let version = 1
    public static let serviceType = "_regionmirror._tcp"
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
    public var id: UInt64 { seq }
    public init(seq: UInt64, regionID: String, kind: Kind, messageID: Int, text: String, time: Double, replay: Bool = false) {
        self.seq = seq; self.regionID = regionID; self.kind = kind
        self.messageID = messageID; self.text = text; self.time = time; self.replay = replay
    }
}

/// Mac to phone.
public enum ServerMessage: Codable, Sendable {
    case hello(epoch: String, seq: UInt64, macName: String)
    case regions([RegionInfo])
    case update(Update)
    case status(regionID: String, status: RegionStatus)
    case ping
}

/// Phone to Mac.
public enum ClientMessage: Codable, Sendable {
    case resume(epoch: String, lastSeq: UInt64)
    case resend(regionID: String)
    case ping
}

public enum Delta {
    /// The part of `new` that was not in `old`, when `new` extends `old`. Otherwise all of `new`.
    public static func newPart(old: String?, new: String) -> String {
        guard let old, !old.isEmpty, new.hasPrefix(old) else { return new }
        return String(new.dropFirst(old.count)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
