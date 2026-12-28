import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Learns how far a load has got.
public typealias ProgressReporter = @Sendable (ProgressEvent) async -> Void

public protocol PullSource: Sendable {
    /// `including` comes along even if the level of its repository says otherwise: the pull request on the screen and the one from a tapped notification.
    /// `asking`: only whether it is still open, for every notification that is still on the device. That takes one request at most, all of a pull request
    /// at least three. Then it is in `leftOut` or `closed`, or in neither if that did not work.
    func load(_ s: RepoLevels, including: Set<Pull.ID>, asking: Set<Pull.ID>, report: @escaping ProgressReporter) async throws -> Overview
    /// The list of files of a pull request that `load` delivered without one.
    func files(_ v: Pull) async throws -> [ChangedFile]
    func commits(_ v: Pull) async throws -> [Commit]
    func changes(_ v: Pull) async throws -> [FileChange]
    func job(_ v: Pull, _ l: JobLink) async throws -> Job
    /// Why a finished, red job failed.
    func excerpt(_ v: Pull, _ l: JobLink, _ j: Job) async throws -> LogExcerpt
    /// What was changed in this period and is merged. `MergeHistory` puts it together.
    func merged(_ z: Period, _ s: RepoLevels) async throws -> [MergedPull]
    func mergedPull(_ g: MergedPull) async throws -> Pull
}

public extension PullSource {
    func load(_ s: RepoLevels, including: Set<Pull.ID>, report: @escaping ProgressReporter) async throws -> Overview {
        try await load(s, including: including, asking: [], report: report)
    }
}

public struct Overview: Sendable {
    public let pulls: [Pull]
    /// What is missing, so that the list does not look complete: "owner", "owner/repo" or "owner/repo#number".
    public let notLoaded: [String]
    /// Open, but not loaded because of the level of their repository, or because it was only asked for with `asking`.
    public let leftOut: Set<Pull.ID>
    /// Only among `pulls` because someone wants to see exactly this one. It does not belong in the list.
    public let onRequest: Set<Pull.ID>
    /// Repositories without a choice of their own in which the user may not merge.
    public let readOnlyRepos: Set<String>
    /// Repositories of which the app knows every open pull request. Only here does a missing one mean that it is no longer open.
    public let completeRepos: Set<String>
    /// The user's repositories in which they may merge, or the server does not say otherwise. In all others "Only what concerns me" applies at first.
    public let mergeableRepos: Set<String>
    /// Asked for one by one and no longer open, or no longer visible to the user. In lower case.
    public let closed: Set<Pull.ID>
    public init(pulls: [Pull], notLoaded: [String], leftOut: Set<Pull.ID> = [], onRequest: Set<Pull.ID> = [],
                readOnlyRepos: Set<String> = [], completeRepos: Set<String> = [], mergeableRepos: Set<String> = [], closed: Set<Pull.ID> = []) {
        self.pulls = pulls; self.notLoaded = notLoaded
        self.leftOut = leftOut; self.onRequest = onRequest; self.readOnlyRepos = readOnlyRepos
        self.completeRepos = completeRepos; self.mergeableRepos = mergeableRepos; self.closed = closed
    }
}

public enum FetchError: CoreError {
    case http(Int), tooLarge, noResponse, incomplete, unreadable, notInSample, noActions, noDetails, noLog
    public var kind: ErrorKind { .fetch(self) }
}

func giteaDecoder() -> JSONDecoder {
    let d = JSONDecoder()
    d.keyDecodingStrategy = .convertFromSnakeCase
    d.dateDecodingStrategy = .iso8601
    return d
}

