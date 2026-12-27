import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import LGTMCore

/// A fake server: answers every request from `response` and remembers what arrived.
class FakeServer: URLProtocol, @unchecked Sendable {
    typealias Answer = @Sendable (URLRequest) -> (Int, [String: String], Data)
    nonisolated(unsafe) static var answer: Answer = { _ in (500, [:], Data()) }
    nonisolated(unsafe) private static var list: [URLRequest] = []
    private static let lock = NSLock()
    static var requests: [URLRequest] { lock.withLock { list } }
    static func install(_ a: @escaping Answer) { lock.withLock { list = [] }; answer = a }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for r: URLRequest) -> URLRequest { r }
    override func stopLoading() {}
    override func startLoading() {
        Self.lock.withLock { Self.list.append(request) }
        let (code, header, data) = Self.answer(request)
        // Below zero: No answer comes, but this network error.
        if code < 0 {
            // The detour over Optional, because `init(rawValue:)` can only fail on Linux.
            let kind: URLError.Code? = URLError.Code(rawValue: code)
            client?.urlProtocol(self, didFailWithError: URLError(kind ?? .unknown))
            return
        }
        let h = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: header)!
        #if !os(Linux) // There the call crashes. `RedirectTests` checks real redirects on both systems.
        if code / 100 == 3, let target = header["Location"].flatMap(URL.init(string:)) {
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: h)
        }
        #endif
        client?.urlProtocol(self, didReceive: h, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// On Apple's systems `URLProtocol` gets the body only as a stream.
func bodyData(_ r: URLRequest) -> Data {
    if let d = r.httpBody { return d }
    guard let s = r.httpBodyStream else { return Data() }
    s.open(); defer { s.close() }
    var d = Data(), buffer = [UInt8](repeating: 0, count: 4096)
    while case let n = s.read(&buffer, maxLength: buffer.count), n > 0 { d.append(contentsOf: buffer[..<n]) }
    return d
}

/// Gitea's answer to the precheck if everything about the entry is right. `nil`: another request.
func precheckResponse(_ r: URLRequest) -> (Int, [String: String], Data)? {
    guard String(decoding: bodyData(r), as: UTF8.self).split(separator: "&").contains("code=-") else { return nil }
    return (400, [:], Data(#"{"error":"unauthorized_client","error_description":"client is not authorized"}"#.utf8))
}

var fakeNetwork: URLSessionConfiguration {
    let k = URLSessionConfiguration.ephemeral
    k.protocolClasses = [FakeServer.self]
    return k
}
private func gitea() -> Gitea {
    Gitea(base: URL(string: "https://git.test")!, token: "secret", account: 7, configuration: fakeNetwork)
}
func prJSON(_ n: Int, addition: String = "") -> String {
    """
    {"number":\(n),"title":"fix: t\(n)","body":null,"html_url":"https://git.test/\(n)","created_at":"2026-12-20T10:00:00+01:00",
     "updated_at":"2026-12-20T10:00:00+01:00","mergeable":true,"labels":null,"user":{"login":"a"},
     "head":{"sha":"s\(n)","ref":"b"},"base":{"ref":"main"}\(addition)}
    """
}

/// A small Gitea with several repositories. Pages like the real one and names the total in the header.
struct FakeGitea: Sendable {
    struct Repo: Sendable {
        var prs: [String] = [prJSON(1)]
        var checks = [#"{"id":1,"context":"ci","status":"success","description":null}"#]
        var files = [#"{"filename":"secret/x","status":"changed","additions":1,"deletions":0}"#]
        var rules = #"[{"rule_name":"main","enable_status_check":true,"status_check_contexts":["ci"],"protected_file_patterns":""}]"#
        var diff = "diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1 +1 @@\n-a\n+b\n"
        var commits = (1...3).map { #"{"sha":"c\#($0)","parents":[],"commit":{"message":"m\#($0)","author":{"name":"A","date":"2026-12-20T10:00:00Z"}}}"# }
        /// Whether the user may merge there. `nil`: The server does not say.
        var canMerge: Bool?
        /// Which filters of the search apply to which pull request.
        var concerning: [Int: Set<String>] = [:]
        /// If the path ends like this, this HTTP code comes back.
        var broken: [String: Int] = [:]
        /// Public, and the user is not involved.
        var foreign = false
        /// What `branches/<name>` answers. Whatever is missing here does not exist.
        var branches: [String: String] = [:]
        var reviews: [String] = []
        /// What the search for changes finds. Whatever is missing here did not change. "closed" is the state of those that are not in `prs` anymore.
        var changed: [String] = []
    }
    var repos: [String: Repo]
    /// The server returns at most this many entries per page, whatever the app wants.
    var page = 50
    var brokenFilters: Set<String> = []
    var brokenOwners: Set<String> = []
    /// The search also names title and text, but not checks.
    private func hits(_ pr: String, id: Int, repo: String) -> String {
        let p = try! JSONSerialization.jsonObject(with: Data(pr.utf8)) as! [String: Any]
        let t: [String: Any] = ["id": id, "number": p["number"]!, "title": p["title"]!, "body": p["body"]!, "repository": ["full_name": repo],
                                "state": p["state"] ?? "open"]
        return String(decoding: try! JSONSerialization.data(withJSONObject: t), as: UTF8.self)
    }
    private func number(_ pr: String) -> Int { Int(pr.firstMatch(of: /"number":(\d+)/)!.1)! }

    func answer(_ r: URLRequest) -> (Int, [String: String], Data) {
        let u = r.url!, query = URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ n: String) -> String? { query.first { $0.name == n }?.value }
        func sheet(_ all: [String], _ envelope: (String) -> String = { $0 }) -> (Int, [String: String], Data) {
            let size = min(page, Int(value("limit") ?? "30")!), from = (Int(value("page") ?? "1")! - 1) * size
            let part = "[" + all.dropFirst(from).prefix(size).joined(separator: ",") + "]"
            return (200, ["X-Total-Count": "\(all.count)"], Data(envelope(part).utf8))
        }
        let path = u.path().replacingOccurrences(of: "/api/v1/repos/", with: "")
        if path == "issues/search" {
            let changes = value("since") != nil
            guard value("type") == "pulls", value("state") == (changes ? "all" : "open") else { return (400, [:], Data()) }
            let filter = Set(query.filter { $0.value == "true" }.map(\.name))
            if brokenFilters.contains(where: filter.contains) { return (500, [:], Data()) }
            let owners = value("owner").flatMap { $0.isEmpty ? nil : $0.lowercased() + "/" }
            if let owners {
                if brokenOwners.contains(String(owners.dropLast())) { return (500, [:], Data()) }
                guard repos.keys.contains(where: { $0.lowercased().hasPrefix(owners) }) else { return (400, [:], Data()) }
            }
            return sheet(repos.sorted { $0.key < $1.key }.enumerated().flatMap { i, r -> [String] in
                let (name, repo) = r
                return (changes ? repo.changed : repo.prs).compactMap { p in
                    let n = number(p), id = (i + 1) * 1000 + n
                    guard filter.isSubset(of: repo.concerning[n] ?? []), owners.map(name.lowercased().hasPrefix) ?? true else { return nil }
                    return hits(p, id: id, repo: name)
                }
            })
        }
        if path == "search" {
            // Like the real one: Without a number above zero, all repositories of the server come back.
            let all = (value("uid").flatMap(Int.init) ?? 0) < 1
            return sheet(repos.sorted { $0.key < $1.key }.enumerated().filter { all || !$0.element.value.foreign }.map { i, r in
                let scopes = r.value.canMerge.map { #","permissions":{"admin":false,"push":\#($0),"pull":true}"# } ?? ""
                return #"{"id":\#(i + 1),"full_name":"\#(r.key)","open_pr_counter":\#(r.value.prs.count)\#(scopes)}"#
            }) { #"{"ok":true,"data":\#($0)}"# }
        }
        let parts = path.split(separator: "/", maxSplits: 2).map(String.init)
        guard parts.count == 3, let (name, repo) = repos.first(where: { $0.key.lowercased() == "\(parts[0])/\(parts[1])".lowercased() }) else { return (404, [:], Data()) }
        if let k = repo.broken.first(where: { parts[2].hasSuffix($0.key) }) { return (k.value, [:], Data()) }
        switch parts[2] {
        case "pulls": return sheet(repo.prs)
        case "branch_protections": return (200, [:], Data(repo.rules.utf8))
        case let p where p.hasSuffix("/status"):
            return sheet(repo.checks) { #"{"state":"success","statuses":\#(repo.checks.isEmpty ? "null" : $0)}"# }
        case let p where p.hasSuffix("/files"): return sheet(repo.files)
        case let p where p.hasSuffix("/reviews"): return sheet(repo.reviews)
        case let p where p.hasPrefix("branches/"):
            return repo.branches[String(p.dropFirst("branches/".count))].map { (200, [:], Data($0.utf8)) } ?? (404, [:], Data())
        case let p where p.wholeMatch(of: /pulls\/\d+/) != nil:
            guard let pr = repo.prs.first(where: { "pulls/\(number($0))" == p }) else { return (404, [:], Data()) }
            return (200, [:], Data(pr.replacingOccurrences(of: #""base":{"#, with: #""base":{"repo":{"full_name":"\#(name)"},"#).utf8))
        case "pulls/1.diff": return (200, ["Content-Type": "text/plain"], Data(repo.diff.utf8))
        case "pulls/1/commits": return sheet(repo.commits)
        default: return (404, [:], Data())
        }
    }
}
func install(_ repos: [String: FakeGitea.Repo], page: Int = 50) {
    let n = FakeGitea(repos: repos, page: page)
    FakeServer.install { n.answer($0) }
}
private func paths() -> [String] { FakeServer.requests.map { $0.url!.path() } }
/// At the end of the path or somewhere in the query.
private func applies(_ r: URLRequest, _ what: String) -> Bool { r.url!.path().hasSuffix(what) || r.url!.query()?.contains(what) == true }
private func calls(_ what: String) -> Int { FakeServer.requests.count { applies($0, what) } }

extension PullSource {
    /// Without a choice of one's own.
    func load() async throws -> Overview { try await load(RepoLevels(server: ""), including: []) }
    func load(_ s: RepoLevels, including: Set<Pull.ID>) async throws -> Overview { try await load(s, including: including) { _ in } }
}
private func levels(_ s: [String: RepoLevel]) -> RepoLevels {
    var a = RepoLevels(server: "")
    for (repo, level) in s { a.set(repo, level) }
    return a
}

/// Everything that uses `FakeServer` runs one after the other: There is only one for all of them.
@Suite(.serialized, .crypto) struct NetworkTests {}

extension NetworkTests { @Suite struct GiteaTests {
    @Test func loadsAllRepos() async throws {
        install(["a/b": .init(prs: (1...52).map { prJSON($0) }), "c/d": .init()])
        let e = try await gitea().load()
        #expect(e.pulls.count == 53)
        #expect(e.notLoaded.isEmpty)
        // The same number in two repositories means two pull requests.
        #expect(Set(e.pulls.map(\.id)).isSuperset(of: ["a/b#1", "a/b#52", "c/d#1"]))
        #expect(e.pulls.allSatisfy { $0.group == .waitingForYou })
        #expect(FakeServer.requests.allSatisfy { $0.httpMethod == "GET" && $0.value(forHTTPHeaderField: "Authorization") == "token secret" })
    }

    /// If a pull request closes while paging, the first one of the next page slips onto the one already read.
    @Test(arguments: [("/a/b/pulls", 52), ("owner=a", 51)])
    func noPullIsMissingWhenOneCloses(list: String, prs: Int) async throws {
        let previously = FakeGitea(repos: ["a/b": .init(prs: (1...prs).map { prJSON($0) }), "c/d": .init()])
        let later = FakeGitea(repos: ["a/b": .init(prs: (2...prs).map { prJSON($0) }), "c/d": .init()])
        FakeServer.install { r in
            // Pull request 1 is closed as soon as the first page of this list is out.
            let read = calls(list) - (applies(r, list) ? 1 : 0)
            return (read < 1 ? previously : later).answer(r)
        }
        let e = try await gitea().load()
        #expect(Set(e.pulls.map(\.id)) == Set((2...prs).map { "a/b#\($0)" } + ["c/d#1"]))
        #expect(e.notLoaded.isEmpty)
    }

    /// If the list never settles, the app says so instead of leaving something out.
    @Test(arguments: ["/a/b/pulls", "owner=a"])
    func restlessListCountsAsNotLoaded(list: String) async throws {
        let n = FakeGitea(repos: ["a/b": .init(prs: (1...60).map { prJSON($0) }), "c/d": .init()])
        FakeServer.install { r in
            var (code, header, data) = n.answer(r)
            if applies(r, list), r.url!.query()!.contains("page=2") { header["X-Total-Count"] = "59" }
            return (code, header, data)
        }
        let e = try await gitea().load()
        #expect(e.pulls.map(\.id) == ["c/d#1"])
        #expect(e.notLoaded == [list == "owner=a" ? "a" : "a/b"])
        #expect(calls(list) == 6)
    }

    @Test func hiddenOnesCostNothing() async throws {
        install(["a/b": .init(prs: (1...60).map { prJSON($0) }, canMerge: true), "c/d": .init(canMerge: true)])
        let e = try await gitea().load(levels(["a/b": .hidden]), including: [])
        #expect(e.pulls.map(\.id) == ["c/d#1"])
        // The owner is not asked at all, so the app does not know what is open there either.
        #expect(e.leftOut.isEmpty && !e.completeRepos.contains("a/b") && e.completeRepos.contains("c/d"))
        #expect(!paths().contains { $0.contains("/a/b") } && calls("owner=a") == 0)
    }

    /// On a public server these are thousands. A search without an owner and without a relation to the user returns all of them.
    @Test func whatDoesNotConcernMeCostsNothing() async throws {
        install(["a/b": .init(prs: (1...60).map { prJSON($0) }, foreign: true), "c/d": .init(canMerge: true), "c/foreign": .init(foreign: true)])
        let e = try await gitea().load()
        #expect(e.pulls.map(\.id) == ["c/d#1"])
        #expect(e.leftOut.isEmpty && e.readOnlyRepos.isEmpty && e.notLoaded.isEmpty && e.completeRepos == ["c/d"])
        #expect(!paths().contains { $0.contains("/a/b") || $0.contains("foreign") } && calls("owner=a") == 0)
        onlySpecificSearches()
        // Whoever wants to see everything here gets everything.
        let f = try await gitea().load(levels(["a/b": .all]), including: [])
        #expect(f.pulls.count == 61 && f.leftOut.isEmpty && f.completeRepos == ["a/b", "c/d"])
        onlySpecificSearches()
        #expect(f.mergeableRepos == ["c/d"])
        // If the chosen one no longer exists, that is not an error.
        let g = try await gitea().load(levels(["gone/x": .all]), including: [])
        #expect(g.pulls.map(\.id) == ["c/d#1"] && g.notLoaded.isEmpty)
    }
    private func onlySpecificSearches() {
        for r in FakeServer.requests where r.url!.path().hasSuffix("/issues/search") {
            #expect(r.url!.query()!.firstMatch(of: /owner=[^&]|=true/) != nil, "\(r.url!)")
        }
        for r in FakeServer.requests where r.url!.path().hasSuffix("/repos/search") { #expect(r.url!.query()!.contains("uid=7&")) }
    }

    /// Gitea would return "all repositories" for a number below one. Then rather nothing at all.
    @Test(arguments: [0, -1]) func noRequestWithoutAProperID(account: Int) async {
        install(["a/b": .init(foreign: true)])
        let g = Gitea(base: URL(string: "https://git.test")!, token: "secret", account: account, configuration: fakeNetwork)
        await #expect(throws: SignInError.signInAgain) { try await g.load() }
        #expect(!paths().contains { $0.hasSuffix("/repos/search") })
    }

    /// Asked to review in a repository the user is not involved in otherwise, also with the same owner.
    @Test func concernsMeInAForeignRepo() async throws {
        install(["a/b": .init(canMerge: true), "a/foreign": .init(prs: (1...3).map { prJSON($0) }, concerning: [2: ["review_requested"]], foreign: true),
                "x/y": .init(prs: (1...3).map { prJSON($0) }, concerning: [3: ["created"]], foreign: true)])
        let e = try await gitea().load()
        #expect(e.pulls.map(\.id).sorted() == ["a/b#1", "a/foreign#2", "x/y#3"])
        #expect(e.readOnlyRepos == ["a/foreign", "x/y"] && e.completeRepos == ["a/b"] && e.leftOut.isEmpty)
        // Hidden stays hidden.
        let f = try await gitea().load(levels(["x/y": .hidden]), including: [])
        #expect(!f.pulls.contains { $0.repo == "x/y" } && f.leftOut == ["x/y#3"])
    }

    /// One search per owner, and the repository list has more than one page.
    @Test func manyOwnersAndRepos() async throws {
        install(Dictionary(uniqueKeysWithValues: (1...60).map { ("b\($0 % 3)/r\($0)", FakeGitea.Repo(canMerge: true)) }))
        let e = try await gitea().load()
        #expect(e.pulls.count == 60 && e.notLoaded.isEmpty && e.completeRepos.count == 60)
        #expect(calls("owner=") == 3 && paths().filter { $0.hasSuffix("/repos/search") }.count == 2)
    }

    /// What concerns the user stays. Everything else of this owner counts as not loaded.
    @Test func oneOwnerFails() async throws {
        let n = FakeGitea(repos: ["a/b": .init(prs: [prJSON(1), prJSON(2)], canMerge: true, concerning: [2: ["assigned"]]), "c/d": .init(canMerge: true)], brokenOwners: ["a"])
        FakeServer.install { n.answer($0) }
        let e = try await gitea().load(RepoLevels(server: ""), including: ["a/b#1"])
        #expect(e.pulls.map(\.id).sorted() == ["a/b#1", "a/b#2", "c/d#1"] && e.onRequest == ["a/b#1"])
        #expect(e.notLoaded == ["a"] && e.completeRepos == ["c/d"])
        // If nothing else arrives, that is an error and not an empty list.
        let alone = FakeGitea(repos: ["a/b": .init(canMerge: true)], brokenOwners: ["a"])
        FakeServer.install { alone.answer($0) }
        await #expect(throws: FetchError.http(500)) { try await gitea().load() }
    }

    /// Opened, assigned, asked to review or already reviewed. Each only once, even if several apply.
    @Test func onlyWhatConcernsMe() async throws {
        let concerning: [Int: Set<String>] = [2: ["created"], 3: ["assigned"], 4: ["review_requested"], 5: ["reviewed"],
                                            6: ["created", "assigned", "review_requested"], 7: ["mentioned"]]
        install(["a/b": .init(prs: (1...8).map { prJSON($0) }, canMerge: true, concerning: concerning), "a/z": .init(canMerge: true)])
        let e = try await gitea().load(levels(["a/b": .mine]), including: [])
        #expect(e.pulls.map(\.id).sorted() == ["a/b#2", "a/b#3", "a/b#4", "a/b#5", "a/b#6", "a/z#1"])
        #expect(e.leftOut == ["a/b#1", "a/b#7", "a/b#8"] && e.onRequest.isEmpty)
        #expect(paths().filter { $0.hasSuffix("/a/b/branch_protections") }.count == 1)
        #expect(!paths().contains { $0.hasSuffix("/a/b/pulls") || $0.hasSuffix("/s1/status") && $0.contains("/a/b/") })
        #expect(e.pulls.allSatisfy { $0.group == .waitingForYou })
    }

    /// Otherwise exactly the pull request that waits for the user might be missing, and nobody would notice.
    @Test(arguments: ["created", "assigned", "review_requested", "reviewed"])
    func failedFilterIsNoticed(filter: String) async throws {
        let n = FakeGitea(repos: ["a/b": .init(canMerge: false), "c/d": .init(canMerge: true)], brokenFilters: [filter])
        FakeServer.install { n.answer($0) }
        await #expect(throws: FetchError.http(500)) { try await gitea().load() }
    }

    /// The right to merge only counts as long as nobody has chosen. If it is unknown, rather show too much than too little.
    @Test func mergeRightOnlyCountsWithoutAChoice() async throws {
        install(["a/b": .init(canMerge: false), "c/d": .init()])
        let e = try await gitea().load(levels(["a/b": .all]), including: [])
        #expect(e.pulls.count == 2 && e.readOnlyRepos.isEmpty)
        let f = try await gitea().load()
        #expect(f.pulls.map(\.id) == ["c/d#1"] && f.readOnlyRepos == ["a/b"])
    }

    /// A notification and the open pull request always work, even from a hidden repository.
    @Test func singlePullDespiteTheLevel() async throws {
        install(["a/b": .init(prs: (1...9).map { prJSON($0) }), "e/f": .init(prs: [prJSON(1), prJSON(2)], canMerge: false, concerning: [1: ["created"]]), "c/d": .init()])
        // Gitea does not distinguish upper and lower case in names. Whatever is no longer open is silently missing.
        let e = try await gitea().load(levels(["a/b": .hidden]), including: ["A/B#4", "a/b#77", "c/d#1", "e/f#1", "e/f#2"])
        #expect(e.pulls.map(\.id).sorted() == ["a/b#4", "c/d#1", "e/f#1", "e/f#2"])
        #expect(e.onRequest == ["a/b#4", "e/f#2"])
        #expect(e.notLoaded.isEmpty && e.closed == ["a/b#77"])
        #expect(Set(paths().map { $0.lowercased() }.filter { $0.contains("/a/b/pulls") }) == ["/api/v1/repos/a/b/pulls/4", "/api/v1/repos/a/b/pulls/77"])
    }

    /// The same if the search by owner already names it: Then it is clear what else is open there, and nobody asks twice.
    @Test func singlePullFromACompletelyKnownRepo() async throws {
        install(["a/b": .init(prs: (1...9).map { prJSON($0) }), "a/z": .init()])
        let e = try await gitea().load(levels(["a/b": .hidden]), including: ["A/B#4", "a/b#77"])
        #expect(e.pulls.map(\.id).sorted() == ["a/b#4", "a/z#1"] && e.onRequest == ["a/b#4"])
        #expect(e.leftOut.count == 8 && !e.leftOut.contains("a/b#4") && e.completeRepos == ["a/b", "a/z"] && e.closed.isEmpty)
        #expect(paths().filter { $0.lowercased().contains("/a/b/pulls") } == ["/api/v1/repos/a/b/pulls/4"])
    }

    /// Whoever taps a notification should also see the pull request if nothing else loads.
    @Test func wantedPullSurvivesTheOutage() async throws {
        let n = FakeGitea(repos: ["a/b": .init(), "x/y": .init(foreign: true)], brokenOwners: ["a"])
        FakeServer.install { n.answer($0) }
        let e = try await gitea().load(RepoLevels(server: ""), including: ["x/y#1"])
        #expect(e.pulls.map(\.id) == ["x/y#1"] && e.notLoaded == ["a"])
    }

    /// Gitea redirects a renamed repository. The app does not follow, and otherwise the notification would stay there forever.
    @Test(arguments: [301, 307, 308]) func renamedMeansGone(code: Int) async throws {
        install(["old/name": .init(broken: ["pulls/1": code], foreign: true), "c/d": .init()])
        let e = try await gitea().load(RepoLevels(server: ""), including: ["old/name#1"])
        #expect(e.closed == ["old/name#1"] && e.notLoaded.isEmpty)
    }

    /// No search names the open pull request and the one from a notification if the repository is foreign. Then the app asks for it on its own.
    @Test func singlePullFromAForeignRepo() async throws {
        let closed = prJSON(2, addition: #","state":"closed","merged":true"#)
        install(["Eva/Foreign": .init(prs: [prJSON(1), closed, prJSON(3)], broken: ["pulls/3": 502], foreign: true), "c/d": .init(canMerge: true)])
        let m = Transcript()
        let e = try await gitea().load(RepoLevels(server: ""), including: ["eva/foreign#1", "eva/foreign#2", "eva/foreign#3", "gone/x#5", "c/d#9"]) { await m.take($0) }
        // The name comes from Gitea, not from the notification.
        #expect(e.pulls.map(\.id).sorted() == ["Eva/Foreign#1", "c/d#1"] && e.onRequest == ["Eva/Foreign#1"] && e.readOnlyRepos == ["Eva/Foreign"])
        #expect(e.closed == ["eva/foreign#2", "gone/x#5"] && e.notLoaded == ["eva/foreign#3"])
        let short = await m.short
        #expect(short.contains("loaded Eva/Foreign#1") && short.first == "expected c/d#1")
        // c/d is complete, so there missing already means "no longer open".
        #expect(!paths().contains { $0.hasSuffix("/c/d/pulls/9") })
    }

    /// For a notification that just lies there, one question is enough, and none if a search has answered it already.
    @Test func onlyAskingWhetherItIsOpen() async throws {
        let closed = #","state":"closed","merged":true"#
        // For 3, Gitea would have to check once more whether it can be merged. That does not matter here.
        let foreign = [prJSON(1), prJSON(2, addition: closed), prJSON(3).replacing(#""mergeable":true"#, with: #""mergeable":false"#), prJSON(4)]
        install(["Eva/Foreign": .init(prs: foreign, broken: ["pulls/4": 502], foreign: true), "a/b": .init(prs: (1...3).map { prJSON($0) }),
                 "a/z": .init(prs: []), "c/d": .init(canMerge: true)])
        let asking: Set = ["eva/foreign#1", "eva/foreign#2", "eva/foreign#3", "eva/foreign#4", "gone/x#5", "A/B#2", "a/b#9", "c/d#1", "c/d#9", "a/../../user#1"]
        let m = Transcript()
        let e = try await gitea().load(levels(["a/b": .hidden]), including: [], asking: asking) { await m.take($0) }
        #expect(e.pulls.map(\.id) == ["c/d#1"] && e.onRequest.isEmpty)
        #expect(e.leftOut == ["Eva/Foreign#1", "Eva/Foreign#3", "a/b#1", "a/b#2", "a/b#3"])
        #expect(e.closed == ["eva/foreign#2", "gone/x#5"])
        // It stays, and next time the app asks again. "Not loaded" would worry someone about something they did not ask for.
        #expect(e.notLoaded.isEmpty && e.readOnlyRepos == ["Eva/Foreign"])
        let asked = paths().map { $0.lowercased() }.filter { !$0.hasSuffix("/search") && !$0.contains("/repos/c/d/") && !$0.contains("/repos/a/z/") }
        #expect(asked.sorted() == [1, 2, 3, 4].map { "/api/v1/repos/eva/foreign/pulls/\($0)" } + ["/api/v1/repos/gone/x/pulls/5"])
        // The list comes first.
        #expect(Set(paths().suffix(5).map { $0.lowercased() }) == Set(asked))
        #expect(await !m.short.contains { $0.contains("Foreign") })

        let from = Date(timeIntervalSince1970: 0)
        let delivered = asking.compactMap { id -> Delivered? in
            let p = id.split(separator: "#")
            return p[0].split(separator: "/").count == 2 ? Delivered(id: id, at: from, target: NotificationTarget(server: "git.test", repo: String(p[0]), number: Int(p[1])!, kind: .pull)) : nil
        }
        #expect(Set(e.obsolete(delivered, server: "git.test", loadStarted: from + 1)) == ["eva/foreign#2", "gone/x#5", "a/b#9", "c/d#9"])
    }

    /// Someone looks at it, so it has to be complete.
    @Test func lookingAtItCountsMoreThanAsking() async throws {
        install(["eva/foreign": .init(foreign: true), "c/d": .init(canMerge: true)])
        let e = try await gitea().load(RepoLevels(server: ""), including: ["eva/foreign#1"], asking: ["Eva/Foreign#1"]) { _ in }
        #expect(e.pulls.map(\.id).sorted() == ["c/d#1", "eva/foreign#1"] && e.onRequest == ["eva/foreign#1"] && e.leftOut.isEmpty)
        #expect(paths().count { $0.hasSuffix("/pulls/1") } == 1)
    }

    /// Otherwise a notification could put any path into the address.
    @Test(arguments: ["a/../../user#1", "a#1", "a/b/c#1", "a/b#0", "a/b#-1", "a/b#1/merge", "a/b?x#1", "../b#1", "a/b", ""])
    func malformedIDIsNeverAskedFor(_ id: String) async throws {
        install(["c/d": .init(canMerge: true)])
        #expect(try await gitea().load(RepoLevels(server: ""), including: [id]).pulls.map(\.id) == ["c/d#1"])
        #expect(paths().allSatisfy { $0.hasSuffix("/search") || $0.contains("/repos/c/d/") })
    }

    /// It can be merged between the search and loading it. If loading it fails, it is listed under "Not loaded".
    @Test func singlePullIsClosedByNow() async throws {
        let open = FakeGitea(repos: ["a/b": .init(concerning: [1: ["created"]]), "c/d": .init()])
        for (code, content) in [(200, prJSON(1, addition: #","state":"closed","merged":true"#)), (500, "")] {
            FakeServer.install { r in r.url!.path().hasSuffix("/a/b/pulls/1") ? (code, [:], Data(content.utf8)) : open.answer(r) }
            let e = try await gitea().load(levels(["a/b": .mine]), including: [])
            #expect(e.pulls.map(\.id) == ["c/d#1"] && e.leftOut.isEmpty)
            #expect(e.notLoaded == (code == 200 ? [] : ["a/b#1"]))
        }
    }

    @Test func redCheckOnPageTwo() async throws {
        let green = (1...50).map { #"{"id":\#($0),"context":"c\#($0)","status":"success","description":null}"# }
        let all = green + [#"{"id":51,"context":"last","status":"failure","description":null}"#]
        install(["a/b": .init(checks: all, rules: "[]")])
        #expect(try await gitea().load().pulls.first?.group == .needsWork)
        // Even if the server sends smaller pages than requested.
        install(["a/b": .init(checks: all, rules: "[]")], page: 20)
        #expect(try await gitea().load().pulls.first?.standing == .checkFailed("last"))
    }

    /// Two workflow files with the same `name:` and the same job report under the same name.
    @Test(arguments: [("failure", "success"), ("success", "failure")])
    func checksWithTheSameNameBothStay(first: String, second: String) async throws {
        install(["a/b": .init(checks: [(8, first), (7, second)].map {
            #"{"id":\#($0.0),"context":"same / build (pull_request)","status":"\#($0.1)","description":null,"target_url":"/a/b/actions/runs/\#($0.0)/jobs/1"}"#
        }, rules: "[]")])
        let e = try await gitea().load()
        #expect(e.notLoaded.isEmpty)
        let v = try #require(e.pulls.first)
        #expect(Set(v.checks.map(\.id)) == [7, 8])
        #expect(v.redChecks.count == 1)
        #expect(v.group == .needsWork)
        #expect(v.redChecks.first?.targetUrl == "/a/b/actions/runs/\(first == "failure" ? 8 : 7)/jobs/1")
    }

    /// Gitea sorts by `id`, newest first. If a check from page two reports anew while paging, it slips onto the one already read. Then it is missing, and
    /// another one comes twice instead.
    @Test func newReportWhilePagingIsNoticed() async throws {
        func check(_ id: Int, _ name: Int, _ status: String = "success") -> String {
            #"{"id":\#(id),"context":"c\#(name)","status":"\#(status)","description":null}"#
        }
        let previously = (1...51).reversed().map { check($0, $0) }
        let later = [check(52, 1, "failure")] + previously.dropLast()
        let old = FakeGitea(repos: ["a/b": .init(checks: previously), "c/d": .init()])
        let new = FakeGitea(repos: ["a/b": .init(checks: later), "c/d": .init()])
        FakeServer.install { r in (r.url!.query()?.contains("page=2") == true ? new : old).answer(r) }
        let e = try await gitea().load()
        #expect(e.pulls.map(\.id) == ["c/d#1"])
        #expect(e.notLoaded == ["a/b#1"])
    }

    /// If Gitea names more checks than it returns, the red one may be missing.
    @Test func incompleteChecksAreNotGreen() async throws {
        FakeServer.install { r in
            var (code, header, data) = FakeGitea(repos: ["a/b": .init(), "c/d": .init()]).answer(r)
            if r.url!.path().hasSuffix("a/b/commits/s1/status") { header["X-Total-Count"] = "2" }
            return (code, header, data)
        }
        let e = try await gitea().load()
        #expect(e.pulls.map(\.id) == ["c/d#1"])
        #expect(e.notLoaded == ["a/b#1"])
    }

    @Test func changesAndCommitsOnlyOnRequest() async throws {
        install(["a/b": .init()], page: 2)
        let v = try #require(try await gitea().load().pulls.first)
        #expect(!paths().contains { $0.hasSuffix(".diff") || $0.hasSuffix("/pulls/1/commits") })
        #expect(try await gitea().changes(v).map(\.path) == ["x"])
        #expect(try await gitea().commits(v).map(\.title) == ["m1", "m2", "m3"])
        #expect(FakeServer.requests.allSatisfy { $0.httpMethod == "GET" })
        install(["a/b": .init(broken: [".diff": 500])])
        await #expect(throws: FetchError.http(500)) { try await gitea().changes(v) }
    }

    @Test func oneRepoFails() async throws {
        install(["a/b": .init(broken: ["pulls": 500]), "c/d": .init(), "e/f": .init(prs: [prJSON(1), prJSON(2)], broken: ["s2/status": 500])])
        let e = try await gitea().load()
        #expect(Set(e.pulls.map(\.id)) == ["c/d#1", "e/f#1"])
        #expect(e.notLoaded == ["a/b", "e/f#2"])
    }

    /// Then the old state stays in the app instead of claiming "No open pull requests".
    @Test func everythingFails() async throws {
        install(["a/b": .init(broken: ["pulls": 502])])
        await #expect(throws: FetchError.http(502)) { try await gitea().load() }
        install([:])
        #expect(try await gitea().load().pulls.isEmpty)
    }

    /// Canceled loading is not an outage of single repositories.
    @Test func cancelingNeverReturnsHalfAnOverview() async throws {
        let n = FakeGitea(repos: ["a/b": .init(), "c/d": .init()])
        let load = Task {
            try await Task.sleep(for: .milliseconds(50))  // set up the fake first
            return try await gitea().load()
        }
        FakeServer.install { r in
            if r.url!.path().hasSuffix("/status") { load.cancel() }
            return n.answer(r)
        }
        await #expect(throws: CancellationError.self) { try await load.value }
        #expect(paths().contains { $0.hasSuffix("/status") })
    }

    @Test func unreadableProtectionIsNeverReady() async throws {
        let auto = prJSON(1, addition: #","labels":[{"name":"automerge"}]"#).replacingOccurrences(of: #""labels":null,"#, with: "")
        for code in [403, 404, 500] {
            install(["a/b": .init(prs: [auto], broken: ["branch_protections": code]), "c/d": .init(broken: ["branch_protections": code])])
            let e = try await gitea().load()
            #expect(e.pulls.count == 2 && e.notLoaded.isEmpty)
            #expect(e.pulls.allSatisfy { $0.group == .waitingForChecks && $0.standing == .requiredUnknown })
        }
    }

    @Test func protectionAppliesPerRepoAndBranch() async throws {
        let rules = #"[{"rule_name":"main","enable_status_check":false},{"rule_name":"*","enable_status_check":true,"status_check_contexts":["missing"]}]"#
        let dev = prJSON(2, addition: "").replacingOccurrences(of: #""base":{"ref":"main"}"#, with: #""base":{"ref":"dev"}"#)
        install(["a/b": .init(prs: [prJSON(1), dev], rules: rules), "c/d": .init(rules: "[]")])
        let v = try await gitea().load().pulls
        #expect(v.filter { $0.group == .waitingForYou }.map(\.id).sorted() == ["a/b#1", "c/d#1"])
        #expect(v.first { $0.id == "a/b#2" }?.standing == .checkMissing("missing"))
    }

    @Test func filesOnlyIfTheRuleNeedsThem() async throws {
        let protected = #"[{"rule_name":"main","protected_file_patterns":"secret/**"}]"#
        install(["a/b": .init(rules: protected), "c/d": .init()])
        let v = try await gitea().load().pulls
        #expect(v.filter(\.changesProtected).map(\.id) == ["a/b#1"])
        #expect(paths().filter { $0.hasSuffix("/files") } == ["/api/v1/repos/a/b/pulls/1/files"])
        let others = try #require(v.first { $0.id == "c/d#1" })
        #expect(others.files == nil)
        #expect(try await gitea().files(others).map(\.filename) == ["secret/x"])
        #expect(paths().last == "/api/v1/repos/c/d/pulls/1/files")
    }

    @Test func atMostFourAtOnce() async throws {
        let s = Gate(4), counter = Counter()
        await withTaskGroup(of: Void.self) { g in
            for _ in 0..<40 {
                g.addTask {
                    try? await s.pass { await counter.clean(); try await Task.sleep(for: .milliseconds(2)); await counter.leave() }
                }
            }
        }
        #expect(await counter.highWater == 4)
        // An error frees the place again.
        for _ in 0..<5 { await #expect(throws: FetchError.noResponse) { try await s.pass { throw FetchError.noResponse } } }
    }

    @Test func followsNoRedirect() async throws {
        FakeServer.install { r in
            r.url!.host() == "git.test" ? (302, ["Location": "https://evil.test/"], Data()) : (200, [:], Data("[]".utf8))
        }
        await #expect(throws: FetchError.http(302)) { try await gitea().load() }
        #expect(FakeServer.requests.allSatisfy { $0.url?.host() == "git.test" })
    }

    @Test func rejectedTokenAndHugeAnswer() async throws {
        FakeServer.install { _ in (401, [:], Data()) }
        await #expect(throws: FetchError.http(401)) { try await gitea().load() }
        FakeServer.install { _ in (200, [:], Data(count: HTTPClient.sizeLimit + 1)) }
        await #expect(throws: FetchError.tooLarge) { try await gitea().load() }
    }

    /// A token without read access to issues only fails at the search. The message has to say so.
    @Test func messageTellsRefusedFromMissingScope() async throws {
        FakeServer.install { _ in (403, [:], Data()) }
        await #expect(throws: FetchError.http(403)) { try await gitea().load() }
        #expect(FetchError.http(401) != FetchError.http(403))
    }
} }

private actor Counter {
    private var now = 0
    private(set) var highWater = 0
    func clean() { now += 1; highWater = max(highWater, now) }
    func leave() { now -= 1 }
}
