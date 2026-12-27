import Foundation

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

extension RepoLevels {
    /// Without a choice, what the app is for counts: merging. Where the user may not do that, only their own concerns them.
    func level(_ repo: String, canMerge: Bool?) -> RepoLevel { chosen(repo) ?? (canMerge == false ? .mine : .all) }
}

/// Loads what is open. Which requests are made and what an answer means is a rule as well: a mistake here makes a pull request look ready that is not.
extension Gitea {
    /// The answer and, if Gitea gives it, the number of entries across all pages.
    func fetch<T: Decodable & Sendable>(_ path: String, _ query: [URLQueryItem] = [], as: T.Type = T.self) async throws -> (T, total: Int?) {
        let (h, data) = try await raw(path, query)
        let value: T
        do { value = try giteaDecoder().decode(T.self, from: data) } catch is DecodingError { throw FetchError.unreadable }
        return (value, h.value(forHTTPHeaderField: "X-Total-Count").flatMap(Int.init))
    }

    /// All pages. The server decides how many entries fit on one, so its total counts. `strict`: rather fail than hide a gap.
    ///
    /// If the total drops while paging, an entry has slipped to a page that was already read and is missing. Then start over. If the list does not
    /// settle, it counts as not loaded.
    func all<S: Decodable & Sendable, T: Identifiable>(
        _ path: String, _ query: [URLQueryItem] = [], strict: Bool = false, _ unpack: (S) -> [T]?
    ) async throws -> [T] {
        for _ in 1...3 {
            if let list = try await onePass(path, query, strict: strict, unpack) { return list }
        }
        throw FetchError.incomplete
    }

