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
///
/// Blocks are matched with a diff, so fixed text around a transcript (a footer, a "typing" line, a header)
/// does not make new messages look like a rewrite.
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
    /// The message ID of each block, parallel to `blocks`.
    private var ids: [Int] = []
    private var hasBaseline = false
    private var nextMessageID: Int
    private var latestID: Int?
    /// The message that is still growing, if any.
    private var openID: Int?
    private var lastChange = Date.distantPast

    /// `firstMessageID` must differ between runs of the app, or a phone would overwrite old messages with new ones.
    public init(stability: TimeInterval = 1.5, firstMessageID: Int = 0) {
        self.stability = stability
        nextMessageID = firstMessageID
    }

    /// The latest new or changed block, for "resend last update".
    public var latest: (messageID: Int, text: String)? {
        guard let id = latestID, let t = text(of: id) else { return nil }
        return (id, t)
    }

    public mutating func ingest(_ raw: [String], now: Date = Date()) -> [Event] {
        let new = TextNormalizer.blocks(raw)
        guard hasBaseline else {
            blocks = new; hasBaseline = true
            ids = new.map { _ in allocate() }
            latestID = ids.last
            return []
        }
        // An empty read is nearly always a redraw in progress. Keep what we had.
        if new == blocks || new.isEmpty { return [] }

        var removed = IndexSet(), inserted = IndexSet()
        for change in new.difference(from: blocks) {
            switch change {
            case .remove(let o, _, _): removed.insert(o)
            case .insert(let o, _, _): inserted.insert(o)
            }
        }
        // Text that only disappears is not news, and often comes straight back. Keeping the fuller
        // snapshot means it is not announced again when it does.
        if inserted.isEmpty { return [] }

        // Walk both lists together, pairing removed and inserted blocks in the same gap when one grew from the other.
        var newIDs: [Int] = []
        var grown: [Int] = []       // indices into new
        var added: [Int] = []       // indices into new
        var kept = 0
        var i = 0, j = 0
        var anchored = false        // an unchanged or grown block has been seen
        var head: [Int] = []        // additions before the first such block
        while j < new.count {
            var gapOld: [Int] = [], gapNew: [Int] = []
            while i < blocks.count && removed.contains(i) { gapOld.append(i); i += 1 }
            while j < new.count && inserted.contains(j) { gapNew.append(j); j += 1 }
            for n in gapNew {
                if let at = gapOld.firstIndex(where: { isGrowth(from: blocks[$0], to: new[n], wasOpen: ids[$0] == openID) }) {
                    newIDs.append(ids[gapOld[at]])
                    gapOld.removeFirst(at + 1)
                    grown.append(n)
                    anchored = true
                } else {
                    newIDs.append(allocate())
                    if anchored { added.append(n) } else { head.append(n) }
                }
            }
            if j < new.count, i < blocks.count {
                newIDs.append(ids[i])
                i += 1; j += 1; kept += 1
                anchored = true
            }
        }

        let matched = kept + grown.count
        let old = (blocks: blocks, ids: ids)
        blocks = new; ids = newIDs
        lastChange = now

        // A message that was still growing and is gone now will not grow any more.
        var events: [Event] = []
        if let o = openID, !newIDs.contains(o) {
            if let at = old.ids.firstIndex(of: o) { events.append(Event(kind: .final, messageID: o, text: old.blocks[at])) }
            openID = nil
        }

        if matched == 0 {
            // A status line or other tiny region that simply changed is new text; anything bigger was rewritten.
            if old.blocks.count <= 2 && new.count <= 2 {
                added = head
            } else {
                openID = nil
                let id = allocate()
                latestID = ids.last
                return events + [Event(kind: .reset, messageID: id, text: new.joined(separator: "\n"))]
            }
        } else if matched * 2 < min(old.blocks.count, new.count) {
            // Only a little survives, such as a header and footer around a switched chat.
            if let o = openID, let t = text(of: o) { events.append(Event(kind: .final, messageID: o, text: t)) }
            openID = nil
            let id = allocate()
            latestID = ids.last
            return events + [Event(kind: .reset, messageID: id, text: new.joined(separator: "\n"))]
        }
        // Additions above the first surviving block are older history scrolled into view, so they are not sent.

        let changed = (grown + added).sorted()
        guard let lastIndex = changed.last else { return events }
        if let o = openID, !changed.contains(where: { newIDs[$0] == o }) {
            if let t = text(of: o) { events.append(Event(kind: .final, messageID: o, text: t)) }
        }
        for n in changed {
            events.append(Event(kind: n == lastIndex ? .partial : .final, messageID: newIDs[n], text: new[n]))
        }
        openID = newIDs[lastIndex]
        latestID = openID
        return events
    }

    /// Call periodically. Finalises the open message once it has been stable long enough.
    public mutating func tick(now: Date = Date()) -> [Event] {
        guard let id = openID, now.timeIntervalSince(lastChange) >= stability, let t = text(of: id) else { return [] }
        openID = nil
        return [Event(kind: .final, messageID: id, text: t)]
    }

    /// Forgets the snapshot, so the next read becomes the new baseline. Message IDs keep counting.
    public mutating func reset() {
        blocks = []; ids = []; hasBaseline = false; openID = nil; latestID = nil
    }

    public var isEmpty: Bool { blocks.isEmpty }

    // MARK: private

    private func text(of id: Int) -> String? { ids.lastIndex(of: id).map { blocks[$0] } }

    private mutating func allocate() -> Int { defer { nextMessageID += 1 }; return nextMessageID }

    private func isGrowth(from old: String, to new: String, wasOpen: Bool) -> Bool {
        if new.count > old.count && new.hasPrefix(old) { return true }
        // A streaming reply can be reformatted as it arrives (markdown markers vanishing, for example).
        guard wasOpen, new.count >= old.count else { return false }
        let common = zip(old, new).prefix { $0 == $1 }.count
        // Only the last few characters of the old text may differ.
        return common >= 8 && old.count - common <= max(8, old.count / 5)
    }
}