/// Invented pull requests that come with the app, to look at without signing in. As of 2026-12-23.
public struct SampleSource: PullSource {
    struct Repo: Decodable {
        struct Detail: Decodable { let checks: [Check]; let files: [ChangedFile]; let commits: [Commit]?; let diff: String?; let jobs: [String: Job]?; let logs: [String: String]?; let reviews: [Review]? }
        /// Missing if the protection rules cannot be read.
        let protection: [BranchProtection]?
        let pulls: [PullRequest]
        let details: [String: Detail]
        let merged: [PullRequest]?
    }
    struct Contents: Decodable { let repos: [String: Repo]; let notLoaded: [String] }
    /// 2026-12-23, 12:00 UTC. The merge history counts from here as well, otherwise the samples would be older than a year at some point.
    public static let recorded = Date(timeIntervalSince1970: 1_798_027_200)
    private let days: Int
    /// Due dates move along with the days since the recording, otherwise all of them would soon have passed.
    public init(now: Date = .now) { days = max(0, Int(now.timeIntervalSince(Self.recorded) / 86400)) }

    static var file: URL { Bundle.module.url(forResource: "sample", withExtension: "json")! }
    /// What someone has changed. Every copy of this source shares it, a new one starts over.
    let edited = SampleEdits()
    private func data() throws -> Contents {
        let raw = try Data(contentsOf: Self.file), texts = edited.now.texts
        // The answers of Gitea cannot be changed once they are read, so it happens before.
        guard !texts.isEmpty, var file = try JSONSerialization.jsonObject(with: raw) as? [String: Any], var repos = file["repos"] as? [String: [String: Any]]
        else { return try giteaDecoder().decode(Contents.self, from: raw) }
        for (name, r) in repos {
            repos[name]?["pulls"] = (r["pulls"] as? [[String: Any]] ?? []).map { p in
                p.merging((p["number"] as? Int).flatMap { texts["\(name)#\($0)"] }.map { ["body": $0.text] } ?? [:]) { $1 }
            }
        }
        file["repos"] = repos
        return try giteaDecoder().decode(Contents.self, from: JSONSerialization.data(withJSONObject: file))
    }
    /// In the sample everything concerns the user that was not opened by a bot.
    private static func foreign(_ p: PullRequest) -> Bool { p.user.login.hasSuffix("-bot") }

    /// Everything is already there, so there is nothing to report on the way.
    public func load(_ s: RepoLevels, including: Set<Pull.ID>, asking _: Set<Pull.ID>, report _: @escaping ProgressReporter) async throws -> Overview {
        let everything = try overview()
        let dropped = Set(everything.pulls.filter {
            switch s.level($0.repo, canMerge: true) { case .all: false; case .mine: Self.foreign($0.pr); case .hidden: true }
        }.map(\.id))
        return Overview(pulls: everything.pulls.filter { !dropped.contains($0.id) || including.contains($0.id) }, notLoaded: everything.notLoaded,
                     leftOut: dropped.subtracting(including), onRequest: dropped.intersection(including), completeRepos: everything.completeRepos, mergeableRepos: everything.mergeableRepos)
    }
    func overview() throws -> Overview {
        let d = try data()
        let v = d.repos.flatMap { name, r in
            r.pulls.compactMap { p in
                r.details[String(p.number)].map {
                    let s = r.protection?.rule(for: p.base.ref)
                    return Pull(repo: name, pr: p, checks: $0.checks.map { $0.shifted(days: days) }, files: s?.knowsFiles == true ? $0.files : nil, protection: s,
                                   reviews: $0.reviews ?? [])
                }
            }
        }
        return Overview(pulls: v, notLoaded: d.notLoaded, completeRepos: Set(d.repos.keys), mergeableRepos: Set(d.repos.keys))
    }
    public func files(_ v: Pull) async throws -> [ChangedFile] {
        try detail(v)?.files ?? []
    }
    public func commits(_ v: Pull) async throws -> [Commit] {
        guard let c = try detail(v)?.commits else { throw FetchError.notInSample }
        return c
    }
    public func changes(_ v: Pull) async throws -> [FileChange] {
        guard let d = try detail(v)?.diff else { throw FetchError.notInSample }
        return FileChange.parse(Data(d.utf8))
    }
    /// As if the running step had only just started, otherwise it would have been running for days.
    public func job(_ v: Pull, _ l: JobLink) async throws -> Job {
        guard let j = try detail(v)?.jobs?[String(l.job)] else { throw FetchError.notInSample }
        guard let start = j.allSteps.first(where: { $0.state == .running })?.startedAt else { return j }
        return j.shifted(by: Self.start.timeIntervalSince(start))
    }
    public func excerpt(_ v: Pull, _ l: JobLink, _ j: Job) async throws -> LogExcerpt {
        guard let log = try detail(v)?.logs?[String(l.job)] else { throw FetchError.notInSample }
        return LogExcerpt(Data(log.utf8), cutOff: false, job: j)
    }
    private static let start = Date.now - 27
    public func merged(_ z: Period, _ s: RepoLevels) async throws -> [MergedPull] {
        try data().repos.flatMap { name, r in
            (r.merged ?? []).compactMap { p in
                p.mergedAt.map {
                    MergedPull(repo: name, number: p.number, title: p.title, text: p.body ?? "", mergedAt: $0,
                              foreign: s.level(name, canMerge: true) == .mine && Self.foreign(p))
                }
            }
        }.filter { $0.mergedAt >= z.from && $0.mergedAt <= z.until ?? .distantFuture }
    }
    public func mergedPull(_ g: MergedPull) async throws -> Pull {
        guard let r = try data().repos[g.repo], let p = r.merged?.first(where: { $0.number == g.number }), let d = r.details[String(g.number)]
        else { throw FetchError.notInSample }
        return Pull(repo: g.repo, pr: p, checks: d.checks, files: d.files, protection: .unprotected)
    }
    private func detail(_ v: Pull) throws -> Repo.Detail? { try data().repos[v.repo]?.details[String(v.pr.number)] }
}