    /// All pages once. `nil` if the list became shorter meanwhile.
    func onePass<S: Decodable & Sendable, T: Identifiable>(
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
    func search<T: RepoHit>(_ state: String, _ query: [URLQueryItem]) async throws -> [T] {
        try await all("issues/search", [.init(name: "type", value: "pulls"), .init(name: "state", value: state)] + query) { (a: [T]?) in a }
    }

    /// One search per owner, which includes their other repositories. One search per repository would mean far more requests, and the counter of open
    /// pull requests in the repository list is not reliable.
    func search<T: RepoHit>(_ state: String, in u: RepoContext, _ query: [URLQueryItem] = []) async throws -> [(String, Result<[T], any Error>)] {
        try await gather(u.owners) { b in
            // To Gitea, empty would mean: all.
            guard !b.isEmpty else { return [] }
            do { return try await search(state, query + [.init(name: "owner", value: b)]) } catch FetchError.http(400) where !u.isInvolved(with: b) { return [] }
        }
    }

    /// What concerns the user, no matter in which repository. Several filters in one request would all have to match at once. Whoever has reviewed no
    /// longer counts as requested, hence `reviewed` as well (Gitea 28.4.0). If one fails, everything fails: Otherwise the very pull request that waits
    /// for the user might be missing.
    func mine<T: RepoHit>(_ state: String, _ query: [URLQueryItem] = []) async throws -> [T] {
        try await withThrowingTaskGroup(of: [T].self) { g in
            for f in ["created", "assigned", "review_requested", "reviewed"] {
                g.addTask { try await search(state, query + [.init(name: f, value: "true")]) }
            }
            return try await g.reduce(into: []) { $0 += $1 }.unique()
        }
    }

    /// `age`: how old the remembered repository list may be, in seconds. 0 always asks.
    func context(_ s: RepoLevels, age: TimeInterval) async throws -> RepoContext {
        struct Answer: Decodable { let data: [RepoInfo]? }
        if age > 0, let r = await repos.recent(age) { return RepoContext(r, s) }
        // With zero or less, Gitea would return all repositories on the server.
        guard account > 0 else { throw SignInError.signInAgain }
        let r = try await all("search", [.init(name: "uid", value: "\(account)"), .init(name: "sort", value: "alpha")]) { (a: Answer) in a.data }
        await repos.remember(r)
        return RepoContext(r, s)
    }

    func load(_ s: RepoLevels, including: Set<Pull.ID>, asking: Set<Pull.ID>, report: @escaping ProgressReporter) async throws -> Overview {
        async let own = context(s, age: 0)
        async let concerning: [Hit] = mine("open")
        let (u, mine) = try await (own, concerning)
        let found: [(String, Result<[Hit], any Error>)] = try await search("open", in: u)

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
        func unknown(_ ids: some Sequence<Pull.ID>) -> [Place] {
            ids.sorted().compactMap(Place.init).filter { !named.contains($0.id.lowercased()) && !known.contains($0.repo.lowercased()) }
        }
        async let askedFor = gather(unknown(wanted.values)) { o in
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
        // Last, so that the list does not have to share its turns. If an answer is missing, the notification stays, and nobody has to know.
        let others = Dictionary(asking.map { ($0.lowercased(), $0) }) { a, _ in a }.filter { wanted[$0.key] == nil }
        for (o, r) in try await gather(unknown(others.values), isOpen) {
            switch r {
            case .success(let id?): leftOut.insert(id)
            case .success(nil): closed.insert(o.id.lowercased())
            case .failure: break
            }
        }
        // If nothing arrived at all, this is an error and not an empty list.
        if pulls.isEmpty, let cause { throw cause }
        let readOnlyRepos = Set(u.own.values.filter { ($0.openPrCounter ?? 0) > 0 }.map(\.fullName) + hits.map(\.repository.fullName) + pulls.map(\.repo) + leftOut.map(repoPart))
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
    /// Upper and lower case as in Gitea, not as in the notification.
    private func ifOpen(_ o: Place, _ fetched: () async throws -> PullRequest) async throws -> (repo: String, PullRequest)? {
        do {
            let p = try await fetched()
            return p.isOpen ? (p.base.repo?.fullName ?? o.repo, p) : nil
        } catch FetchError.http(let code) where [301, 307, 308, 404].contains(code) { return nil }
    }
    private func isOpen(_ o: Place) async throws -> Pull.ID? {
        try await ifOpen(o) { try await fetch("\(o.repo)/pulls/\(o.number)").0 }.map { "\($0.repo)#\(o.number)" }
    }
    private func askFor(_ o: Place) async throws -> Pull? {
        guard let (repo, p) = try await ifOpen(o, { try await pull(o.repo, o.number) }) else { return nil }
        return try await assemble(repo, p, protection(repo, rules(repo), [p])[p.base.ref])
    }

    /// Only these pull requests. `nil` if one is closed by now.
    func load(repo: String, _ numbers: [Int], _ report: @escaping ProgressReporter) async throws -> [(Int, Result<Pull?, any Error>)] {
        async let rules = rules(repo)
        let prs = try await gather(numbers) { n -> PullRequest in try await fetch("\(repo)/pulls/\(n)").0 }
        let present = try await classified(repo, prs.compactMap { try? $0.1.get() }, rules, single: true, report)
        // In the same order, without those that did not arrive.
        var next = present.map(\.1).makeIterator()
        return prs.map { n, r in (n, r.flatMap { _ in next.next()! }) }
    }

    func load(repo: String, _ report: @escaping ProgressReporter) async throws -> [(Int, Result<Pull?, any Error>)] {
        async let rules = rules(repo)
        let prs = try await openPulls(repo)
        return try await classified(repo, prs, rules, single: false, report)
    }

    func openPulls(_ repo: String) async throws -> [PullRequest] {
        try await all("\(repo)/pulls", [.init(name: "state", value: "open")]) { (a: [PullRequest]?) in a }
    }
    func classified(_ repo: String, _ prs: [PullRequest], _ rules: Rules, single: Bool, _ report: @escaping ProgressReporter)
    async throws -> [(Int, Result<Pull?, any Error>)] {
        let rules = try await protection(repo, rules, prs)
        return try await gather(prs) { p in
            let p = try await rechecked(repo, p, fresh: single)
            guard p.isOpen else { return nil }
            let v = try await assemble(repo, p, rules[p.base.ref])
            await report(.loaded(v))
            return v
        }.map { ($0.number, $1) }
    }

    func pull(_ repo: String, _ number: Int) async throws -> PullRequest {
        try await rechecked(repo, fetch("\(repo)/pulls/\(number)").0, fresh: true)
    }
    /// After a merge, all pull requests with the same target count as not mergeable until Gitea has checked them again. If nothing has happened on one
    /// for seven days, Gitea waits until someone requests it on its own (`services/pull/check.go`, 28.5.0). The result is there shortly after. `fresh`:
    /// `p` already comes from such a request.
    func rechecked(_ repo: String, _ p: PullRequest, fresh: Bool = false) async throws -> PullRequest {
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

    func assemble(_ repo: String, _ p: PullRequest, _ rule: BranchProtection?) async throws -> Pull {
        async let checks = checks(repo, p.head.sha)
        // Otherwise they are only loaded when the pull request is opened.
        async let files = rule?.knowsFiles == true ? files(repo, p.number) : nil
        async let reviews = reviews(repo, p.number, rule)
        return try await Pull(repo: repo, pr: p, checks: checks, files: files, protection: rule, reviews: reviews)
    }

    /// Not `strict`: Gitea counts pending reviews by others but does not show them (28.5.0).
    func reviews(_ repo: String, _ number: Int, _ rule: BranchProtection?) async throws -> [Review] {
        guard let rule, rule.approvals > 0 else { return [] }
        return try await all("\(repo)/pulls/\(number)/reviews") { (a: [Review]?) in a }
    }

    func checks(_ repo: String, _ sha: String) async throws -> [Check] {
        try await all("\(repo)/commits/\(sha)/status", strict: true) { (s: CombinedStatus) in s.statuses }
    }

    /// `perBranch`: Gitea only shows the rules to those who administer the repository. Everyone else learns the most important part from the branch.
    enum Rules { case all([BranchProtection]), perBranch, unreadable }
    func rules(_ repo: String) async throws -> Rules {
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
    func protection(_ repo: String, _ rules: Rules, _ prs: [PullRequest]) async throws -> [String: BranchProtection] {
        let targets = Set(prs.map(\.base.ref)).sorted()
        let result = try await gather(targets) { target -> BranchProtection? in
            switch rules {
            case .unreadable: return nil
            case .perBranch: return try await branch(repo, target).protection
            case .all(let all): return try await all.rule(for: target) { try await branch(repo, target) }
            }
        }
        return Dictionary(uniqueKeysWithValues: result.compactMap { target, r in (try? r.get()).flatMap { $0 }.map { (target, $0) } })
    }
    func branch(_ repo: String, _ name: String) async throws -> Branch { try await fetch("\(repo)/branches/\(name)").0 }

    func files(_ repo: String, _ number: Int) async throws -> [ChangedFile] {
        try await all("\(repo)/pulls/\(number)/files", strict: true) { (a: [ChangedFile]?) in a }
    }
}

extension [BranchProtection] {
    /// Asks for the branch only if there is a list of who may merge. There can be teams on it, too, and only Gitea knows whether the user belongs to one.
    func rule(for target: String, branch: () async throws -> Branch) async throws -> BranchProtection {
        var rule = rule(for: target)
        if rule.enableMergeWhitelist == true { rule.userCanMerge = try await branch().userCanMerge }
        return rule
    }
}

/// All at the same time, in the order of the input. A failure lets the others continue, a cancellation does not.
func gather<E: Sendable, A: Sendable>(_ inputs: [E], _ work: @escaping @Sendable (E) async throws -> A)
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

extension Array where Element: Identifiable {
    /// Every entry only once, the first one counts.
    func unique() -> Self { var known = Set<Element.ID>(); return filter { known.insert($0.id).inserted } }
}
