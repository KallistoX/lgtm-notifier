import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import LGTMCore

private let now = try! Date("2026-12-23T12:00:00Z", strategy: .iso8601)
private let day = 86400.0
private func before(_ days: Double) -> Date { now.addingTimeInterval(-days * day) }

/// A closed pull request in Gitea. `changed` is later than `merged` if someone commented afterwards.
struct Closed: Sendable {
    var repo = "a/b", number: Int, merged: Date?, modified: Date?
    /// Which filters of the search apply.
    var concerning: Set<String> = []
    init(_ number: Int, _ merged: Date?, repo: String = "a/b", modified: Date? = nil) {
        self.number = number; self.merged = merged; self.repo = repo; self.modified = modified ?? merged
    }
    var json: String {
        let m = merged.map { #"{"merged":true,"merged_at":"\#($0.ISO8601Format())"}"# } ?? #"{"merged":false,"merged_at":null}"#
        return #"{"id":\#(abs("\(repo)\(number)".hashValue)),"number":\#(number),"title":"fix(x): t\#(number)","body":"","repository":{"full_name":"\#(repo)"},"pull_request":\#(m)}"#
    }
}

/// Gitea's search: filters by the last change, sorts by number and never by merge time. `foreign`: repositories the user is not involved in.
func serveClosed(_ prs: [Closed], brokenFrom: Int = .max, page: Int = 50, canMerge: [String: Bool] = [:], foreign: Set<String> = [], brokenOwners: Set<String> = []) {
    FakeServer.install { r in
        if r.url!.path() == "/api/v1/repos/search" {
            return repoList(Set(prs.map(\.repo) + ["a/b"]).subtracting(foreign).sorted().map { ($0, canMerge[$0] ?? true) })
        }
        guard r.url!.path() == "/api/v1/repos/issues/search" else { return (404, [:], Data()) }
        let query = URLComponents(url: r.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ n: String) -> String? { query.first { $0.name == n }?.value }
        guard value("type") == "pulls", value("state") == "closed" else { return (400, [:], Data()) }
        let owners = value("owner")
        guard owners == nil ? brokenFrom > 0 : searches() < brokenFrom, !brokenOwners.contains(owners ?? "") else { return (502, [:], Data()) }
        func time(_ n: String) -> Date? { value(n).flatMap { try? Date($0, strategy: .iso8601) } }
        let from = time("since") ?? .distantPast, until = time("before") ?? .distantFuture
        let filter = Set(query.filter { $0.value == "true" }.map(\.name))
        let matches = prs.filter { p in filter.isSubset(of: p.concerning) && (owners.map { p.repo.hasPrefix($0 + "/") } ?? true) }.filter { ($0.modified ?? now) >= from && ($0.modified ?? now) <= until }.sorted { $0.number > $1.number }
        let sheet = matches.dropFirst((Int(value("page")!)! - 1) * page).prefix(page)
        return (200, ["X-Total-Count": "\(matches.count)"], Data("[\(sheet.map(\.json).joined(separator: ","))]".utf8))
    }
}
private func gitea() -> Gitea { Gitea(base: URL(string: "https://git.test")!, token: "secret", account: 7, configuration: fakeNetwork) }
func repoList(_ repos: [(String, Bool)]) -> (Int, [String: String], Data) {
    let lines = repos.enumerated().map { #"{"id":\#($0 + 1),"full_name":"\#($1.0)","open_pr_counter":1,"permissions":{"admin":false,"push":\#($1.1),"pull":true}}"# }
    return (200, ["X-Total-Count": "\(repos.count)"], Data(#"{"ok":true,"data":[\#(lines.joined(separator: ","))]}"#.utf8))
}
/// The searches by owner. The repository list and the four about the user do not count.
func ownerSearches() -> [URLRequest] { FakeServer.requests.filter { $0.url!.path().hasSuffix("/issues/search") && $0.url!.query()!.contains("owner=") } }
func searches() -> Int { ownerSearches().count }
private func paths() -> [String] { FakeServer.requests.map { $0.url!.path() } }
private let everything = RepoLevels(server: "git.test")
private func without(_ repo: String) -> RepoLevels { var a = everything; a.set(repo, .hidden); return a }

extension NetworkTests { @Suite struct MergeHistoryTests {
    private func load(_ a: RepoLevels = everything) async throws -> MergeHistory {
        var r = MergeHistory(start: now)
        try await gitea().loadMore(&r, a)
        return r
    }

    @Test func onlyMergedOnesByMergeTime() async throws {
        serveClosed([Closed(1, before(0.1)), Closed(9, before(0.5)), Closed(7, nil), Closed(3, before(0.2), repo: "c/d")])
        let r = try await load()
        #expect(r.list.map(\.id) == ["a/b#1", "c/d#3", "a/b#9"])
        #expect(r.list.first?.title == "t1" && r.list.first?.repoName == "b")
        #expect(FakeServer.requests.allSatisfy { $0.httpMethod == "GET" && $0.url?.host() == "git.test" })
    }

    /// The same level as in the list. The app loads the repository list only once.
    @Test func levelAlsoAppliesToMergedOnes() async throws {
        var mineToo = Closed(2, before(0.3), repo: "x/foreign")
        mineToo.concerning = ["reviewed"]
        let prs = [Closed(1, before(0.1)), mineToo, Closed(3, before(0.2), repo: "x/foreign"), Closed(4, before(40), repo: "x/foreign")]
        serveClosed(prs, canMerge: ["a/b": true, "x/foreign": false])
        var r = MergeHistory(start: now)
        try await gitea().loadMore(&r, everything)
        #expect(r.finished && everything.visible(r.list).map(\.id) == ["a/b#1", "x/foreign#2"])
        #expect(paths().filter { $0.hasSuffix("/repos/search") }.count == 1 && !ownerSearches().contains { $0.url!.query()!.contains("owner=x") })
        serveClosed(prs, canMerge: ["a/b": true, "x/foreign": false])
        var a = everything
        a.set("x/foreign", .all)
        #expect(a.visible(try await load(a).list).count == 4)
        a.set("a/b", .mine)
        #expect(a.visible(try await load(a).list).map(\.number) == [3, 2, 4])
        // Someone who is not even involved there sees the same. And the app never searches everything.
        serveClosed(prs, foreign: ["x/foreign"])
        let l = try await load().list
        #expect(everything.visible(l).map(\.id) == ["a/b#1", "x/foreign#2"] && everything.hiddenCount(l) == 0)
        #expect(FakeServer.requests.allSatisfy { !$0.url!.path().hasSuffix("/issues/search") || $0.url!.query()!.firstMatch(of: /owner=[^&]|=true/) != nil })
    }

    /// Otherwise a large organization would add up to hundreds of "hidden" pull requests that nobody has hidden.
    @Test func foreignReposOfTheSameOwnerDoNotCount() async throws {
        serveClosed([Closed(1, before(0.1)), Closed(2, before(0.2), repo: "a/foreign"), Closed(3, before(0.3), repo: "a/c")], foreign: ["a/foreign"])
        let a = without("a/c"), l = try await load(a).list
        #expect(a.visible(l).map(\.id) == ["a/b#1"] && l.count == 3 && a.hiddenCount(l) == 1)
    }

    /// A new repository should not be missing just because the list of open pull requests has not loaded for a while.
    @Test(arguments: [(30.0, 0), (120, 1)]) func oldRepoListIsLoadedAgain(age: Double, requests: Int) async throws {
        serveClosed([Closed(1, before(0.1))])
        let known = RepoList()
        await known.remember([], at: .now - age)
        var r = MergeHistory(start: now)
        try await Gitea(base: URL(string: "https://git.test")!, token: "secret", account: 7, configuration: fakeNetwork, repos: known).loadMore(&r, everything)
        #expect(paths().count { $0.hasSuffix("/repos/search") } == requests && r.list.count == requests)
    }

    /// The period counts as loaded afterwards. If an owner were missing in it, their merges would be missing forever.
    @Test func oneOwnerFails() async throws {
        let prs = [Closed(1, before(0.1)), Closed(2, before(0.2), repo: "c/d")]
        serveClosed(prs, brokenOwners: ["c"])
        var r = MergeHistory(start: now)
        await #expect(throws: FetchError.http(502)) { try await gitea().loadMore(&r, everything) }
        #expect(r.list.isEmpty && !r.finished)
        serveClosed(prs)
        try await gitea().loadMore(&r, everything)
        #expect(r.list.map(\.number) == [1, 2])
    }

    /// A comment from today does not make an old merge new. It only shows up once its period is complete.
    @Test func lateCommentChangesNothing() async throws {
        let many = (1...25).map { Closed($0, before(0.5 + Double($0) / 100)) }
        serveClosed(many + [Closed(99, before(2.5), modified: before(0.1)), Closed(50, before(1.5))])
        var r = try await load()
        #expect(r.list.count == 25 && !r.list.contains { $0.number == 99 })
        try await gitea().loadMore(&r, everything)
        #expect(r.list.suffix(2).map(\.number) == [50, 99])
        #expect(Set(r.list.map(\.id)).count == r.list.count)
    }

    /// Someone who merges little gets a whole year with few requests. It does not go further.
    @Test func fewReachBackAYear() async throws {
        serveClosed([Closed(3, before(3)), Closed(2, before(200)), Closed(1, before(364.5)), Closed(0, before(366))])
        let r = try await load()
        #expect(r.list.map(\.number) == [3, 2, 1])
        #expect(r.finished)
        #expect(searches() == 6)
        // No period twice: Each begins where the previous one ended.
        let questions = ownerSearches().map { URLComponents(url: $0.url!, resolvingAgainstBaseURL: false)!.queryItems! }
        let since = questions.map { q in q.first { $0.name == "since" }?.value }, until = questions.map { q in q.first { $0.name == "before" }?.value }
        #expect(until == [nil] + since.dropLast())
    }

    /// Someone who merges a lot gets about a day per tap instead of ever larger pieces.
    @Test func manyArriveInSmallPieces() async throws {
        serveClosed((0..<600).map { Closed(1000 - $0, before(Double($0) / 60)) })
        var r = try await load()
        #expect(r.list.count == 61 && !r.finished)
        #expect(searches() == 2)
        try await gitea().loadMore(&r, everything)
        #expect(r.list.count == 121)
        #expect(r.list.map(\.number) == r.list.map(\.number).sorted(by: >))
    }

    /// A hidden, very active repository does not drag in its whole year.
    @Test func hiddenOnesDoNotLoadForever() async throws {
        serveClosed((0..<4000).map { Closed(5000 - $0, before(Double($0) / 60)) } + [Closed(1, before(9), repo: "a/c")])
        let r = try await load(without("a/b"))
        #expect(without("a/b").visible(r.list).isEmpty && !r.finished)
        #expect((200..<300).contains(r.list.count))
        // From another owner it costs nothing at all.
        serveClosed((0..<4000).map { Closed(5000 - $0, before(Double($0) / 60)) } + [Closed(1, before(9), repo: "c/d")])
        #expect(try await load(without("a/b")).list.map(\.id) == ["c/d#1"])
        // If there are few, the app keeps searching until there is enough to see.
        serveClosed([Closed(1, before(0.1))] + (0..<30).map { Closed(100 - $0, before(2 + Double($0) / 100), repo: "c/d") })
        #expect(without("a/b").visible(try await load(without("a/b")).list).count == 30)
    }

    /// If Gitea fails halfway, what is there stays, and the next attempt goes on from there.
    @Test func outageHalfway() async throws {
        let prs = [Closed(3, before(0.5)), Closed(2, before(2)), Closed(1, before(30))]
        serveClosed(prs, brokenFrom: 3)
        var r = MergeHistory(start: now)
        await #expect(throws: FetchError.http(502)) { try await gitea().loadMore(&r, everything) }
        #expect(r.list.map(\.number) == [3, 2] && !r.finished)
        serveClosed(prs)
        try await gitea().loadMore(&r, everything)
        #expect(r.list.map(\.number) == [3, 2, 1] && r.finished)
    }

    /// If Gitea changes its answer, that does not mean "nothing merged".
    @Test(arguments: [#""pull_request":{}"#, #""pull_request":null"#, #""x":1"#, #""pull_request":{"merged":true,"merged_at":null}"#])
    func missingFieldIsAnError(part: String) async throws {
        FakeServer.install { r in r.url!.path() == "/api/v1/repos/search" ? repoList([("a/b", true)]) : (200, ["X-Total-Count": "1"], Data(#"[{"id":1,"number":1,"title":"t","body":"","repository":{"full_name":"a/b"},\#(part)}]"#.utf8)) }
        await #expect(throws: FetchError.unreadable) { _ = try await load() }
    }

    @Test func emptyServer() async throws {
        serveClosed([])
        let r = try await load()
        #expect(r.list.isEmpty && r.finished)
    }

    // MARK: A single pull request

    /// The branch has the same name again and points elsewhere: `head.sha` then shows foreign commits.
    private func single(commits: String = #"[{"sha":"real","parents":[],"commit":{"message":"m","author":{"name":"A","date":"2026-12-20T10:00:00Z"}}}]"#,
                         check: String = "success", addition: String = #""mergeable":true,"merged_by":{"login":"mara"}"#, broken: String? = nil) async throws -> Pull {
        FakeServer.install { r in
            let p = r.url!.path()
            if let broken, p.hasSuffix(broken) { return (500, [:], Data()) }
            func status(_ s: String) -> (Int, [String: String], Data) { (200, ["X-Total-Count": "1"], Data(#"{"statuses":[{"id":1,"context":"ci","status":"\#(s)","description":null}]}"#.utf8)) }
            switch p {
            case "/api/v1/repos/search": return repoList([("a/b", true)])
            case "/api/v1/repos/issues/search": return (200, ["X-Total-Count": "1"], Data("[\(Closed(1, before(0.1)).json)]".utf8))
            case "/api/v1/repos/a/b/pulls/1":
                return (200, [:], Data(#"{"number":1,"title":"fix: t","body":null,"html_url":"https://git.test/1","created_at":"2026-12-20T10:00:00Z","updated_at":"2026-12-20T10:00:00Z","state":"closed","merged":true,"merged_at":"2026-12-23T09:00:00Z","user":{"login":"a"},"head":{"sha":"foreign","ref":"b"},"base":{"ref":"main"},\#(addition)}"#.utf8))
            case "/api/v1/repos/a/b/pulls/1/commits": return (200, ["X-Total-Count": "3"], Data(commits.utf8))
            case "/api/v1/repos/a/b/commits/real/status": return status(check)
            case "/api/v1/repos/a/b/commits/foreign/status": return status("failure")
            default: return (404, [:], Data())
            }
        }
        let g = try #require(try await load().list.first)
        return try await gitea().mergedPull(g)
    }

    @Test func checksBelongToTheMergedCommit() async throws {
        let v = try await single()
        #expect(v.checks.map(\.status) == ["success"] && v.light.color == .green)
        #expect(!paths().contains { $0.contains("foreign") || $0.hasSuffix("branch_protections") })
        #expect(v.id == "a/b#1" && v.pr.mergedBy?.login == "mara" && v.pr.mergedAt == before(0.125))
        #expect(v.obstacle == .merged)
        #expect(FakeServer.requests.allSatisfy { $0.httpMethod == "GET" })
    }

    @Test func unknownOnesNeverTurnGreen() async throws {
        #expect(try await single(check: "lately").light.color == .orange)
        // No commit of its own: There is nothing that checks could belong to.
        for isBlank in ["[]", "null"] {
            let v = try await single(commits: isBlank)
            #expect(v.checksUnknown && v.light.color == .orange)
        }
        await #expect(throws: FetchError.http(500)) { _ = try await single(broken: "real/status") }
        await #expect(throws: FetchError.http(500)) { _ = try await single(broken: "pulls/1/commits") }
    }

    /// After the merge `mergeable` says nothing anymore, and nobody waits for a check.
    @Test func mergedOneHasNoConflictAndDoesNotWait() async throws {
        let v = try await single(check: "pending", addition: #""mergeable":false,"draft":true,"merged_by":null"#)
        #expect(!v.conflict && v.pr.mergedBy == nil)
        #expect(v.light == TrafficLight(color: .orange, standing: .checkRunning("ci")))
        #expect(!v.stillWaiting(now))
        #expect(try await single(check: "failure", addition: #""mergeable":false"#).light.standing == .checkFailed("ci"))
    }
} }

@Suite struct MergeHistoryOfflineTests {
    @Test func byDay() throws {
        let berlin = TimeZone(identifier: "Europe/Berlin")!
        // 23:30 UTC is already the next day in Berlin.
        let times = ["2026-12-23T08:00:00Z", "2026-12-22T23:30:00Z", "2026-12-22T22:30:00Z"]
        let g = try times.enumerated().map { MergedPull(repo: "a/b", number: $0, title: "t", text: "", mergedAt: try Date($1, strategy: .iso8601)) }
        #expect(g.byDay(zone: berlin).map { $0.prs.map(\.number) } == [[0, 1], [2]])
    }

    @Test func versionBumpIsInTheLine() {
        let text = "| Package | Update | Change |\n|---|---|---|\n| [x/redis](https://x.test) | patch | `8.4.0` → `8.4.1` |\n"
        let g = MergedPull(repo: "a/b", number: 1, title: "chore(deps): update redis", text: text, mergedAt: now)
        #expect(g.bump?.name == "redis" && g.bump?.to == "8.4.1" && g.title == "update redis")
    }

    @Test func sampleHasMergedOnes() async throws {
        var r = MergeHistory(start: SampleSource.recorded)
        try await SampleSource().loadMore(&r, everything)
        #expect(r.list.count >= 3 && r.finished)
        #expect(r.list.allSatisfy { $0.repo.hasPrefix("example/") })
        let open = Set(try await SampleSource().load().pulls.map(\.id))
        for g in r.list {
            #expect(!open.contains(g.id))
            let v = try await SampleSource().mergedPull(g)
            #expect(v.id == g.id && v.pr.merged == true && v.pr.mergedBy != nil)
            #expect(try await SampleSource().changes(v).isEmpty == false)
            #expect(try await SampleSource().commits(v).isEmpty == false)
            #expect(try await SampleSource().files(v).isEmpty == false)
        }
    }
}