/// What is different from the files of the sample.
final class SampleEdits: @unchecked Sendable {
    struct State {
        /// By "owner/repo#number".
        var texts: [String: (text: String, version: Int)] = [:], labels: [String: [LabelAnswer]] = [:]
        /// The numbers of the cards in a column, from the top.
        var columns: [BoardColumn.ID: [Int]] = [:]
    }
    private let lock = NSLock()
    private var state = State()
    var now: State { lock.withLock { state } }
    func change(_ c: (inout State) -> Void) { lock.withLock { c(&state) } }
}

/// Lets at most as many tasks through at once as there are slots.
actor Gate {
    private var free: Int
    private var waiting: [CheckedContinuation<Void, Never>] = []
    init(_ slots: Int) { free = slots }

    private func enter() async {
        if free > 0 { free -= 1 } else { await withCheckedContinuation { waiting.append($0) } }
    }
    private func leave() {
        if waiting.isEmpty { free += 1 } else { waiting.removeFirst().resume() }
    }
    nonisolated func pass<T: Sendable>(_ work: @Sendable () async throws -> T) async throws -> T {
        await enter()
        do {
            try Task.checkCancellation()
            let t = try await work()
            await leave()
            return t
        } catch {
            await leave()
            throw error
        }
    }
}

/// The user's repositories from the last load. The recently merged ones need them many times.
actor RepoList {
    private var repos: [RepoInfo] = [], since = Date.distantPast
    func remember(_ r: [RepoInfo], at time: Date = .now) { repos = r; since = time }
    /// `nil` if it was never loaded or is older.
    func recent(_ age: TimeInterval) -> [RepoInfo]? { since > .now - age ? repos : nil }
}

/// Conflicts that Gitea confirmed when asked. They remain until something happens on one of the two branches.
actor ConflictList {
    private struct State: Hashable { let repo: String, number: Int, head: String, target: String }
    private var confirmed: Set<State> = []
    private func state(_ repo: String, _ p: PullRequest) -> State? {
        p.base.sha.map { State(repo: repo, number: p.number, head: p.head.sha, target: $0) }
    }
    func knows(_ repo: String, _ p: PullRequest) -> Bool { state(repo, p).map(confirmed.contains) ?? false }
    func remember(_ repo: String, _ p: PullRequest) { if let s = state(repo, p) { confirmed.insert(s) } }
}

