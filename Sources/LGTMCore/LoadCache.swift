import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What did not change since the last look, so that it is not loaded again. Only for the notifier, which loads every minute.
///
/// Two things tell it that something changed: Gitea's search for pull requests updated since the last look, and the latest commit of the target branch.
/// Neither notices checks and reviews. Those are not kept here but read every time. After `maxAge` everything is loaded again anyway.
actor LoadCache {
    private struct Owner { let loaded: Date; var asked: Date; var hits: [Hit] }
    private struct List {
        let loaded: Date, pulls: [PullRequest]
        /// Gitea checks for conflicts only after a change. Until it was loaded twice with nothing in between, "can be merged" may be out of date.
        let settled: Bool
        var changed = false
        var targets: [String: String?] { Dictionary(pulls.map { ($0.base.ref, $0.base.sha) }) { a, b in a == b ? a : nil } }
    }
    private let maxAge: TimeInterval, overlap: TimeInterval
    private var owners: [String: Owner] = [:], lists: [String: List] = [:]
    /// By the server's clock, which can be different from the one here.
    private var serverTime: Date?

    /// `overlap`: how many seconds before the last look to start, for changes that were being saved at that moment.
    init(maxAge: TimeInterval, overlap: TimeInterval) { self.maxAge = maxAge; self.overlap = overlap }

    func heard(_ h: HTTPURLResponse) {
        guard let t = h.value(forHTTPHeaderField: "date").flatMap(ServerPause.date) else { return }
        serverTime = max(serverTime ?? t, t)
    }
    /// To be asked before a search, not after it.
    var now: Date? { serverTime }
    func forget() { owners = [:]; lists = [:] }

    /// Since when to search for changes. `nil`: Search for everything that is open.
    func since(_ owner: String) -> Date? { owners[owner].flatMap { $0.loaded > .now - maxAge ? $0.asked - overlap : nil } }
    func store(_ owner: String, _ hits: [Hit], asked: Date?) {
        owners[owner] = asked.map { Owner(loaded: .now, asked: $0, hits: hits) }
        for h in hits { lists[h.repository.fullName]?.changed = true }
    }
    /// `changes` also holds closed ones. Returns everything that is open.
    func update(_ owner: String, _ changes: [Hit], asked: Date?) -> [Hit] {
        guard var o = owners[owner] else { return changes.filter(\.isOpen) }
        let ids = Set(changes.map(\.id))
        o.hits = o.hits.filter { !ids.contains($0.id) } + changes.filter(\.isOpen)
        if let asked { o.asked = asked }
        owners[owner] = o
        for h in changes { lists[h.repository.fullName]?.changed = true }
        return o.hits
    }

    /// The list from last time and the latest commit of each target branch back then. `nil` if it has to be loaded.
    func list(_ repo: String) -> (pulls: [PullRequest], targets: [String: String])? {
        guard let l = lists[repo], l.settled, !l.changed, l.loaded > .now - maxAge else { return nil }
        let known = l.targets.compactMapValues { $0 }
        return known.count == l.targets.count ? (l.pulls, known) : nil
    }
    func store(_ repo: String, _ pulls: [PullRequest]) {
        let earlier = lists[repo], new = List(loaded: .now, pulls: pulls, settled: false)
        lists[repo] = List(loaded: .now, pulls: pulls, settled: earlier.map { !$0.changed && $0.targets == new.targets } ?? false)
    }
}

/// Branch protection per repository, kept for a while. Only for the notifier, which loads every minute.
actor RuleCache {
    private let maxAge: TimeInterval
    private var stored: [String: (at: Date, rules: [String: BranchProtection])] = [:]
    init(maxAge: TimeInterval) { self.maxAge = maxAge }
    private func recent(_ repo: String) -> [String: BranchProtection]? { stored[repo].flatMap { $0.at > .now - maxAge ? $0.rules : nil } }
    func has(_ repo: String) -> Bool { recent(repo) != nil }
    /// `nil` if even one is missing.
    func rules(_ repo: String, _ targets: Set<String>) -> [String: BranchProtection]? { recent(repo).flatMap { targets.isSubset(of: $0.keys) ? $0 : nil } }
    /// Unreadable ones are not part of `rules`, so they are missing here as well.
    func store(_ repo: String, _ rules: [String: BranchProtection]) { stored[repo] = (.now, rules) }
}
