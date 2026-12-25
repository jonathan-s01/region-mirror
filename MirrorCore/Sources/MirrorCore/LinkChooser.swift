import Foundation

public enum Route: Hashable, Sendable { case network, bluetooth }

/// Decides when to connect and over what: the network when it works, Bluetooth when it does not.
public struct LinkChooser: Sendable {
    /// How long to look for the network before settling for Bluetooth.
    public static let grace: TimeInterval = 5
    /// How long the network must be visible before leaving a working Bluetooth link for it.
    public static let stable: TimeInterval = 5
    /// How long after a failed network attempt Bluetooth is left alone.
    public static let backoff: TimeInterval = 45
    public static let retry: TimeInterval = 2

    private var networkSince: Date?
    private var offlineSince: Date?
    private var failed: [Route: Date] = [:]

    public init() {}

    public mutating func connectionFailed(_ route: Route, now: Date = Date()) { failed[route] = now }
    public mutating func connectionSucceeded(_ route: Route) { failed[route] = nil }

    /// The route for a connection the person asks for: the network, unless it has just failed.
    public func preferred(_ routes: [Route], now: Date = Date()) -> Route {
        if routes.contains(.bluetooth) && (failed(.network, within: Self.backoff, of: now) || !routes.contains(.network)) { return .bluetooth }
        return .network
    }

    private func failed(_ route: Route, within t: TimeInterval, of now: Date) -> Bool {
        failed[route].map { now.timeIntervalSince($0) < t } ?? false
    }

    /// Call about once a second. `current` is the working link, nil if there is none.
    /// Returns the route to connect over now, if any.
    public mutating func next(network: Bool, bluetooth: Bool, current: Route?, connecting: Bool, now: Date = Date()) -> Route? {
        networkSince = network ? networkSince ?? now : nil
        if current != nil { offlineSince = nil } else { offlineSince = offlineSince ?? now }
        if connecting { return nil }

        switch current {
        case .network:
            return nil
        case .bluetooth:
            guard let since = networkSince, now.timeIntervalSince(since) >= Self.stable,
                  !failed(.network, within: Self.backoff, of: now) else { return nil }
            return .network
        case nil:
            let networkResting = failed(.network, within: Self.backoff, of: now)
            if network && !networkResting { return .network }
            if bluetooth && !failed(.bluetooth, within: Self.retry, of: now)
                && (networkResting || now.timeIntervalSince(offlineSince ?? now) >= Self.grace) { return .bluetooth }
            // Nothing else to try.
            if network && !bluetooth && !failed(.network, within: Self.retry, of: now) { return .network }
            return nil
        }
    }
}