/// Whether Gitea said at least once that the token lacks a scope.
actor ScopeGap {
    private(set) var seen = false
    func remember() { seen = true }
}

/// Read-only: There is deliberately no way here to send anything but GET.
struct Gitea: PullSource {
    let base: URL, token: String
    /// The id of the account that is signed in.
    let account: Int
    let network: HTTPClient
    let gate = Gate(4)
    let repos: RepoList
    let conflicts: ConflictList
    /// This is how long Gitea has to check a pull request again.
    let pause: Duration
    let gap = ScopeGap()

    init(base: URL, token: String, account: Int,
         configuration: URLSessionConfiguration = .ephemeral, network: HTTPClient? = nil, repos: RepoList = RepoList(),
         conflicts: ConflictList = ConflictList(), pause: Duration = .seconds(2)) {
        self.base = base; self.token = token; self.account = account; self.repos = repos; self.conflicts = conflicts; self.pause = pause
        self.network = network ?? HTTPClient(configuration)
    }

    /// `tail`: only this many bytes, from the end. The server may send everything anyway.
    func raw(_ path: String, _ query: [URLQueryItem] = [], tail: Int? = nil) async throws -> (HTTPURLResponse, Data) {
        var a = URLRequest(url: base.appending(path: "api/v1/repos/\(path)").appending(queryItems: query))
        a.setValue("token \(token)", forHTTPHeaderField: "Authorization")
        if let tail {
            a.setValue("bytes=-\(tail)", forHTTPHeaderField: "Range")
            // A piece of a compressed answer could not be unpacked.
            a.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        }
        let request = a
        return try await gate.pass {
            let (h, data) = try await network.fetch(request)
            guard h.statusCode == 200 || h.statusCode == 206 && tail != nil else {
                if h.statusCode == 403, ScopeRefusal(data) != nil { await gap.remember() }
                throw FetchError.http(h.statusCode)
            }
            return (h, data)
        }
    }

    func pr(_ v: Pull) async throws -> PullRequest { try await fetch("\(v.repo)/pulls/\(v.pr.number)").0 }
    /// The same pull request as it is in Gitea now.
    func fresh(_ v: Pull) async throws -> Pull {
        async let rules = rules(v.repo)
        let p = try await pull(v.repo, v.pr.number)
        return try await assemble(v.repo, p, protection(v.repo, rules, [p])[p.base.ref])
    }

    /// Like `fresh`, but frugal: two requests, three with required approvals, as long as commits and target are the same. Rules and file list then stay
    /// as they were. Before a merge `Session.merge` reads everything again anyway.
    func refresh(_ v: Pull) async throws -> Pull {
        guard let protection = v.protection else { return try await fresh(v) }
        async let checks = checks(v.repo, v.pr.head.sha)
        async let reviews = reviews(v.repo, v.pr.number, protection)
        let p = try await pr(v)
        guard p.head.sha == v.pr.head.sha, p.base.ref == v.pr.base.ref else { return try await fresh(v) }
        return Pull(repo: v.repo, pr: p, checks: try await checks, files: v.files, protection: protection, reviews: try await reviews)
    }

    /// The search cannot filter by "merged" or sort by merge time (Gitea 28.4.0).
    func merged(_ z: Period, _ s: RepoLevels) async throws -> [MergedPull] {
        var query: [URLQueryItem] = [.init(name: "since", value: z.from.ISO8601Format())]
        if let until = z.until { query.append(.init(name: "before", value: until.ISO8601Format())) }
        // Right after loading the open pull requests and while paging on, the repository list is already there.
        let byTime = query, u = try await context(s, age: z.until == nil ? 60 : 3600)
        async let concerning: [ClosedPull] = mine("closed", byTime)
        async let byOwner: [(String, Result<[ClosedPull], any Error>)] = search("closed", in: u, byTime)
        // Other repositories of the same owner stay in here, invisibly: `MergeHistory` counts them and stops at some point. If an owner is missing,
        // everything fails. Otherwise the period would count as loaded.
        let (mine, others) = try await (concerning, byOwner.flatMap { try $0.1.get() })
        let concerned = Set(mine.map(\.id))
        return try (others + mine).unique().compactMap { try $0.merged(
            foreign: u.level($0.repository.fullName) == .mine && !concerned.contains($0.id), neighbor: !u.repos.contains($0.repository.fullName)) }
    }

