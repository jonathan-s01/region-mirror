import Foundation

/// Recent updates, kept for catch-up. Each streaming message holds one slot, so a long reply
/// cannot push finished messages out.
struct UpdateRing {
    private(set) var updates: [Update] = []
    var limit = 500

    mutating func append(_ u: Update) {
        updates.removeAll { $0.kind == .partial && $0.regionID == u.regionID && $0.messageID == u.messageID }
        updates.append(u)
        if updates.count > limit { updates.removeFirst(updates.count - limit) }
    }

    func since(_ seq: UInt64) -> [Update] { updates.filter { $0.seq > seq } }
}

extension Update {
    /// Text this long still fits in a frame when every byte needs a six-byte JSON escape. A frame over the limit
    /// would close the connection, and again after every reconnect, because catch-up sends it again.
    static let maxTextBytes = 512 * 1024

    /// The end of `text`, which is the newest part, if it is too long to send.
    static func clip(_ text: String) -> String {
        guard text.utf8.count > maxTextBytes else { return text }
        // Do not start in the middle of a character.
        return "…" + String(decoding: text.utf8.suffix(maxTextBytes).drop { $0 & 0xC0 == 0x80 }, as: UTF8.self)
    }
}

/// One pairing code: valid for a short time and a few tries.
struct PairingWindow {
    static let lifetime: TimeInterval = 120
    static let maxAttempts = 5

    let code: String
    let expires: Date
    private(set) var attempts = 0

    init(code: String, now: Date = Date()) {
        self.code = code
        expires = now.addingTimeInterval(Self.lifetime)
    }

    var isUsedUp: Bool { attempts >= Self.maxAttempts }

    /// Counts a try and says whether it may be checked.
    mutating func attempt(now: Date = Date()) -> Bool {
        guard now < expires, !isUsedUp else { return false }
        attempts += 1
        return true
    }
}

/// What the phone has seen, so the Mac can send only what it missed.
struct CatchUpCursor: Equatable {
    private(set) var epoch = ""
    private(set) var lastSeq: UInt64 = 0

    /// A new epoch means the Mac app restarted and its numbering began again.
    mutating func hello(epoch new: String) {
        if new != epoch { epoch = new; lastSeq = 0 }
    }

    mutating func saw(_ seq: UInt64) { lastSeq = max(lastSeq, seq) }
}

/// Decides when a connection is dead.
struct Liveness {
    static let connectTimeout: TimeInterval = 12
    static let silenceTimeout: TimeInterval = 16
    static let pingInterval: TimeInterval = 5

    let started: Date
    var authenticated = false
    private var lastHeard: Date
    /// Silence only counts once the other side has shown that it sends pings (protocol 2).
    private var expectsPings = false

    init(now: Date = Date()) { started = now; lastHeard = now }

    mutating func heard(ping: Bool, now: Date = Date()) {
        lastHeard = now
        if ping { expectsPings = true }
    }

    func isDead(now: Date = Date()) -> Bool {
        if !authenticated { return now.timeIntervalSince(started) > Self.connectTimeout }
        return expectsPings && now.timeIntervalSince(lastHeard) > Self.silenceTimeout
    }
}
