import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import LGTMCore

private func tokenAnswer(_ scopes: [String], account: String = #"{"id":5,"login":"leo"}"#) -> (Int, [String: String], Data) {
    let list = scopes.map { "\"\($0)\"" }.joined(separator: ",")
    return (200, [:], Data(#"{"id":9,"name":"notifier","scopes":[\#(list)],"created_at":"2026-12-20T10:00:00Z","last_used_at":"2026-12-20T10:00:00Z","user":\#(account)}"#.utf8))
}
private let exact = ["read:issue", "read:repository"]
private func makeAccess(_ gitea: String = "git.test", internalURL: String? = nil, token: String = "secret", maxAge: TimeInterval = 600) throws -> ReadAccess {
    try ReadAccess(gitea: gitea, internalURL: internalURL, token: token, configuration: fakeNetwork, recheckDelay: .zero, rulesMaxAge: maxAge)
}
private func isToken(_ r: URLRequest) -> Bool { r.url!.path().hasSuffix("/api/v1/token") }
/// `before` may answer a request itself.
private func serve(_ repos: [String: FakeGitea.Repo], _ scopes: [String] = exact, before: @escaping @Sendable (URLRequest) -> (Int, [String: String], Data)? = { _ in nil }) {
    let n = FakeGitea(repos: repos)
    FakeServer.install { r in before(r) ?? (isToken(r) ? tokenAnswer(scopes) : n.answer(r)) }
}
private func requests(_ suffix: String) -> Int { FakeServer.requests.count { $0.url!.path().hasSuffix(suffix) } }
private let everything = RepoLevels(server: "git.test")
private let pendingCheck = [#"{"id":1,"context":"ci","status":"pending","description":null}"#]

extension NetworkTests { @Suite struct ReadAccessTests {
    // MARK: Whose it is and what it may do

    @Test func namesTheAccount() async throws {
        serve([:])
        let k = try await makeAccess(token: " secret\n").verify()
        #expect(k == .init(id: 5, name: "leo"))
        let r = try #require(FakeServer.requests.first)
        #expect(FakeServer.requests.count == 1 && r.httpMethod == "GET" && r.url?.absoluteString == "https://git.test/api/v1/token")
        #expect(r.value(forHTTPHeaderField: "Authorization") == "token secret")
    }

    @Test(arguments: [
        (["all"], AccessError.tooManyScopes), (["write:repository", "read:issue"], .tooManyScopes), (exact + ["read:user"], .tooManyScopes),
        (exact + ["sudo"], .tooManyScopes), (["public-only", "write:repository", "read:issue"], .tooManyScopes), (exact + ["public-only"], .publicOnly),
        (["read:repository"], .missingScopes), (["read:issue"], .missingScopes), ([], .missingScopes),
    ])
    func exactlyTheseScopes(scopes: [String], expected: AccessError) async throws {
        serve([:], scopes)
        await #expect(throws: expected) { try await makeAccess().verify() }
        // Without asking first it loads nothing with it either.
        let b = try await makeAccess().snapshot(everything)
        #expect(throws: expected) { try b.result.get() }
        #expect(FakeServer.requests.allSatisfy(isToken))
    }

    @Test func saysWhyItFails() async throws {
        func failure(_ code: Int, _ body: String = "", version: (Int, String) = (404, "")) async throws -> (any Error)? {
            FakeServer.install { r in isToken(r) ? (code, [:], Data(body.utf8)) : (version.0, [:], Data(version.1.utf8)) }
            do { _ = try await makeAccess().verify(); return nil } catch { return error }
        }
        #expect(try await failure(401) as? AccessError == .rejected)
        #expect(try await failure(404, version: (200, #"{"version":"1.26.4"}"#)) as? AccessError == .tooOld("1.26.4"))
        #expect(try await failure(404) as? AccessError == .notGitea)
        #expect(try await failure(200, "<html>") as? AccessError == .notGitea)
        #expect(try await failure(502) as? FetchError == .http(502))
        #expect(try await failure(302) as? FetchError == .http(302))
        // Without an id Gitea would return the repositories of the whole server.
        for account in ["null", #"{"id":0,"login":"x"}"#] {
            #expect(try await failure(200, String(decoding: tokenAnswer(exact, account: account).2, as: UTF8.self)) as? FetchError == .unreadable)
        }
    }

    // MARK: Address and token

    @Test func usesTheInternalAddress() async throws {
        serve([:])
        let z = try makeAccess("https://git.test:8443", internalURL: "http://gitea:3000/forge/")
        _ = try await z.verify()
        #expect(FakeServer.requests.map { $0.url!.absoluteString } == ["http://gitea:3000/forge/api/v1/token"])
        #expect(z.server.display == "git.test:8443")
    }
    @Test(arguments: ["http://git.test", "https://git.test/forge", ""]) func onlyHttpsFromTheCode(address: String) {
        #expect(throws: AccessError.invalidAddress) { try makeAccess(address) }
    }
    @Test(arguments: ["gitea:3000", "ftp://gitea", "http://", "http://a:b@gitea", "http://gitea/?x=1", "http://gitea/#x", ""]) func badInternalAddress(address: String) {
        #expect(throws: AccessError.invalidAddress) { try makeAccess(internalURL: address) }
    }
    @Test(arguments: ["", " \n", "se\ncret", "se cret", "secr\u{e9}t"]) func noUsableToken(token: String) {
        #expect(throws: AccessError.missingToken) { try makeAccess(token: token) }
    }
    @Test func revealsNothing() throws {
        let z = try makeAccess(token: "topsecret")
        var s = ""
        dump(z, to: &s)
        #expect(!"\(z) \(String(reflecting: z)) \(s)".contains("topsecret"))
    }

    // MARK: One snapshot

    @Test func loadsWithItsOwnAccount() async throws {
        serve(["a/b": .init(), "c/d": .init()])
        let z = try makeAccess(internalURL: "http://gitea:3000")
        for _ in 1...2 {
            let b = await z.snapshot(everything)
            #expect(try b.result.get().pulls.count == 2 && b.pause == nil)
        }
        #expect(FakeServer.requests.allSatisfy { $0.url!.host() == "gitea" && $0.httpMethod == "GET" && $0.value(forHTTPHeaderField: "Authorization") == "token secret" })
        #expect(FakeServer.requests.contains { $0.url!.query()?.contains("uid=5") == true })
        #expect(requests("/token") == 1)
    }

    @Test func loadsHiddenOnesOnRequest() async throws {
        serve(["a/b": .init(prs: [prJSON(1)]), "c/d": .init(), "e/f": .init()])
        var s = everything
        s.set("a/b", .hidden); s.set("c/d", .hidden)
        #expect(try await makeAccess().snapshot(s, evenIfHidden: ["a/b"]).result.get().pulls.map(\.repo).sorted() == ["a/b", "e/f"])
        var a = NotificationChoice()
        a.evenIfHidden = ["a/b"]
        #expect(try await makeAccess().snapshot(SenderChoice(a, s, AutomaticLabels(server: "git.test"))).result.get().pulls.map(\.repo).sorted() == ["a/b", "e/f"])
        // What is not hidden keeps its level.
        s.set("e/f", .mine)
        #expect(s.showing(["a/b", "e/f"]).chosen("e/f") == .mine)
    }

    @Test func revoked() async throws {
        serve([:]) { r in isToken(r) ? nil : (401, [:], Data()) }
        let z = try makeAccess()
        for n in 1...2 {
            let b = await z.snapshot(everything)
            #expect(throws: AccessError.rejected) { try b.result.get() }
            // Next time it asks again whose token it is.
            #expect(requests("/token") == n && b.pause == nil)
        }
    }

    @Test func scopesChangedLater() async throws {
        let missing = Data(#"{"message":"token does not have at least one of required scope(s), required=[read:issue], token scope=read:repository"}"#.utf8)
        serve(["a/b": .init()])
        let z = try makeAccess()
        _ = await z.snapshot(everything)
        serve(["a/b": .init(), "c/d": .init()], ["read:repository"]) { r in r.url!.path().contains("/a/b/pulls") ? (403, [:], missing) : nil }
        let b = await z.snapshot(everything)
        #expect(throws: AccessError.missingScopes) { try b.result.get() }
    }

    // MARK: The server needs a break

    @Test func asksNothingAfter429() async throws {
        serve(["a/b": .init(prs: (1...30).map { prJSON($0) })]) { r in r.url!.path().hasSuffix("/status") ? (429, ["Retry-After": "120"], Data()) : nil }
        let z = try makeAccess(), b = await z.snapshot(everything)
        #expect(b.pause == ServerPause(after: 120))
        // What was already on its way still arrives, then it stops.
        #expect(requests("/status") < 30)
        #expect((try? b.result.get())?.pulls.isEmpty != false)
        // The next snapshot may ask again.
        serve(["a/b": .init()])
        #expect(try await z.snapshot(everything).result.get().pulls.count == 1)
    }
    @Test func overloadedButPartlyLoaded() async throws {
        serve(["a/b": .init(prs: [prJSON(1), prJSON(2)])]) { r in r.url!.path().hasSuffix("/s1/status") ? (503, [:], Data()) : nil }
        let b = await (try makeAccess()).snapshot(everything)
        #expect(try b.result.get().pulls.map(\.id) == ["a/b#2"] && b.pause == ServerPause(after: nil))
    }
    /// Otherwise a single broken pull request would slow everything down for good.
    @Test func oneBrokenPullDoesNotSlowDown() async throws {
        serve(["a/b": .init(prs: [prJSON(1), prJSON(2)])]) { r in r.url!.path().hasSuffix("/s1/status") ? (500, [:], Data()) : nil }
        let b = await (try makeAccess()).snapshot(everything)
        #expect(try b.result.get().notLoaded == ["a/b#1"] && b.pause == nil)
    }
    @Test(arguments: [500, 502, URLError.Code.timedOut.rawValue, URLError.Code.cannotConnectToHost.rawValue]) func nothingArrives(code: Int) async throws {
        // While verifying, and only after that.
        for fromTheStart in [true, false] {
            serve(["a/b": .init()]) { r in fromTheStart || !isToken(r) ? (code, [:], Data()) : nil }
            let b = await (try makeAccess()).snapshot(everything)
            #expect(b.pause == ServerPause(after: nil))
            #expect(throws: (any Error).self) { try b.result.get() }
        }
    }
    @Test func howLongToPause() {
        let now = Date(timeIntervalSince1970: 1_798_027_200) // Wednesday, 2026-12-23 12:00 UTC
        #expect(ServerPause.seconds("90") == 90 && ServerPause.seconds(" 90 ") == 90 && ServerPause.seconds("-5") == 0)
        #expect(ServerPause.seconds("Wed, 23 Dec 2026 12:01:30 GMT", now: now) == 90)
        #expect(ServerPause.seconds("Wed, 23 Dec 2026 11:00:00 GMT", now: now) == 0)
        #expect(ServerPause.seconds(nil) == nil && ServerPause.seconds("soon") == nil && ServerPause.seconds("") == nil)
    }

    // MARK: Keeping branch protection

    @Test func readsRulesRarely() async throws {
        let waiting = FakeGitea.Repo(checks: pendingCheck)
        serve(["a/b": waiting])
        let z = try makeAccess()
        for _ in 1...3 { #expect(try await z.snapshot(everything).result.get().pulls.first?.obstacle != nil) }
        #expect(requests("/branch_protections") == 1)
        // Again once they are too old, and every time without a cache: that is how the app loads.
        serve(["a/b": waiting])
        let short = try makeAccess(maxAge: 0)
        for _ in 1...2 { _ = await short.snapshot(everything) }
        #expect(requests("/branch_protections") == 2)
        serve(["a/b": waiting])
        let app = Gitea(base: URL(string: "https://git.test")!, token: "secret", account: 7, configuration: fakeNetwork)
        for _ in 1...2 { _ = try await app.load() }
        #expect(requests("/branch_protections") == 2)
    }

    /// Before anything counts as ready, the rules are read fresh.
    @Test func readyOnlyWithFreshRules() async throws {
        var r = FakeGitea.Repo(checks: pendingCheck)
        serve(["a/b": r])
        let z = try makeAccess()
        _ = await z.snapshot(everything)
        // Green by now, but the rule asks for one more check.
        r.checks = FakeGitea.Repo().checks
        r.rules = r.rules.replacingOccurrences(of: #"["ci"]"#, with: #"["ci","more"]"#)
        serve(["a/b": r])
        #expect(try await z.snapshot(everything).result.get().pulls.first?.obstacle == .checkMissing("more"))
        #expect(requests("/branch_protections") == 1)
        // That one is cached now.
        #expect(try await z.snapshot(everything).result.get().pulls.first?.obstacle == .checkMissing("more"))
        #expect(requests("/branch_protections") == 1)
        // Ready and unchanged: it asks, but loads nothing twice.
        r.rules = FakeGitea.Repo().rules
        serve(["a/b": r])
        let another = try makeAccess()
        for _ in 1...3 { #expect(try await another.snapshot(everything).result.get().pulls.first?.obstacle == nil) }
        #expect(requests("/branch_protections") == 3 && requests("/status") == 3)
    }

    @Test func doesNotKeepUnreadableRules() async throws {
        var r = FakeGitea.Repo(checks: pendingCheck)
        r.broken["branch_protections"] = 500
        serve(["a/b": r])
        let z = try makeAccess()
        for _ in 1...2 { #expect(try await z.snapshot(everything).result.get().pulls.first?.protectionUnknown == true) }
        #expect(requests("/branch_protections") == 2)
        // And a cached one makes nothing ready while the fresh one cannot be read.
        r.broken = [:]
        serve(["a/b": r])
        _ = await z.snapshot(everything)
        r.checks = FakeGitea.Repo().checks; r.broken["branch_protections"] = 500
        serve(["a/b": r])
        #expect(try await z.snapshot(everything).result.get().pulls.first?.protectionUnknown == true)
    }

    /// A pull request into another branch: its rule is not there yet.
    @Test func newTargetBranch() async throws {
        serve(["a/b": .init(checks: pendingCheck)])
        let z = try makeAccess()
        _ = await z.snapshot(everything)
        let second = prJSON(2).replacingOccurrences(of: #""base":{"ref":"main"}"#, with: #""base":{"ref":"old"}"#)
        serve(["a/b": .init(prs: [prJSON(1), second], checks: pendingCheck)])
        #expect(try await z.snapshot(everything).result.get().pulls.allSatisfy { !$0.protectionUnknown })
        #expect(requests("/branch_protections") == 1)
    }

    // MARK: Loading only what changed

    /// Like `serve`, with the server's clock and the latest commit of `main`.
    private func serveDated(_ repos: [String: FakeGitea.Repo], main: String = "m1") {
        var repos = repos
        for k in repos.keys {
            repos[k]!.branches["main"] = #"{"protected":true,"required_approvals":0,"enable_status_check":true,"user_can_merge":true,"commit":{"id":"\#(main)"}}"#
            repos[k]!.prs = repos[k]!.prs.map { $0.replacingOccurrences(of: #""base":{"ref":"main"}"#, with: #""base":{"ref":"main","sha":"\#(main)"}"#) }
        }
        let n = FakeGitea(repos: repos)
        FakeServer.install { r in
            let (code, header, data) = isToken(r) ? tokenAnswer(exact) : n.answer(r)
            return (code, header.merging(["Date": "Wed, 23 Dec 2026 12:01:30 GMT"]) { a, _ in a }, data)
        }
    }
    private func searches() -> (full: Int, changes: Int) {
        let all = FakeServer.requests.filter { $0.url!.path().hasSuffix("/issues/search") && $0.url!.query()!.contains("owner=") }
        let changes = all.count { $0.url!.query()!.contains("since=2026-12-23T12:01:00Z") && $0.url!.query()!.contains("state=all") }
        return (all.count - changes, changes)
    }
    private func ids(_ z: ReadAccess) async throws -> [String] { try await z.snapshot(everything).result.get().pulls.map(\.id).sorted() }

    @Test func loadsUnchangedOnlyOnce() async throws {
        let r = ["a/b": FakeGitea.Repo(checks: pendingCheck)]
        serveDated(r)
        let z = try makeAccess()
        // The second time as well, because Gitea might still have been checking for conflicts.
        for _ in 1...2 { #expect(try await ids(z) == ["a/b#1"]) }
        #expect(requests("/a/b/pulls") == 2)
        serveDated(r)
        for _ in 1...3 { #expect(try await ids(z) == ["a/b#1"]) }
        #expect(requests("/a/b/pulls") == 0 && requests("/repos/search") == 0 && requests("/branches/main") == 3 && requests("/status") == 3)
        #expect(searches() == (0, 3))
        // Too old, or the app: everything.
        serveDated(r)
        let short = try ReadAccess(gitea: "git.test", token: "secret", configuration: fakeNetwork, recheckDelay: .zero, loadMaxAge: 0)
        let app = Gitea(base: URL(string: "https://git.test")!, token: "secret", account: 7, configuration: fakeNetwork)
        for _ in 1...3 { _ = try await ids(short); _ = try await app.load() }
        #expect(requests("/a/b/pulls") == 6 && requests("/repos/search") == 6)
        #expect(searches() == (6, 0))
    }

    /// Without the server's clock there is no safe point to search from.
    @Test func loadsEverythingWithoutAClock() async throws {
        serve(["a/b": .init(checks: pendingCheck)])
        let z = try makeAccess()
        for _ in 1...3 { #expect(try await ids(z) == ["a/b#1"]) }
        #expect(searches() == (3, 0))
    }

    @Test func noticesChanges() async throws {
        var r = FakeGitea.Repo(checks: pendingCheck)
        serveDated(["a/b": r])
        let z = try makeAccess()
        for _ in 1...3 { _ = try await ids(z) }
        // A new one, and right after that nothing.
        r.prs.append(prJSON(2)); r.changed = [prJSON(2)]
        serveDated(["a/b": r])
        #expect(try await ids(z) == ["a/b#1", "a/b#2"])
        r.changed = []
        serveDated(["a/b": r])
        for _ in 1...3 { #expect(try await ids(z) == ["a/b#1", "a/b#2"]) }
        #expect(requests("/a/b/pulls") == 1)
        // Closed.
        r.prs.removeLast(); r.changed = [prJSON(2, addition: #","state":"closed""#)]
        serveDated(["a/b": r])
        let s = try await z.snapshot(everything).result.get()
        #expect(s.pulls.map(\.id) == ["a/b#1"] && s.leftOut.isEmpty)
        // The target branch moved, and now there is a conflict. No pull request counts as changed because of that.
        r.changed = []
        serveDated(["a/b": r])
        for _ in 1...3 { _ = try await ids(z) }
        r.prs = [prJSON(1).replacingOccurrences(of: #""mergeable":true"#, with: #""mergeable":false"#)]
        serveDated(["a/b": r], main: "m2")
        for _ in 1...4 { #expect(try await z.snapshot(everything).result.get().pulls.first?.pr.mergeable == false) }
        #expect(requests("/a/b/pulls") == 2)
    }

    @Test func noticesNewRepos() async throws {
        let r = FakeGitea.Repo(checks: pendingCheck)
        serveDated(["a/b": r])
        let z = try makeAccess()
        for _ in 1...3 { _ = try await ids(z) }
        serveDated(["a/b": r, "a/new": .init(checks: pendingCheck, changed: [prJSON(1)])])
        #expect(try await ids(z) == ["a/b#1", "a/new#1"])
        #expect(requests("/repos/search") == 1)
    }

    /// Whatever is missing could have been renamed. Then nothing from before counts.
    @Test func startsOverAfterAFailure() async throws {
        var r = FakeGitea.Repo(checks: pendingCheck)
        serveDated(["a/b": r])
        let z = try makeAccess()
        for _ in 1...3 { _ = try await ids(z) }
        r.broken["/status"] = 500
        serveDated(["a/b": r])
        _ = await z.snapshot(everything)
        r.broken = [:]
        serveDated(["a/b": r])
        #expect(try await ids(z) == ["a/b#1"])
        #expect(requests("/repos/search") == 1 && requests("/a/b/pulls") == 1)
        #expect(searches() == (1, 0))
    }
} }