    /// A merged pull request to look at. `head.sha` is no good for this: If the branch still or again exists, it points to its latest commit. The commits
    /// of the pull request stay as they were at the merge, the latest one comes first.
    func mergedPull(_ g: MergedPull) async throws -> Pull {
        async let p: PullRequest = fetch("\(g.repo)/pulls/\(g.number)").0
        let (commits, _): ([Commit]?, Int?) = try await fetch("\(g.repo)/pulls/\(g.number)/commits", [
            .init(name: "limit", value: "1"), .init(name: "files", value: "false"), .init(name: "verification", value: "false"),
        ])
        guard let commit = commits?.first else { return Pull(repo: g.repo, pr: try await p, checks: [], files: nil, protection: nil) }
        // What was required no longer matters.
        return Pull(repo: g.repo, pr: try await p, checks: try await checks(g.repo, commit.sha), files: nil, protection: .unprotected)
    }

    /// Only those of the repositories. For the ones of an organization the notifier would need another scope.
    func labels(_ repos: Set<String>) async -> Set<String> {
        struct Entry: Decodable, Identifiable { let id: Int, name: String }
        let found = try? await gather(repos.sorted()) { r in try await all("\(r)/labels", []) { (a: [Entry]?) in a } }
        return Set((found ?? []).flatMap { (try? $0.1.get()) ?? [] }.map(\.name))
    }

    public func files(_ v: Pull) async throws -> [ChangedFile] { try await files(v.repo, v.pr.number) }
    public func commits(_ v: Pull) async throws -> [Commit] {
        try await all("\(v.repo)/pulls/\(v.pr.number)/commits", [
            .init(name: "files", value: "false"), .init(name: "verification", value: "false"),
        ], strict: true) { (a: [Commit]?) in a }
    }
    public func changes(_ v: Pull) async throws -> [FileChange] {
        FileChange.parse(try await raw("\(v.repo)/pulls/\(v.pr.number).diff").1)
    }
    public func job(_ v: Pull, _ l: JobLink) async throws -> Job {
        do {
            let j: Job = try await fetch("\(v.repo)/actions/jobs/\(l.job)").0
            // Up to Gitea 1.25 the check gives the position of the job instead of its id. Then someone else's job would arrive here.
            guard let u = j.htmlUrl.flatMap(URL.init(string:)), u.path().hasSuffix("/\(v.repo)\(l.path)") else { throw FetchError.noDetails }
            return j
        } catch FetchError.http(403) { throw FetchError.noActions } catch FetchError.http(404) { throw FetchError.noDetails }
    }
    /// Logs can be huge, and the message is almost always shortly before the end.
    public func excerpt(_ v: Pull, _ l: JobLink, _ j: Job) async throws -> LogExcerpt {
        do {
            let (s, cutOff) = try await excerpt(v, l, j, tail: 256 << 10)
            return s.kind == .end && cutOff ? try await excerpt(v, l, j, tail: 4 << 20).0 : s
        } catch FetchError.http(403) { throw FetchError.noActions } catch FetchError.http(404) { throw FetchError.noLog }
    }
    private func excerpt(_ v: Pull, _ l: JobLink, _ j: Job, tail: Int) async throws -> (LogExcerpt, cutOff: Bool) {
        let (h, data) = try await raw("\(v.repo)/actions/jobs/\(l.job)/logs", tail: tail)
        let cutOff = h.statusCode == 206 && h.value(forHTTPHeaderField: "Content-Range")?.hasPrefix("bytes 0-") != true
        return (LogExcerpt(data, cutOff: cutOff, job: j), cutOff)
    }
}
