import Foundation

/// What someone wants to see from a repository.
public enum RepoLevel: String, Codable, CaseIterable, Sendable {
    case all
    /// Opened by the user, assigned to them or waiting for their review, also through a team.
    case mine
    /// Missing everywhere and not loaded.
    case hidden
}

/// The level for each repository, only on this device.
public struct RepoLevels: Codable, Equatable, Sendable {
    /// Names of repositories only mean something on their server.
    private let server: String
    private var levels: [String: RepoLevel] = [:]
    public init(server: String) { self.server = server }

    private enum StoredKey: String, CodingKey { case server, levels, repos, olderLevels = "stufen" }
    public init(from d: any Decoder) throws {
        let c = try d.container(keyedBy: StoredKey.self)
        server = try c.decode(String.self, forKey: .server)
        // Up to version 126 there was only a list of hidden repositories.
        for r in try c.decodeIfPresent([String].self, forKey: .repos) ?? [] { levels[r] = .hidden }
        for (r, s) in try c.decodeIfPresent([String: String].self, forKey: .levels) ?? [:] { levels[r] = RepoLevel(rawValue: s) }
        for (r, s) in try c.decodeIfPresent([String: String].self, forKey: .olderLevels) ?? [:] { levels[r] = OlderNames.level(s) }
    }
    public func encode(to e: any Encoder) throws {
        var c = e.container(keyedBy: StoredKey.self)
        try c.encode(server, forKey: .server)
        try c.encode(levels.mapValues(\.rawValue), forKey: .levels)
    }

    /// If something is missing, unreadable or from another server, the default applies everywhere.
    public static func read(_ data: Data?, server: String) -> Self {
        guard let data, let a = try? JSONDecoder().decode(Self.self, from: data), a.server == server else { return Self(server: server) }
        return a
    }

    func chosen(_ repo: String) -> RepoLevel? { levels[repo] }
    var chosenLevels: [String: RepoLevel] { levels }
    var chosenRepos: Set<String> { Set(levels.keys) }
    /// Without a choice, what the app is for counts: merging. Where the user may not do that, only their own concerns them.
    func level(_ repo: String, canMerge: Bool?) -> RepoLevel { levels[repo] ?? (canMerge == false ? .mine : .all) }
    public func isHidden(_ repo: String) -> Bool { levels[repo] == .hidden }
    public mutating func set(_ repo: String, _ s: RepoLevel) { levels[repo] = s }

    /// What belongs in the list. Hidden ones disappear at once, even if they are still loaded.
    public func visible(_ s: Overview) -> [Pull] { s.pulls.filter { !isHidden($0.repo) && !s.onRequest.contains($0.id) } }
    public func visible(_ g: [MergedPull]) -> [MergedPull] { g.filter { !isHidden($0.repo) && !$0.foreign } }
    /// How many open pull requests are hidden by the level of their repository. Only from repositories that the app has asked for completely.
    public func hiddenCount(_ s: Overview) -> Int {
        let visibleIDs = Set(visible(s).map(\.id))
        return s.pulls.count { !visibleIDs.contains($0.id) && s.completeRepos.contains($0.repo) } + s.leftOut.count { s.completeRepos.contains(repoPart($0)) }
    }
    public func hiddenCount(_ g: [MergedPull]) -> Int { g.count { !$0.neighbor } - visible(g).count { !$0.neighbor } }
    /// What was missing when loading: "a/b" for a whole repository, "a/b#3" for one pull request.
    public func missing(_ names: [String]) -> [String] { names.filter { !isHidden(repoPart($0)) } }

    public struct Row: Identifiable, Hashable, Sendable {
        public let repo: String
        /// `nil`: The app has not asked for all of them.
        public let open: Int?
        /// How many of them are in the list.
        public let shown: Int
        public let level: RepoLevel
        public var id: String { repo }
    }
    /// Repositories with open pull requests and all of those where something can be missing. `including` stays in any case: What someone is changing
    /// right now should not disappear under their finger.
    public func rows(_ s: Overview, including: Set<String> = []) -> [Row] {
        let open = Dictionary(grouping: s.pulls.map(\.repo) + s.leftOut.map(repoPart)) { $0 }.mapValues(\.count)
        let shown = Dictionary(grouping: visible(s), by: \.repo).mapValues(\.count)
        return Set(levels.filter { $0.value != .all }.keys).union(open.keys).union(s.readOnlyRepos).union(including)
            .sorted { ($0.lowercased(), $0) < ($1.lowercased(), $1) }
            .map { Row(repo: $0, open: s.completeRepos.contains($0) ? open[$0] ?? 0 : nil, shown: shown[$0] ?? 0, level: level($0, canMerge: s.mergeableRepos.contains($0))) }
    }
}

/// "a/b#3" -> "a/b"
private func repoPart(_ name: String) -> String { String(name.prefix { $0 != "#" }) }
/// "a/b" -> "a"
func ownerPart(_ repo: String) -> String { String(repo.prefix { $0 != "/" }) }
