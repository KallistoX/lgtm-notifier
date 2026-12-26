import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Learns how far a load has got.
public typealias ProgressReporter = @Sendable (ProgressEvent) async -> Void

public protocol PullSource: Sendable {
    /// `including` comes along even if the level of its repository says otherwise: the open pull request and the one from a notification.
    func load(_ s: RepoLevels, including: Set<Pull.ID>, report: @escaping ProgressReporter) async throws -> Overview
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

public struct Overview: Sendable {
    public let pulls: [Pull]
    /// What is missing, so that the list does not look complete: "owner", "owner/repo" or "owner/repo#number".
    public let notLoaded: [String]
    /// Open, but not loaded because of the level of their repository.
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
    private func data() throws -> Contents {
        try giteaDecoder().decode(Contents.self, from: Data(contentsOf: Self.file))
    }
    /// In the sample everything concerns the user that was not opened by a bot.
    private static func foreign(_ p: PullRequest) -> Bool { p.user.login.hasSuffix("-bot") }

    /// Everything is already there, so there is nothing to report on the way.
    public func load(_ s: RepoLevels, including: Set<Pull.ID>, report _: @escaping ProgressReporter) async throws -> Overview {
        let everything = try load()
        let dropped = Set(everything.pulls.filter {
            switch s.level($0.repo, canMerge: true) { case .all: false; case .mine: Self.foreign($0.pr); case .hidden: true }
        }.map(\.id))
        return Overview(pulls: everything.pulls.filter { !dropped.contains($0.id) || including.contains($0.id) }, notLoaded: everything.notLoaded,
                     leftOut: dropped.subtracting(including), onRequest: dropped.intersection(including), completeRepos: everything.completeRepos, mergeableRepos: everything.mergeableRepos)
    }
    private func load() throws -> Overview {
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
    func forget() { since = .distantPast }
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

/// Where the app searches and which level applies there.
struct RepoContext: Sendable {
    let own: [String: RepoInfo], levels: RepoLevels
    init(_ r: [RepoInfo], _ s: RepoLevels) {
        own = Dictionary(r.map { ($0.fullName, $0) }) { a, _ in a }; levels = s
    }
    /// Where one is not involved, one may not merge either. If the server does not say so for one of the user's repositories, "all" applies as usual.
    func canMerge(_ repo: String) -> Bool? { own[repo].map(\.canMerge) ?? false }
    func level(_ repo: String) -> RepoLevel { levels.level(repo, canMerge: canMerge(repo)) }
    func isReadOnly(_ repo: String) -> Bool { levels.chosen(repo) == nil && canMerge(repo) == false }
    var repos: Set<String> { levels.chosenRepos.union(own.keys) }
    /// The owners of the repositories of which the user wants to see everything.
    var owners: [String] { Set(repos.filter { level($0) == .all }.map(ownerPart)).sorted() }
    /// For others the owner may be gone by now.
    func isInvolved(with b: String) -> Bool { own.keys.contains { ownerPart($0) == b } }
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
    private let account: Int
    private let network: HTTPClient
    private let gate = Gate(4)
    private let repos: RepoList
    private let conflicts: ConflictList
    /// This is how long Gitea has to check a pull request again.
    private let pause: Duration
    let gap = ScopeGap()
    /// Only for the notifier. The app reads everything every time.
    private let ruleCache: RuleCache?, throttle: Throttle?, cache: LoadCache?
    /// How old the repository list may be when loading, in seconds.
    private let repoListAge: TimeInterval

    init(base: URL, token: String, account: Int,
         configuration: URLSessionConfiguration = .ephemeral, network: HTTPClient? = nil, repos: RepoList = RepoList(),
         conflicts: ConflictList = ConflictList(), pause: Duration = .seconds(2),
         ruleCache: RuleCache? = nil, throttle: Throttle? = nil, cache: LoadCache? = nil, repoListAge: TimeInterval = 0) {
        self.ruleCache = ruleCache; self.throttle = throttle; self.cache = cache; self.repoListAge = repoListAge
        self.base = base; self.token = token; self.account = account; self.repos = repos; self.conflicts = conflicts; self.pause = pause
        self.network = network ?? HTTPClient(configuration)
    }

    /// The answer and, if Gitea gives it, the number of entries across all pages.
    private func fetch<T: Decodable & Sendable>(_ path: String, _ query: [URLQueryItem] = [], as: T.Type = T.self) async throws -> (T, total: Int?) {
        let (h, data) = try await raw(path, query)
        let value: T
        do { value = try giteaDecoder().decode(T.self, from: data) } catch is DecodingError { throw FetchError.unreadable }
        return (value, h.value(forHTTPHeaderField: "X-Total-Count").flatMap(Int.init))
    }

    /// `tail`: only this many bytes, from the end. The server may send everything anyway.
    private func raw(_ path: String, _ query: [URLQueryItem] = [], tail: Int? = nil) async throws -> (HTTPURLResponse, Data) {
        var a = URLRequest(url: base.appending(path: "api/v1/repos/\(path)").appending(queryItems: query))
        a.setValue("token \(token)", forHTTPHeaderField: "Authorization")
        if let tail {
            a.setValue("bytes=-\(tail)", forHTTPHeaderField: "Range")
            // A piece of a compressed answer could not be unpacked.
            a.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        }
        let request = a
        return try await gate.pass {
            if await throttle?.stopped == true { throw FetchError.http(429) }
            let h: HTTPURLResponse, data: Data
            do { (h, data) = try await network.fetch(request) } catch let e as URLError {
                if e.code != .cancelled { await throttle?.slowDown() }
                throw e
            }
            await throttle?.check(h)
            await cache?.heard(h)
            guard h.statusCode == 200 || h.statusCode == 206 && tail != nil else {
                if h.statusCode == 403, ScopeRefusal(data) != nil { await gap.remember() }
                throw FetchError.http(h.statusCode)
            }
            return (h, data)
        }
    }

    /// All pages. The server decides how many entries fit on one, so its total counts. `strict`: rather fail than hide a gap.
    ///
    /// If the total drops while paging, an entry has slipped to a page that was already read and is missing. Then start over. If the list does not
    /// settle, it counts as not loaded.
    private func all<S: Decodable & Sendable, T: Identifiable>(
        _ path: String, _ query: [URLQueryItem] = [], strict: Bool = false, _ unpack: (S) -> [T]?
    ) async throws -> [T] {
        for _ in 1...3 {
            if let list = try await onePass(path, query, strict: strict, unpack) { return list }
        }
        throw FetchError.incomplete
    }

    /// All pages once. `nil` if the list became shorter meanwhile.
    private func onePass<S: Decodable & Sendable, T: Identifiable>(
        _ path: String, _ query: [URLQueryItem], strict: Bool, _ unpack: (S) -> [T]?
    ) async throws -> [T]? {
        var result: [T] = [], known = Set<T.ID>(), counted = 0, latest: Int?
        for page in 1...100 {
            let (answer, total): (S, Int?) = try await fetch(path, query + [
                .init(name: "limit", value: "50"), .init(name: "page", value: "\(page)"),
            ])
            if let total {
                if let latest, total < latest { return nil }
                latest = total
            }
            let part = unpack(answer) ?? []
            counted += part.count
            // If the list shifts while paging, an entry comes twice.
            result += part.filter { known.insert($0.id).inserted }
            if part.isEmpty || counted >= total ?? .max {
                if strict, let total, result.count < total { throw FetchError.incomplete }
                return result
            }
        }
        throw FetchError.tooLarge
    }

    /// Open or closed pull requests. Only to be used by the two below: Without an owner and without a relation to the user, Gitea returns the pull
    /// requests of all public repositories on the server.
    private func search<T: RepoHit>(_ state: String, _ query: [URLQueryItem]) async throws -> [T] {
        try await all("issues/search", [.init(name: "type", value: "pulls"), .init(name: "state", value: state)] + query) { (a: [T]?) in a }
    }

    /// One search per owner, which includes their other repositories. One search per repository would mean far more requests, and the counter of open
    /// pull requests in the repository list is not reliable.
    private func search<T: RepoHit>(_ state: String, in u: RepoContext, _ query: [URLQueryItem] = []) async throws -> [(String, Result<[T], any Error>)] {
        try await gather(u.owners) { b in
            // To Gitea, empty would mean: all.
            guard !b.isEmpty else { return [] }
            return try await search(state, owner: b, in: u, query)
        }
    }
    private func search<T: RepoHit>(_ state: String, owner: String, in u: RepoContext, _ query: [URLQueryItem]) async throws -> [T] {
        do { return try await search(state, query + [.init(name: "owner", value: owner)]) } catch FetchError.http(400) where !u.isInvolved(with: owner) { return [] }
    }

    /// Everything that is open, by owner. With a cache it only asks for what changed since the last look. `unknown`: Something changed in a repository
    /// that is not in the list, so it may be a new one.
    private func open(in u: RepoContext) async throws -> (found: [(String, Result<[Hit], any Error>)], unknown: Bool) {
        guard let cache else { return (try await search("open", in: u), false) }
        let found = try await gather(u.owners) { b -> ([Hit], unknown: Bool) in
            guard !b.isEmpty else { return ([], false) }
            let asked = await cache.now
            guard let since = await cache.since(b) else {
                let hits: [Hit] = try await search("open", owner: b, in: u, [])
                await cache.store(b, hits, asked: asked)
                return (hits, false)
            }
            // Closed ones as well, otherwise nothing would say that they are gone.
            let changes: [Hit] = try await search("all", owner: b, in: u, [.init(name: "since", value: since.ISO8601Format())])
            return (await cache.update(b, changes, asked: asked), changes.contains { !u.repos.contains($0.repository.fullName) })
        }
        return (found.map { ($0, $1.map(\.0)) }, found.contains { (try? $0.1.get())?.unknown == true })
    }

    /// What concerns the user, no matter in which repository. Several filters in one request would all have to match at once. Whoever has reviewed no
    /// longer counts as requested, hence `reviewed` as well (Gitea 28.4.0). If one fails, everything fails: Otherwise the very pull request that waits
    /// for the user might be missing.
    private func mine<T: RepoHit>(_ state: String, _ query: [URLQueryItem] = []) async throws -> [T] {
        try await withThrowingTaskGroup(of: [T].self) { g in
            for f in ["created", "assigned", "review_requested", "reviewed"] {
                g.addTask { try await search(state, query + [.init(name: f, value: "true")]) }
            }
            return try await g.reduce(into: []) { $0 += $1 }.unique()
        }
    }

    /// `age`: how old the remembered repository list may be, in seconds. 0 always asks.
    private func context(_ s: RepoLevels, age: TimeInterval) async throws -> RepoContext {
        struct Answer: Decodable { let data: [RepoInfo]? }
        if age > 0, let r = await repos.recent(age) { return RepoContext(r, s) }
        // With zero or less, Gitea would return all repositories on the server.
        guard account > 0 else { throw SignInError.signInAgain }
        let r = try await all("search", [.init(name: "uid", value: "\(account)"), .init(name: "sort", value: "alpha")]) { (a: Answer) in a.data }
        await repos.remember(r)
        return RepoContext(r, s)
    }

    public func load(_ s: RepoLevels, including: Set<Pull.ID>, report: @escaping ProgressReporter) async throws -> Overview {
        async let own = context(s, age: repoListAge)
        async let concerning: [Hit] = mine("open")
        var (u, mine) = try await (own, concerning)
        var (found, unknown) = try await open(in: u)
        if unknown {
            u = try await context(s, age: 0)
            (found, _) = try await open(in: u)
        }

        var hits: [Hit] = [], missing: [String] = [], cause: (any Error)?, asked = Set<String>()
        for (owner, r) in found {
            switch r {
            case .success(let t): hits += t.filter { u.repos.contains($0.repository.fullName) }; asked.insert(owner)
            case .failure(let e): missing.append(owner); cause = cause ?? e
            }
        }
        hits = (hits + mine).unique()
        let completeRepos = u.repos.filter { asked.contains(ownerPart($0)) }

        // Which single pull requests from repositories that are not loaded completely.
        let wanted = Dictionary(including.map { ($0.lowercased(), $0) }) { a, _ in a }, concerned = Set(mine.map(\.id))
        var singles: [String: [Int]] = [:], leftOut = Set<Pull.ID>(), onRequest = Set<Pull.ID>(), loadCompletely = Set<String>()
        for t in hits {
            let repo = t.repository.fullName, id = "\(repo)#\(t.number)", level = u.level(repo)
            if level == .all, completeRepos.contains(repo) { loadCompletely.insert(repo) }
            else if level != .hidden, concerned.contains(t.id) { singles[repo, default: []].append(t.number) }
            else if wanted[id.lowercased()] != nil { singles[repo, default: []].append(t.number); onRequest.insert(id) }
            else { leftOut.insert(id) }
        }
        // By repository, the newest first within it.
        await report(.expected(hits.map { PullPreview(repo: $0.repository.fullName, number: $0.number, title: $0.title, text: $0.body) }
            .filter { !leftOut.contains($0.id) && !onRequest.contains($0.id) }
            .sorted { ($0.repo.lowercased(), $0.repo, $1.number) < ($1.repo.lowercased(), $1.repo, $0.number) }))

        // What no search lists and what is not in a completely known repository either.
        let named = Set(hits.map { "\($0.repository.fullName)#\($0.number)".lowercased() }), known = Set(completeRepos.map { $0.lowercased() })
        async let askedFor = gather(wanted.filter { !named.contains($0.key) }.values.sorted().compactMap(Place.init).filter { !known.contains($0.repo.lowercased()) }) { o in
            let v = try await askFor(o)
            if let v { await report(.loaded(v)) }
            return v
        }
        let choice = singles
        let parts = try await gather(loadCompletely.union(singles.keys).sorted()) { repo in
            do {
                let part = if let numbers = choice[repo] { try await load(repo: repo, numbers, report) } else { try await load(repo: repo, report) }
                await report(.finished(repo))
                return part
            } catch {
                // Otherwise someone would wait for something that never comes.
                await report(.finished(repo))
                throw error
            }
        }

        var closed = Set<Pull.ID>()
        var pulls: [Pull] = []
        for (repo, part) in parts {
            switch part {
            case .success(let prs):
                for (number, v) in prs {
                    switch v {
                    case .success(let v?): pulls.append(v)
                    // Closed since the search.
                    case .success(nil): closed.insert("\(repo)#\(number)".lowercased())
                    case .failure(let e): missing.append("\(repo)#\(number)"); cause = cause ?? e
                    }
                }
            case .failure(let e): missing.append(repo); cause = cause ?? e
            }
        }
        for (o, r) in try await askedFor {
            switch r {
            case .success(let v?): pulls.append(v); onRequest.insert(v.id)
            case .success(nil): closed.insert(o.id.lowercased())
            case .failure: missing.append(o.id)
            }
        }
        // If nothing arrived at all, this is an error and not an empty list.
        if pulls.isEmpty, let cause { throw cause }
        let readOnlyRepos = Set(u.own.values.filter { ($0.openPrCounter ?? 0) > 0 }.map(\.fullName) + hits.map(\.repository.fullName) + pulls.map(\.repo))
            .filter(u.isReadOnly)
        return Overview(pulls: pulls, notLoaded: missing, leftOut: leftOut, onRequest: onRequest, readOnlyRepos: readOnlyRepos, completeRepos: completeRepos,
                     mergeableRepos: Set(u.own.keys.filter { u.canMerge($0) != false }), closed: closed)
    }

    /// Where a pull request is, from an id like "a/b#3". It can come from a notification, so only what looks like this gets into the address.
    private struct Place {
        let repo: String, number: Int
        var id: Pull.ID { "\(repo)#\(number)" }
        init?(_ id: Pull.ID) {
            guard let m = id.wholeMatch(of: /([A-Za-z0-9._\-]+)\/([A-Za-z0-9._\-]+)#([1-9][0-9]*)/), let n = Int(m.3),
                  ![".", ".."].contains(m.1), ![".", ".."].contains(m.2) else { return nil }
            repo = "\(m.1)/\(m.2)"; number = n
        }
    }

    /// `nil`: no longer open, or the repository no longer exists for the user. Gitea redirects a renamed one, and redirects are never followed here.
    private func askFor(_ o: Place) async throws -> Pull? {
        let p: PullRequest
        do { p = try await pull(o.repo, o.number) } catch FetchError.http(let code) where [301, 307, 308, 404].contains(code) { return nil }
        guard p.isOpen else { return nil }
        // Upper and lower case as in Gitea, not as in the notification.
        let repo = p.base.repo?.fullName ?? o.repo
        return try await assemble(repo, p, protection(repo, rules(repo), [p])[p.base.ref])
    }

    /// Only these pull requests. `nil` if one is closed by now.
    private func load(repo: String, _ numbers: [Int], _ report: @escaping ProgressReporter) async throws -> [(Int, Result<Pull?, any Error>)] {
        async let rules = freshRules(repo)
        let prs = try await gather(numbers) { n -> PullRequest in try await fetch("\(repo)/pulls/\(n)").0 }
        let present = try await classified(repo, prs.compactMap { try? $0.1.get() }, rules, single: true, report)
        let finished = Dictionary(present) { a, _ in a }
        return prs.map { n, r in (n, r.flatMap { finished[$0.number] ?? .failure(FetchError.incomplete) }) }
    }

    private func load(repo: String, _ report: @escaping ProgressReporter) async throws -> [(Int, Result<Pull?, any Error>)] {
        async let rules = freshRules(repo)
        let prs = try await openPulls(repo)
        return try await classified(repo, prs, rules, single: false, report)
    }

    private func openPulls(_ repo: String) async throws -> [PullRequest] {
        if let (pulls, targets) = await cache?.list(repo), try await unchanged(repo, pulls, targets) { return pulls }
        let prs = try await all("\(repo)/pulls", [.init(name: "state", value: "open")]) { (a: [PullRequest]?) in a }
        await cache?.store(repo, prs)
        return prs
    }
    /// Whether the target branches are where they were, and no conflict is in doubt.
    private func unchanged(_ repo: String, _ pulls: [PullRequest], _ targets: [String: String]) async throws -> Bool {
        for p in pulls where p.draft != true && p.mergeable == false { guard await conflicts.knows(repo, p) else { return false } }
        return try await gather(targets.keys.sorted()) { try await branch(repo, $0).commit?.id }
            .allSatisfy { name, r in if case .success(let id?) = r { id == targets[name] } else { false } }
    }

    /// `nil`: there are still cached ones.
    private func freshRules(_ repo: String) async throws -> Rules? { await ruleCache?.has(repo) == true ? nil : try await rules(repo) }

    /// Uses cached rules as long as no pull request looks ready. Otherwise only fresh ones count, and if they changed, it starts over.
    private func classified(_ repo: String, _ prs: [PullRequest], _ fresh: Rules?, single: Bool, _ report: @escaping ProgressReporter)
    async throws -> [(Int, Result<Pull?, any Error>)] {
        func classify(_ rules: [String: BranchProtection]) async throws -> [(Int, Result<Pull?, any Error>)] {
            try await gather(prs) { p in
                let p = try await rechecked(repo, p, fresh: single)
                guard p.isOpen else { return nil }
                let v = try await assemble(repo, p, rules[p.base.ref])
                await report(.loaded(v))
                return v
            }.map { ($0.number, $1) }
        }
        let targets = Set(prs.map(\.base.ref))
        var earlier: ([String: BranchProtection], [(Int, Result<Pull?, any Error>)])?
        if fresh == nil, let cached = await ruleCache?.rules(repo, targets) {
            let result = try await classify(cached)
            guard result.contains(where: { if case .success(let v?) = $0.1 { v.obstacle == nil } else { false } }) else { return result }
            earlier = (cached, result)
        }
        let current = if let fresh { fresh } else { try await rules(repo) }
        let rules = try await protection(repo, current, prs)
        await ruleCache?.store(repo, rules)
        if let (cached, result) = earlier, targets.allSatisfy({ cached[$0] == rules[$0] }) { return result }
        return try await classify(rules)
    }

    private func pull(_ repo: String, _ number: Int) async throws -> PullRequest {
        try await rechecked(repo, fetch("\(repo)/pulls/\(number)").0, fresh: true)
    }
    /// After a merge, all pull requests with the same target count as not mergeable until Gitea has checked them again. If nothing has happened on one
    /// for seven days, Gitea waits until someone requests it on its own (`services/pull/check.go`, 28.5.0). The result is there shortly after. `fresh`:
    /// `p` already comes from such a request.
    private func rechecked(_ repo: String, _ p: PullRequest, fresh: Bool = false) async throws -> PullRequest {
        func open(_ p: PullRequest) -> Bool { p.isOpen && p.draft != true && p.mergeable == false }
        guard open(p), await !conflicts.knows(repo, p) else { return p }
        var new = p
        do {
            if !fresh { new = try await fetch("\(repo)/pulls/\(p.number)").0 }
            if open(new) {
                try await Task.sleep(for: pause)
                new = try await fetch("\(repo)/pulls/\(p.number)").0
            }
            if open(new) { await conflicts.remember(repo, new) }
        } catch {
            // Then what is already there has to do.
            try Task.checkCancellation()
        }
        return new
    }

    private func assemble(_ repo: String, _ p: PullRequest, _ rule: BranchProtection?) async throws -> Pull {
        async let checks = checks(repo, p.head.sha)
        // Otherwise they are only loaded when the pull request is opened.
        async let files = rule?.knowsFiles == true ? files(repo, p.number) : nil
        async let reviews = reviews(repo, p.number, rule)
        return try await Pull(repo: repo, pr: p, checks: checks, files: files, protection: rule, reviews: reviews)
    }

    /// Not `strict`: Gitea counts pending reviews by others but does not show them (28.5.0).
    private func reviews(_ repo: String, _ number: Int, _ rule: BranchProtection?) async throws -> [Review] {
        guard let rule, rule.approvals > 0 else { return [] }
        return try await all("\(repo)/pulls/\(number)/reviews") { (a: [Review]?) in a }
    }

    private func checks(_ repo: String, _ sha: String) async throws -> [Check] {
        try await all("\(repo)/commits/\(sha)/status", strict: true) { (s: CombinedStatus) in s.statuses }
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

    /// `perBranch`: Gitea only shows the rules to those who administer the repository. Everyone else learns the most important part from the branch.
    private enum Rules { case all([BranchProtection]), perBranch, unreadable }
    private func rules(_ repo: String) async throws -> Rules {
        do {
            let (rules, _): ([BranchProtection]?, Int?) = try await fetch("\(repo)/branch_protections")
            return .all(rules ?? [])
        } catch {
            try Task.checkCancellation()
            // Only after a clear no. After an outage the protected files would be missing otherwise.
            if case FetchError.http(403) = error { return .perBranch }
            return .unreadable
        }
    }
    /// The rule for each branch that one of these pull requests targets. If one is missing, its rule could not be read.
    private func protection(_ repo: String, _ rules: Rules, _ prs: [PullRequest]) async throws -> [String: BranchProtection] {
        let targets = Set(prs.map(\.base.ref)).sorted()
        let result = try await gather(targets) { target -> BranchProtection? in
            switch rules {
            case .unreadable: return nil
            case .perBranch: return try await branch(repo, target).protection
            case .all(let all):
                var rule = all.rule(for: target)
                // There can be teams on the list, too. Only Gitea knows whether the user belongs to one.
                if rule.enableMergeWhitelist == true { rule.userCanMerge = try await branch(repo, target).userCanMerge }
                return rule
            }
        }
        return Dictionary(uniqueKeysWithValues: result.compactMap { target, r in (try? r.get()).flatMap { $0 }.map { (target, $0) } })
    }
    /// Only those of the repositories. For the ones of an organization the notifier would need another scope.
    func labels(_ repos: Set<String>) async -> Set<String> {
        struct Entry: Decodable, Identifiable { let id: Int, name: String }
        let found = try? await gather(repos.sorted()) { r in try await all("\(r)/labels", []) { (a: [Entry]?) in a } }
        return Set((found ?? []).flatMap { (try? $0.1.get()) ?? [] }.map(\.name))
    }

    private func branch(_ repo: String, _ name: String) async throws -> Branch { try await fetch("\(repo)/branches/\(name)").0 }

    public func files(_ v: Pull) async throws -> [ChangedFile] { try await files(v.repo, v.pr.number) }
    private func files(_ repo: String, _ number: Int) async throws -> [ChangedFile] {
        try await all("\(repo)/pulls/\(number)/files", strict: true) { (a: [ChangedFile]?) in a }
    }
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

/// All at the same time, in the order of the input. A failure lets the others continue, a cancellation does not.
private func gather<E: Sendable, A: Sendable>(_ inputs: [E], _ work: @escaping @Sendable (E) async throws -> A)
async throws -> [(E, Result<A, any Error>)] {
    let result = await withTaskGroup(of: (Int, Result<A, any Error>).self) { g in
        for (i, e) in inputs.enumerated() {
            g.addTask { do { return (i, .success(try await work(e))) } catch { return (i, .failure(error)) } }
        }
        var finished: [Int: Result<A, any Error>] = [:]
        for await (i, r) in g { finished[i] = r }
        return inputs.enumerated().map { ($1, finished[$0]!) }
    }
    try Task.checkCancellation()
    return result
}

private extension Array where Element: Identifiable {
    /// Every entry only once, the first one counts.
    func unique() -> Self { var known = Set<Element.ID>(); return filter { known.insert($0.id).inserted } }
}
