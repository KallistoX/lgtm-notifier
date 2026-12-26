import Foundation

/// A merged pull request the way the search across all repositories lists it. The rest is only loaded when it is opened.
public struct MergedPull: Identifiable, Hashable, Sendable {
    /// "owner/repo"
    public let repo: String
    public let number: Int
    /// Without a prefix like "fix:".
    public let title: String
    public let mergedAt: Date
    public let bump: VersionBump?
    /// Does not concern the user, in a repository where they only want to see what does.
    let foreign: Bool
    /// Only came along because it belongs to the same owner. Nobody asked for this repository.
    let neighbor: Bool
    /// Like `Pull.id`.
    public var id: String { "\(repo)#\(number)" }
    public var repoName: String { lastPart(repo) }

    init(repo: String, number: Int, title: String, text: String, mergedAt: Date, foreign: Bool = false, neighbor: Bool = false) {
        self.repo = repo; self.foreign = foreign; self.neighbor = neighbor; self.number = number; self.title = withoutPrefix(title); self.mergedAt = mergedAt
        bump = VersionBump.parse(text).first
    }
}

/// A closed pull request in the search. If one of these fields is missing, reading should fail: Otherwise a changed answer from Gitea would mean "nothing merged".
struct ClosedPull: RepoHit {
    struct Merge: Decodable, Sendable { let merged: Bool; let mergedAt: Date? }
    let id: Int
    let number: Int
    let title: String
    let body: String?
    let repository: Hit.Repo
    let pullRequest: Merge

    /// `nil` if it was only closed.
    func merged(foreign: Bool, neighbor: Bool) throws -> MergedPull? {
        guard pullRequest.merged else { return nil }
        guard let mergedAt = pullRequest.mergedAt else { throw FetchError.unreadable }
        return MergedPull(repo: repository.fullName, number: number, title: title, text: body ?? "", mergedAt: mergedAt, foreign: foreign, neighbor: neighbor)
    }
}

/// Last changed between these times. The first one has no `until`: What was added only just now belongs in there, too.
public struct Period: Hashable, Sendable {
    let from: Date
    let until: Date?
}

/// What was merged most recently, back to a year in batches.
///
/// Gitea can only filter by the last change. That is never older than the merge: Whoever has everything changed since some point also has everything
/// merged since. What was merged earlier and changed later waits here until its period is complete, otherwise something would slip in between while
/// loading more.
public struct MergeHistory: Sendable {
    private static let day: TimeInterval = 86400
    /// This many should become visible per batch.
    private static let enough = 20
    /// A batch loads at most this many, for example when a very active repository is hidden. The last piece may go over.
    private static let limit = 200

    private let start: Date
    private let end: Date
    /// Everything back to here is loaded.
    private var since: Date
    private var length = day
    private var found: [MergedPull.ID: MergedPull] = [:]
    private var goal = 0
    private var loaded = 0

    public init(start: Date = .now) { self.start = start; since = start; end = start - 365 * Self.day }

    /// The newest first.
    public var list: [MergedPull] {
        found.values.filter { $0.mergedAt >= since && since < start }.sorted { ($0.mergedAt, $0.id) > ($1.mergedAt, $1.id) }
    }
    public var finished: Bool { since <= end }

    fileprivate mutating func newBatch(_ a: RepoLevels) { goal = a.visible(list).count + Self.enough; loaded = 0 }

    /// The next piece, as long as the batch has not brought enough.
    fileprivate func next(_ a: RepoLevels) -> Period? {
        guard !finished, loaded < Self.limit, a.visible(list).count < goal else { return nil }
        let from = since - length
        // No small remainder that would need another request.
        return Period(from: from.timeIntervalSince(end) < length ? end : from, until: since == start ? nil : since)
    }

    fileprivate mutating func add(_ new: [MergedPull], from z: Period) {
        for g in new { found[g.id] = g }
        since = z.from
        loaded += new.count
        if new.count < Self.enough { length *= 3 }
    }
}

public extension PullSource {
    /// Loads the next batch. If it fails halfway, `r` keeps what is already there.
    func loadMore(_ r: inout MergeHistory, _ a: RepoLevels) async throws {
        r.newBatch(a)
        while let z = r.next(a) { r.add(try await merged(z, a), from: z) }
    }
}

public struct MergeDay: Identifiable, Sendable {
    /// The start of the day.
    public let id: Date
    public let prs: [MergedPull]
}

public extension [MergedPull] {
    /// The days in local time, the order stays.
    func byDay(zone: TimeZone = .current) -> [MergeDay] {
        var k = Calendar(identifier: .gregorian)
        k.timeZone = zone
        return Dictionary(grouping: self) { k.startOfDay(for: $0.mergedAt) }.map(MergeDay.init).sorted { $0.id > $1.id }
    }
}
