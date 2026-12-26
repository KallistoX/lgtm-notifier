import Foundation

public extension Pull {
    /// Only if Gitea calls it that. Whatever waits for a runner, a date or some other service is not running.
    var isRunning: Bool { checks.contains(where: \.isRunning) }
}

public struct RepoCount: Identifiable, Hashable, Sendable {
    /// "owner/repo"
    public let id: String
    /// With the owner only if the name exists twice.
    public let name: String
    public let open: Int
}

public extension [Pull] {
    func byRepo() -> [RepoCount] { tally(map(\.repo)) }
}
public extension LoadProgress {
    /// The search already knows how many pull requests are open where.
    func byRepo() -> [RepoCount] { tally((rows ?? []).map(\.repo)) }
}

/// The repositories with the most open pull requests first.
private func tally(_ repos: [String]) -> [RepoCount] {
    let counts = Dictionary(grouping: repos) { $0 }.mapValues(\.count)
    let names = Dictionary(grouping: counts.keys, by: lastPart)
    return counts.map { repo, n in RepoCount(id: repo, name: names[lastPart(repo)]!.count > 1 ? repo : lastPart(repo), open: n) }
        .sorted { ($1.open, $0.name.lowercased(), $0.id) < ($0.open, $1.name.lowercased(), $1.id) }
}

public struct DayCount: Identifiable, Hashable, Sendable {
    /// The start of the day.
    public let id: Date
    public let count: Int
}

private func startOfWeek(_ until: Date, _ k: Calendar) -> Date { k.date(byAdding: .day, value: -6, to: k.startOfDay(for: until))! }
private func calendar(_ zone: TimeZone) -> Calendar {
    var k = Calendar(identifier: .gregorian)
    k.timeZone = zone
    return k
}

public extension [MergedPull] {
    /// The last 7 days in local time, today last. Days without a merge are listed with 0.
    func perDay(until: Date = .now, zone: TimeZone = .current) -> [DayCount] {
        let k = calendar(zone), start = startOfWeek(until, k)
        let counts = Dictionary(grouping: self) { k.startOfDay(for: $0.mergedAt) }.mapValues(\.count)
        return (0..<7).map { i in
            let day = k.date(byAdding: .day, value: i, to: start)!
            return DayCount(id: day, count: counts[day] ?? 0)
        }
    }
}

/// What was merged in the last 7 days. After the first time only what has changed since is loaded.
public struct MergeWeek: Sendable {
    /// The clocks of device and server do not agree.
    private static let margin: TimeInterval = 3600
    private var found: [MergedPull.ID: MergedPull] = [:]
    private var loadedUntil: Date?
    public init() {}
    public var list: [MergedPull] { Array(found.values) }

    fileprivate func period(from start: Date) -> Period { Period(from: max(start, loadedUntil.map { $0 - Self.margin } ?? start), until: nil) }
    fileprivate mutating func add(_ new: [MergedPull], from start: Date, now: Date) {
        for g in new { found[g.id] = g }
        found = found.filter { $0.value.mergedAt >= start }
        loadedUntil = now
    }
}

public extension PullSource {
    /// If it fails, `w` stays as it was.
    func refresh(_ w: inout MergeWeek, _ s: RepoLevels, now: Date = .now, zone: TimeZone = .current) async throws {
        let start = startOfWeek(now, calendar(zone))
        w.add(try await merged(w.period(from: start), s), from: start, now: now)
    }
}
