import Foundation

/// Something the user should hear about now.
public struct DueNotification: Equatable, Sendable {
    public let reason: Reason, subject: Subject
    package let id: Pull.ID
    let sha: String
    /// The same pull request for the same reason. A new commit replaces the notification about the old one.
    package var place: String { "\(id.lowercased()) \(reason.rawValue)" }
    public func content(_ s: Server) -> PushMessage.Content {
        .item(NotificationTarget(server: s.display, repo: subject.repo, number: subject.number, kind: .pull), reason: reason.rawValue, title: subject.title, checks: subject.checks)
    }
}

/// What the notifier knows about each pull request and has already sent. This is where it is decided when to notify.
public struct NotificationState: Codable, Equatable, Sendable {
    enum Status: Codable, Equatable, Sendable {
        /// Was there before and is not reported.
        case known
        /// Applies, but the delay is still running, or nobody has accepted the notification yet.
        case waiting(Date)
        case sent
    }
    struct Entry: Codable, Equatable, Sendable {
        var sha: String
        /// Since when we have known this commit.
        var since: Date
        var seen: Date
        var labels: [String]
        var statuses: [Reason.RawValue: Status] = [:]
        /// Which reasons the settings allowed last time.
        var allowed: Set<Reason.RawValue> = []
        /// Whether it carried a label for "merges on its own" last time.
        var automatic = false
    }
    public struct Outcome: Equatable, Sendable {
        public let due: [DueNotification]
        /// Look again at this time instead of waiting for the next regular look.
        public let lookAgain: Date?
    }

    /// Right after a push the checks are still missing, and the pull request would look ready.
    static let settling: TimeInterval = 20
    /// How long to keep what no complete load mentions any more.
    static let retention: TimeInterval = 30 * 86400
    /// How far the server's clock and its search may lag behind.
    static let tolerance: TimeInterval = 300

    /// `nil`: never compared yet. Whatever is there then counts as known.
    private(set) var last: Date?
    private(set) var pulls: [Pull.ID: Entry] = [:]
    /// Repositories of which we knew, and wanted, every open pull request.
    private var complete: Set<String> = []
    /// Where we do not know what was there before: hidden, or not loaded the first time. "a", "a/b" or "a/b#1".
    private var unseen: Set<String> = []

    public init() {}
    /// Missing or unreadable means starting over, without a flood.
    public static func read(_ data: Data?) -> Self { data.flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? Self() }
    public func encoded() throws -> Data { try JSONEncoder().encode(self) }

    /// Notifications are off. Nobody reports what happens until they are back on.
    public mutating func mute() { self = Self() }

