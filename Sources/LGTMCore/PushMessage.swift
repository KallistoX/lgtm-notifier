import Foundation

/// What travels encrypted: only values, no sentence. The iPhone words that in its own language.
public struct PushMessage: Equatable, Sendable {
    public enum Content: Equatable, Sendable {
        /// Without a pull request, for example the test message. The name can be newer than this app, and so can the reason.
        case notice(String)
        /// More than anyone wants to get one by one, for example after the notifier was accepted only days later. Leads to the list.
        case several(Int)
        case item(NotificationTarget, reason: String, title: String, checks: ChecksSummary?)
    }
    let to: DeliveryAddress
    let at: Date
    public let content: Content
    public init(to: DeliveryAddress, at: Date = .now, _ content: Content) { self.to = to; self.at = at; self.content = content }

    public static let probe = "probe"
    /// Another sender uses the same setup code and waits until someone accepts it.
    package static let newSender = "new-sender"
    /// The notifier has read the first list. From now on it reports.
    package static let setUp = "set-up"
    /// Gitea no longer accepts the notifier's token, or it may do more or less than read. The reason is in the sender's state.
    package static let accessTrouble = "access"
    /// All of them have the same length, otherwise it would reveal something about the title. In bytes.
    static let length = 1500
    static let lifetime: TimeInterval = 86_400

    /// Someone on the way could have sent an old or foreign message once more.
    func isValid(for a: DeliveryAddress, at now: Date) -> Bool { to == a && now.timeIntervalSince(at) <= Self.lifetime }

    public var target: NotificationTarget? { if case .item(let m, _, _, _) = content { m } else { nil } }

    public func text(_ detail: NotificationDetail) -> PushText {
        switch content {
        case .notice(Self.probe): .probe
        case .notice(Self.newSender): .newSender
        case .notice(Self.setUp): .setUp
        case .notice(Self.accessTrouble): .accessTrouble
        case .notice: .unknownNews
        case .several(let n): .several(n)
        case .item(let m, let reason, let title, let checks):
            Reason(rawValue: reason).map { .item(NotificationText($0, Subject(repo: m.repo, number: m.number, title: title, checks: checks), detail: detail)) } ?? .unknownNews
        }
    }
}

public enum PushText: Hashable, Sendable {
    /// There is something, but more is not known or must not be said here.
    case unknownNews
    case probe
    case newSender, setUp, accessTrouble
    case several(Int)
    case item(NotificationText)
}

// MARK: - Wire format

extension PushMessage {
    private struct Raw: Codable {
        var to: String
        var at: Int
        var notice: String?
        /// Next to the notice "several". An app from before that does not know it and says that there is something new.
        var count: Int?
        var target: NotificationTarget?
        var reason: String?
        var title: String?
        var checks: Checks?
        struct Checks: Codable {
            var kind: String
            var name: String?
            var count: Int?
        }
    }

    func plaintext() throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // Whatever needs many escape characters gets longer than expected. Then shorten it further.
        for room in [400, 200, 100, 50] {
            var d = try e.encode(raw(room))
            guard d.count <= Self.length else { continue }
            d.append(contentsOf: repeatElement(UInt8(ascii: " "), count: Self.length - d.count))
            return d
        }
        throw RelayError.tooLarge
    }

    private func raw(_ room: Int) -> Raw {
        var r = Raw(to: to.text, at: Int(at.timeIntervalSince1970))
        switch content {
        case .notice(let h): r.notice = h
        case .several(let n): r.notice = several; r.count = n
        case .item(let m, let reason, let title, let checks):
            r.target = m; r.reason = reason; r.title = shortened(title, room)
            r.checks = switch checks {
            case nil: nil
            case .noChecks: .init(kind: "none")
            case .green: .init(kind: "green")
            case .allSkipped: .init(kind: "skipped")
            case .checkFailed(let n): .init(kind: "red", name: shortened(n, room / 2))
            case .checksFailed(let n): .init(kind: "red", count: n)
            }
        }
        return r
    }

    init(plaintext d: Data) throws {
        guard let r = try? JSONDecoder().decode(Raw.self, from: d), let a = DeliveryAddress(text: r.to) else { throw RelayError.unreadable }
        to = a
        at = Date(timeIntervalSince1970: TimeInterval(r.at))
        if r.notice == several, let n = r.count, n > 0 { content = .several(n); return }
        if let h = r.notice { content = .notice(h); return }
        guard let m = r.target, m.isValid, let reason = r.reason else { throw RelayError.unreadable }
        let checks: ChecksSummary? = switch (r.checks?.kind, r.checks?.name, r.checks?.count) {
        case ("none", _, _): .noChecks
        case ("green", _, _): .green
        case ("skipped", _, _): .allSkipped
        case ("red", let n?, _): .checkFailed(n)
        case ("red", _, let n?): .checksFailed(n)
        default: nil
        }
        content = .item(m, reason: reason, title: r.title ?? "", checks: checks)
    }
}

private let several = "several"

/// Never in the middle of a character, not even in an emoji made of several.
private func shortened(_ s: String, _ bytes: Int) -> String {
    guard s.utf8.count > bytes else { return s }
    var result = "", left = bytes - "…".utf8.count
    for z in s {
        left -= z.utf8.count
        if left < 0 { break }
        result.append(z)
    }
    return result + "…"
}
