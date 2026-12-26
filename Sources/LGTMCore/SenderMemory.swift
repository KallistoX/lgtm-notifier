import Foundation

/// What the relay has from a sender.
public enum SenderReport: Equatable, Sendable {
    /// Nothing, or nothing any more.
    case none
    case accepted(SenderState)
    /// Another sender with the same setup code. It waits until someone accepts it.
    case newcomer(SenderState)
}

public enum SenderHealth: Equatable, Sendable {
    case good
    /// It has not reported for over an hour.
    case silent
    case trouble(SenderTrouble)
    /// It does not work with the latest settings yet, or still not after a few minutes.
    case applying, settingsNotUsed
    /// It does not know everything that was chosen.
    case misunderstood
}

/// What this device knows about its sender. Stays when the app closes, otherwise the switches would be gone without a network.
public struct SenderMemory: Codable, Equatable, Sendable {
    /// It reports every 15 minutes.
    static let silence: TimeInterval = 3600
    /// By then the current sender has written again, if it is still running.
    static let interval: TimeInterval = 1200
    /// After notifications were off, it only asks once an hour whether they are back on.
    static let comeback: TimeInterval = 4500
    /// It looks every minute.
    static let patience: TimeInterval = 300

    private let server: String
    public private(set) var state: SenderState?
    public private(set) var newcomer: SenderState?
    private var declined: Data?
    /// Number of the settings at the relay, and since when they are there.
    private var number: Int?, since: Date?
    /// Since when there is nothing from a sender at the relay. Turning notifications off deletes it there.
    private var emptySince: Date?
    /// When the app last looked. Is not kept: Only a new look can tell that a sender is silent.
    private var checked: Date?

    private enum CodingKeys: String, CodingKey { case server, state, newcomer, declined, number, since, emptySince }

    public init(server: String) { self.server = server }

    public func encoded() -> Data? { try? JSONEncoder().encode(self) }

    /// `true`: The sender does not know the current settings and cannot find them out on its own. The app has to store them again.
    @discardableResult
    public mutating func take(_ r: SenderReport, at now: Date = .now) -> Bool {
        let before = state?.id
        // Both write to the same place. What a newcomer wrote just now may cover what the current sender said.
        if case .newcomer(let s) = r, now.timeIntervalSince(s.seen) < Self.interval {} else { checked = now }
        switch r {
        case .none: emptySince = emptySince ?? now
        case .accepted(let s):
            state = s
            emptySince = nil
            if newcomer?.id == s.id { newcomer = nil }
        case .newcomer(let s): if s.id != declined { newcomer = s }
        }
        return state?.id != before || isBehind
    }
    /// The settings are at the relay under this number.
    public mutating func stored(_ n: Int, at now: Date = .now) {
        if n != number { number = n; since = now }
    }
    /// Keep the current sender. The same newcomer does not ask again.
    public mutating func decline() {
        declined = newcomer?.id
        newcomer = nil
    }

    /// The number the sender works with. The app has to count on from there.
    public var used: Int? { state?.usedSettings }
    /// The sender knows a higher number than this device and would reject everything new.
    var isBehind: Bool { (used ?? 0) > (number ?? .max) }

    /// `nil`: Nobody has reported yet, or the app has not looked since it started.
    public var health: SenderHealth? {
        guard let state, let checked else { return nil }
        if let emptySince { return checked.timeIntervalSince(emptySince) > Self.comeback ? .silent : .applying }
        if checked.timeIntervalSince(state.seen) > Self.silence { return .silent }
        if let t = state.trouble { return .trouble(t) }
        if let number, let since, (used ?? 0) < number { return checked.timeIntervalSince(since) > Self.patience ? .settingsNotUsed : .applying }
        return state.misunderstood ? .misunderstood : .good
    }
}

extension SenderMemory {
    /// Starts over after a new setup code, for another server, or if it is unreadable.
    public static func read(_ data: Data?, server: String, _ p: PushKeys?) -> Self {
        guard let data, let m = try? JSONDecoder().decode(Self.self, from: data), m.server == server, let sender = p?.sender, m.state?.id == sender else { return Self(server: server) }
        return m
    }
}
