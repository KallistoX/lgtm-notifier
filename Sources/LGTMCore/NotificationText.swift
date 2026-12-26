import Foundation

/// What there are notifications for. The sender may know more reasons, see `Catalog`.
public enum Reason: String, CaseIterable, Sendable { case ready, red, new, comment, issue }

/// How much a notification says. Anyone can read it on the lock screen, so "Neutral" is the default.
public enum NotificationDetail: String, CaseIterable, Identifiable, Sendable {
    // Stored under these names on devices.
    case neutral, number = "nummer", title = "titel", everything = "alles"
    public var id: Self { self }
    /// If in doubt, the one that reveals nothing.
    public init(stored: String?) { self = stored.flatMap(Self.init) ?? .neutral }
}

/// How the checks are doing, if that fits the reason.
public enum ChecksSummary: Hashable, Sendable { case noChecks, green, allSkipped, checkFailed(String), checksFailed(Int) }

/// What it is about, a pull request or an issue.
public struct Subject: Hashable, Sendable {
    let repo: String, number: Int, title: String, checks: ChecksSummary?
    public init(repo: String, number: Int, title: String, checks: ChecksSummary? = nil) {
        self.repo = repo; self.number = number; self.title = title; self.checks = checks
    }

    init(_ reason: Reason, for v: Pull) {
        // If the pull request updates several things, naming one of them would be misleading.
        let bump = v.bumps.count == 1 ? v.bumps.first : nil
        let checks: ChecksSummary? = switch (reason, v.reason) {
        case (.ready, .ready): v.checks.isEmpty ? .noChecks : v.checks.contains { $0.state == .green } ? .green : .allSkipped
        case (.red, .red): v.redChecks.count == 1 ? .checkFailed(v.redChecks[0].name) : .checksFailed(v.redChecks.count)
        default: nil
        }
        self.init(repo: v.repo, number: v.pr.number, title: bump.map { "\($0.name) \($0.from) → \($0.to)" } ?? v.pr.shortTitle, checks: checks)
    }
}

/// What a notification says, for each level of detail only as much as it may reveal. The app words the sentences.
public enum NotificationText: Hashable, Sendable {
    case neutral(Reason)
    case number(Reason, Int)
    /// "#12 Title"
    case title(Reason, String)
    case everything(Reason, String, repo: String, ChecksSummary?)

    public init(_ reason: Reason, _ b: Subject, detail: NotificationDetail) {
        let headline = "#\(b.number) \(b.title)"
        self = switch detail {
        case .neutral: .neutral(reason)
        case .number: .number(reason, b.number)
        case .title: .title(reason, headline)
        case .everything: .everything(reason, headline, repo: lastPart(b.repo), b.checks)
        }
    }

    public init(_ reason: Reason, for v: Pull, detail: NotificationDetail) { self.init(reason, Subject(reason, for: v), detail: detail) }
}

public extension Pull {
    /// "Ready" means: The button to merge is there in the app.
    var reason: Reason? {
        if obstacle == nil { return .ready }
        return pr.isOpen && !redChecks.isEmpty ? .red : nil
    }
}

/// "owner/repo" -> "repo"
func lastPart(_ repo: String) -> String { repo.split(separator: "/").last.map(String.init) ?? repo }
