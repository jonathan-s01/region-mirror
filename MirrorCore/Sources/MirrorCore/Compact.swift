import Foundation

/// Optional zlib on the plaintext of a message, before sealing. Plain JSON starts with "{".
enum Packing {
    private static let zlib: UInt8 = 0x01

    static func pack(_ json: Data) -> Data {
        guard json.count > 80, let z = try? (json as NSData).compressed(using: .zlib), z.length + 1 < json.count else { return json }
        return Data([zlib]) + (z as Data)
    }

    static func unpack(_ data: Data) throws -> Data {
        guard data.first == zlib else { return data }
        return try (Data(data.dropFirst()) as NSData).decompressed(using: .zlib) as Data
    }
}

/// Sends a growing message as "keep this many characters, then add the rest". Both ends hold one of
/// these per connection and see the same updates in the same order, so their memories stay equal.
struct DeltaState {
    static let limit = 200
    private var texts: [String: String] = [:]
    private var order: [String] = []

    mutating func encode(_ update: Update) -> Update {
        var out = update
        let key = "\(update.regionID)/\(update.messageID)"
        if let old = texts[key] {
            let keep = zip(old.unicodeScalars, update.text.unicodeScalars).prefix { $0 == $1 }.count
            if keep > 8 {
                out.keep = keep
                out.text = String(String.UnicodeScalarView(update.text.unicodeScalars.dropFirst(keep)))
            }
        }
        remember(key, update.text)
        return out
    }

    mutating func decode(_ update: Update) throws -> Update {
        var out = update
        let key = "\(update.regionID)/\(update.messageID)"
        if let keep = update.keep {
            guard let old = texts[key], keep >= 0, keep <= old.unicodeScalars.count else { throw MirrorError.protocolViolation }
            out.text = String(String.UnicodeScalarView(old.unicodeScalars.prefix(keep))) + update.text
            out.keep = nil
        }
        remember(key, out.text)
        return out
    }

    private mutating func remember(_ key: String, _ text: String) {
        if texts.updateValue(text, forKey: key) == nil {
            order.append(key)
            if order.count > Self.limit { texts[order.removeFirst()] = nil }
        }
    }
}

/// While a slow link is busy, holds back partial updates so only the newest of each message goes out.
struct Outbox {
    private(set) var held: [Update] = []

    /// What to send now, in order.
    mutating func offer(_ m: ServerMessage, busy: Bool) -> [ServerMessage] {
        if case .update(let u) = m {
            held.removeAll { $0.regionID == u.regionID && $0.messageID == u.messageID }
            if u.kind == .partial && busy { held.append(u); return [] }
        }
        return drain() + [m]
    }

    mutating func drain() -> [ServerMessage] {
        defer { held = [] }
        return held.map { .update($0) }
    }
}
