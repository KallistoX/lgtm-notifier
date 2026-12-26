import Foundation

/// What the app believes a notification: only which pull request or issue is meant. Everything else it reads from Gitea itself. A notification is input
/// from outside and never the basis for a merge.
public struct NotificationTarget: Hashable, Sendable, Codable {
    public enum Kind: String, Sendable, Codable { case pull, issue }
    let server: String
    public let repo: String
    public let number: Int
    public let kind: Kind

    init(server: String, repo: String, number: Int, kind: Kind) {
        self.server = server; self.repo = repo; self.number = number; self.kind = kind
    }

    /// The values are under "lgtm", next to Apple's "aps". `nil` if they do not have the right form.
    public init?(_ userInfo: [AnyHashable: Any]) {
        guard let own = userInfo["lgtm"] as? [String: Any], JSONSerialization.isValidJSONObject(own),
              let data = try? JSONSerialization.data(withJSONObject: own),
              let m = try? JSONDecoder().decode(Self.self, from: data), m.isValid
        else { return nil }
        self = m
    }
    /// The way `init` reads it again.
    public var userInfo: [String: Any] { ["server": server, "repo": repo, "number": number, "kind": kind.rawValue] }

    /// iOS stacks notifications from the same repository.
    public var thread: String { "\(server)/\(repo)".lowercased() }

    var isValid: Bool {
        !server.isEmpty && number > 0 && repo.wholeMatch(of: /[A-Za-z0-9._\-]+\/[A-Za-z0-9._\-]+/) != nil
            && !repo.split(separator: "/").contains { $0 == "." || $0 == ".." }
    }

    /// Like `Pull.id`, except for upper and lower case.
    public var pullID: Pull.ID { "\(repo)#\(number)" }
    /// "repo #12"
    public var name: String { "\(lastPart(repo)) #\(number)" }

    public func belongs(to server: String?) -> Bool { server.map { same($0, self.server) } ?? false }

    /// Built from the server the user is signed in to, never from an address in the notification.
    public func issueURL(on s: Server) -> URL? {
        kind == .issue && belongs(to: s.display) ? s.base.appending(path: "\(repo)/issues/\(number)") : nil
    }
}

public enum JumpDestination: Hashable, Sendable { case open(Pull.ID), wait, noLongerOpen, notLoaded }

public extension NotificationTarget {
    /// Where a tap leads. `fresh`: Loading only began after the tap. Only then does a missing pull request mean anything.
    func destination(in s: Overview, fresh: Bool) -> JumpDestination {
        if let v = s.pulls.first(where: { same($0.repo, repo) && $0.pr.number == number }) { return .open(v.id) }
        guard fresh, !s.leftOut.contains(where: { same($0, pullID) }) else { return .wait }
        if s.closed.contains(where: { same($0, pullID) }) { return .noLongerOpen }
        if s.notLoaded.contains(where: { same($0, repo) || same($0, pullID) || same($0, ownerPart(repo)) }) { return .notLoaded }
        // Where the app has not asked for all pull requests, a missing one means nothing.
        return s.completeRepos.contains { same($0, repo) } ? .noLongerOpen : .wait
    }
}

/// The pull request from a tapped notification, until it is clear what became of it.
public struct Jump: Sendable {
    public enum Step: Hashable, Sendable {
        case select(Pull.ID), keep
        /// No other pull request may be on the screen either, otherwise someone merges the wrong one.
        case clear
    }
    public let target: NotificationTarget
    /// Opened with the "Changes" button.
    public let changes: Bool
    public let since: Date
    public private(set) var destination = JumpDestination.wait
    /// Only loading after the tap confirms that the pull request is still open.
    public private(set) var finished = false
    private var isShown = false

    public init(_ m: NotificationTarget, changes: Bool, at since: Date = .now) {
        target = m; self.changes = changes; self.since = since
    }

    /// `loadStarted`: when the loading began that `s` comes from.
    public mutating func advance(with s: Overview, loadStarted: Date?) -> Step {
        let fresh = loadStarted.map { $0 >= since } ?? false
        destination = target.destination(in: s, fresh: fresh)
        guard case .open(let id) = destination else { isShown = false; return .clear }
        defer { isShown = true }
        finished = fresh
        return isShown ? .keep : .select(id)
    }
}

/// A notification that is still on the device.
public struct Delivered: Sendable {
    let id: String, at: Date, target: NotificationTarget
    public init(id: String, at: Date, target: NotificationTarget) { self.id = id; self.at = at; self.target = target }
}

public extension [Delivered] {
    /// The pull requests that still have a notification on this device.
    func prs(on server: String?) -> Set<Pull.ID> {
        Set(filter { $0.target.kind == .pull && $0.target.belongs(to: server) }.map(\.target.pullID))
    }
}

public extension Overview {
    /// What can go because the pull request is no longer open. If in doubt, a notification stays.
    func obsolete(_ delivered: [Delivered], server: String?, loadStarted: Date) -> [String] {
        delivered.filter {
            $0.at < loadStarted && $0.target.kind == .pull && $0.target.belongs(to: server)
                && $0.target.destination(in: self, fresh: true) == .noLongerOpen
        }.map(\.id)
    }
}

/// Host names and names in Gitea are not case-sensitive.
private func same(_ a: String, _ b: String) -> Bool { a.lowercased() == b.lowercased() }

/// How Apple recognizes this device. Its text is only available through `hex`, so that it does not end up in a log by accident.
public struct DeviceToken: Equatable, Sendable {
    let bytes: Data
    public init(_ d: Data) { bytes = d }
    var hex: String { bytes.map { let h = String($0, radix: 16); return h.count == 1 ? "0" + h : h }.joined() }
}
extension DeviceToken: Redacted {}