    /// `levels` as they are set. What was loaded also includes `settings.evenIfHidden`.
    public mutating func compare(_ s: Overview, _ settings: NotificationChoice, _ catalog: Catalog, _ levels: RepoLevels, automatic: Set<String>, now: Date = .now) -> Outcome {
        guard settings.isOn else { mute(); return Outcome(due: [], lookAgain: nil) }
        let loaded = levels.showing(settings.evenIfHidden), missing = Set(s.notLoaded)
        func wantsAll(_ repo: String) -> Bool { loaded.level(repo, canMerge: s.mergeableRepos.contains(repo)) == .all }

        var due: [DueNotification] = [], lookAgain: Date?
        for v in s.pulls where !s.onRequest.contains(v.id) {
            let old = pulls[v.id], labels = (v.pr.labels ?? []).map(\.name).sorted()
            var e = old ?? Entry(sha: v.pr.head.sha, since: now, seen: now, labels: labels)
            if e.sha != v.pr.head.sha {
                e.sha = v.pr.head.sha; e.since = now
                e.statuses = e.statuses.filter { $0.key == Reason.new.rawValue }
            }
            // Someone added a whole repository. Then only what came later is new.
            let repoAdded = !complete.contains(v.repo) && wantsAll(v.repo) && old?.seen != last
                && v.pr.createdAt <= (last ?? now) - Self.tolerance
            let quiet = last == nil || Self.covers(unseen, v.id) || repoAdded
            let isAutomatic = v.pr.carries(automatic), sameLabels = old?.labels == labels

            for reason in [Reason.new, .ready, .red] {
                let k = reason.rawValue
                if reason == .ready {
                    if v.reason == .red { e.statuses[k] = nil }
                    // Right now nobody knows whether it is ready.
                    if v.protectionUnknown, v.reason == nil { continue }
                }
                let allowed = settings.notifies(k, repo: v.repo, labels: labels, catalog, levels)
                defer { if allowed { e.allowed.insert(k) } else { e.allowed.remove(k) } }
                let applies = switch reason {
                case .ready: v.reason == .ready && v.group(automatic: automatic, now: now) != .automatic
                case .red: v.reason == .red
                default: true
                }
                guard applies, allowed else {
                    if case .waiting = e.statuses[k] { e.statuses[k] = nil }
                    continue
                }
                // Nothing happened to the pull request, only the settings changed.
                let settingsChanged = sameLabels && (!e.allowed.contains(k) || reason == .ready && e.automatic && !isAutomatic)
                var since = now
                switch e.statuses[k] {
                case .known, .sent: continue
                case .waiting(let d): since = d
                case nil: break
                }
                if quiet || settingsChanged { e.statuses[k] = .known; continue }
                e.statuses[k] = .waiting(since)
                var from = since + TimeInterval(settings[k, catalog].delay * 60)
                if reason == .ready { from = max(from, e.since + Self.settling) }
                if from <= now { due.append(DueNotification(reason: reason, subject: Subject(reason, for: v), id: v.id, sha: e.sha)) } else { lookAgain = min(lookAgain ?? from, from) }
            }
            e.labels = labels; e.automatic = isAutomatic; e.seen = now
            pulls[v.id] = e
        }

        pulls = pulls.filter { id, e in
            if e.seen == now { return true }
            if s.closed.contains(id.lowercased()) || s.completeRepos.contains(Self.repo(id)) && !s.leftOut.contains(id) && !s.onRequest.contains(id) && !Self.covers(missing, id) { return false }
            return now.timeIntervalSince(e.seen) < Self.retention
        }
        let hidden = loaded.chosenRepos.filter(loaded.isHidden)
        // Whatever is not listed here was loaded this time and is known from now on.
        unseen = unseen.filter { Self.covers(missing, $0) }.union(hidden).union(missing.filter {
            last == nil || Self.covers(unseen, $0) || $0.contains("#") && !complete.contains(Self.repo($0)) && wantsAll(Self.repo($0))
        })
        complete = complete.union(s.completeRepos.filter { !Self.covers(missing, $0) }).filter(wantsAll)
        last = now
        return Outcome(due: due, lookAgain: lookAgain)
    }

    /// With the settings the app has stored.
    public mutating func compare(_ s: Overview, _ w: SenderChoice, _ catalog: Catalog, now: Date = .now) -> Outcome {
        compare(s, w.settings, catalog, w.levels, automatic: w.automaticLabels, now: now)
    }

    /// The relay has it. Until then it comes back with every comparison, as long as it still applies.
    public mutating func accepted(_ n: DueNotification) { set(n, .sent) }
    /// Nobody wants it any more, for example because the iPhone signed off.
    public mutating func dropped(_ n: DueNotification) { set(n, .known) }
    private mutating func set(_ n: DueNotification, _ status: Status) {
        guard pulls[n.id]?.sha == n.sha, case .waiting = pulls[n.id]?.statuses[n.reason.rawValue] else { return }
        pulls[n.id]?.statuses[n.reason.rawValue] = status
    }

    /// Is it listed itself, or its repository, or that one's owner?
    private static func covers(_ names: Set<String>, _ what: String) -> Bool {
        names.contains(what) || names.contains(repo(what)) || names.contains(ownerPart(what))
    }
    private static func repo(_ id: String) -> String { String(id.prefix { $0 != "#" }) }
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
