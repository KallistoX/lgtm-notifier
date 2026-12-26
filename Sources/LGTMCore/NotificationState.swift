import Foundation

// How the state gets stored and passed on. When to notify is decided in `Rules/Notifying.swift`.

extension DueNotification {
    /// The same pull request for the same reason. A new commit replaces the notification about the old one.
    package var place: String { "\(id.lowercased()) \(reason.rawValue)" }
    public func content(_ s: Server) -> PushMessage.Content {
        .item(NotificationTarget(server: s.display, repo: subject.repo, number: subject.number, kind: .pull), reason: reason.rawValue, title: subject.title, checks: subject.checks)
    }
}

extension NotificationState {
    /// Missing or unreadable means starting over, without a flood.
    public static func read(_ data: Data?) -> Self { data.flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? Self() }
    public func encoded() throws -> Data { try JSONEncoder().encode(self) }
}

extension SenderChoice {
    /// Always on: when someone turns notifications off, the app signs the device off at the relay, and the notifier calls `NotificationState.mute()`.
    var settings: NotificationChoice {
        var a = NotificationChoice()
        a.isOn = true; a.evenIfHidden = evenIfHidden
        for (k, e) in reasons { a[k, Catalog(reasons: [], labels: [])] = e }
        return a
    }
    /// The server stays empty. It only matters for saving, and this is never saved.
    var levels: RepoLevels {
        var s = RepoLevels(server: "")
        for (r, level) in repoLevels { s.set(r, level) }
        return s
    }
}
