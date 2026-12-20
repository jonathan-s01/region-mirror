import Foundation

public enum TextNormalizer {
    private static let invisible: Set<Unicode.Scalar> = [
        "\u{200B}", "\u{200C}", "\u{200D}", "\u{200E}", "\u{200F}",
        "\u{2060}", "\u{FEFF}", "\u{00AD}", "\u{202A}", "\u{202B}", "\u{202C}", "\u{202D}", "\u{202E}",
    ]

    public static func normalize(_ s: String) -> String {
        var scalars = String.UnicodeScalarView()
        for u in s.unicodeScalars where !invisible.contains(u) { scalars.append(u) }
        let cleaned = String(scalars).replacingOccurrences(of: "\u{00A0}", with: " ")
        return cleaned.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    public static func blocks(_ raw: [String]) -> [String] {
        raw.map(normalize).filter { !$0.isEmpty }
    }
}

/// Compares successive snapshots of a region (a list of text blocks) and produces events.
public struct ChangeDetector {
    public struct Event: Equatable {
        public var kind: Update.Kind
        public var messageID: Int
        public var text: String
        public init(kind: Update.Kind, messageID: Int, text: String) {
            self.kind = kind; self.messageID = messageID; self.text = text
        }
    }

    public var stability: TimeInterval
    private var blocks: [String] = []
    private var hasBaseline = false
    private var nextMessageID = 0
    private var lastBlockMessageID: Int?
    private var open = false
    private var lastChange = Date.distantPast

    public init(stability: TimeInterval = 1.5) { self.stability = stability }

    /// The latest block, for "resend last update".
    public var latest: (messageID: Int, text: String)? {
        guard let id = lastBlockMessageID, let t = blocks.last else { return nil }
        return (id, t)
    }

    public mutating func ingest(_ raw: [String], now: Date = Date()) -> [Event] {
        let new = TextNormalizer.blocks(raw)
        guard hasBaseline else {
            blocks = new; hasBaseline = true
            lastBlockMessageID = new.isEmpty ? nil : allocate()
            return []
        }
        if new == blocks { return [] }
        lastChange = now
        let old = blocks
        var events: [Event] = []

        guard let m = align(old: old, new: new) else {
            // Large rewrite, a re-render or a switched chat.
            blocks = new
            open = false
            let id = allocate()
            lastBlockMessageID = new.isEmpty ? nil : id
            return [Event(kind: .reset, messageID: id, text: new.joined(separator: "\n"))]
        }

        if m.grew, let id = lastBlockMessageID {
            events.append(Event(kind: .partial, messageID: id, text: new[m.k - 1]))
            open = true
        }
        let appended = Array(new[m.k...])
        if !appended.isEmpty {
            if open, !m.grew, let id = lastBlockMessageID, let last = old.last {
                events.append(Event(kind: .final, messageID: id, text: last))
            } else if open, m.grew, let id = lastBlockMessageID {
                events.append(Event(kind: .final, messageID: id, text: new[m.k - 1]))
            }
            open = false
            for (i, b) in appended.enumerated() {
                let id = allocate()
                lastBlockMessageID = id
                if i == appended.count - 1 {
                    events.append(Event(kind: .partial, messageID: id, text: b))
                    open = true
                } else {
                    events.append(Event(kind: .final, messageID: id, text: b))
                }
            }
        }
        blocks = new
        return events
    }

    /// Call periodically. Finalises the open message once it has been stable long enough.
    public mutating func tick(now: Date = Date()) -> [Event] {
        guard open, now.timeIntervalSince(lastChange) >= stability,
              let id = lastBlockMessageID, let t = blocks.last else { return [] }
        open = false
        return [Event(kind: .final, messageID: id, text: t)]
    }

    public mutating func reset() {
        blocks = []; hasBaseline = false; open = false; lastBlockMessageID = nil
    }

    // MARK: private

    private mutating func allocate() -> Int { defer { nextMessageID += 1 }; return nextMessageID }

    /// Finds how many blocks of `old` (its tail) line up with the head of `new`.
    private func align(old: [String], new: [String]) -> (k: Int, grew: Bool)? {
        if old.isEmpty { return (0, false) }
        let maxK = min(old.count, new.count)
        if maxK == 0 { return nil }
        for k in stride(from: maxK, through: 1, by: -1) {
            let minK = old.count >= 3 ? 2 : 1
            if k < minK { break }
            let tail = Array(old.suffix(k))
            if tail == Array(new.prefix(k)) { return (k, false) }
            if Array(tail.dropLast()) == Array(new.prefix(k - 1)),
               new[k - 1].hasPrefix(tail.last!), new[k - 1] != tail.last! { return (k, true) }
        }
        return nil
    }
}
