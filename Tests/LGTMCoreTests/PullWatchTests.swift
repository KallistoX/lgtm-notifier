import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import LGTMCore

private let now = Date(timeIntervalSince1970: 1_797_000_000) // 2026-12-11
private let required = BranchProtection(enableStatusCheck: true, statusCheckContexts: ["ci"])

private func prJSON(sha: String = "s1", target: String = "main", addition: String = #","mergeable":true"#) -> String {
    """
    {"number":1,"title":"fix: x","html_url":"https://git.test/a/b/pulls/1","created_at":"2026-12-20T10:00:00Z",
     "updated_at":"2026-12-20T10:00:00Z","user":{"login":"a"},"head":{"sha":"\(sha)","ref":"b"},"base":{"ref":"\(target)"}\(addition)}
    """
}
private func pull(_ checks: [(String, String)] = [("ci", "pending")], sha: String = "s1", target: String = "main",
                     addition: String = #","mergeable":true"#, text: String? = nil, protection: BranchProtection? = required) throws -> Pull {
    Pull(repo: "a/b", pr: try giteaDecoder().decode(PullRequest.self, from: Data(prJSON(sha: sha, target: target, addition: addition).utf8)),
            checks: checks.map { Check(context: $0.0, status: $0.1, description: text) }, files: nil, protection: protection)
}
private let conflict = #","mergeable":false"#

/// When it asks again, and when it stops.
@Suite struct PullWatchTests {
    private func pause(_ v: Pull) -> Duration? { PullWatch(v, readAt: now).pause(now) }

    @Test func onlyWhileSomethingIsRunning() throws {
        #expect(try pause(pull()) != nil)
        // A red check does not end the others.
        #expect(try pause(pull([("ci", "failure"), ("x", "pending")])) != nil)
        // The required check has not reported yet.
        #expect(try pause(pull([("x", "success")])) != nil)
        #expect(try pause(pull([("ci", "odd")])) != nil)

        #expect(try pause(pull([("ci", "success"), ("x", "skipped")])) == nil)
        #expect(try pause(pull([("ci", "failure")])) == nil)
        #expect(try pause(pull([], protection: .unprotected)) == nil)
        // An end state in Gitea. That does not make it green.
        #expect(try pause(pull([("ci", "warning")])) == nil)
        #expect(try pull([("ci", "warning")]).obstacle != nil)
        for closed in [#","state":"closed""#, #","merged":true"#] { #expect(try pause(pull(addition: closed)) == nil) }
    }

    /// The waiting period ends on a known day, nobody sits there waiting for it.
    @Test func waitingPeriodMeansQuiet() throws {
        func timeout(_ text: String?) throws -> Duration? { try pause(pull([("ci", "success"), ("waiting-period", "pending")], text: text)) }
        #expect(try timeout("waiting until 2026-12-28 02:08 UTC") == nil)
        #expect(try timeout("waiting until 2026-12-01 02:08 UTC") != nil)
        #expect(try timeout(nil) != nil)
    }

    @Test func intervalGetsSlower() throws {
        var b = PullWatch(try pull(), readAt: now), sequence: [Duration?] = []
        for _ in 0..<60 { b.read(b.pull, at: now); sequence.append(b.pause(now)) }
        #expect(sequence.prefix(4) == [.seconds(15), .seconds(20), .seconds(30), .seconds(30)])
        #expect(sequence[25] == .seconds(60) && sequence[59] == .seconds(300))
        // If something changes, it speeds up again.
        b.read(try pull([("ci", "pending"), ("new", "success")]), at: now)
        #expect(b.pause(now) == .seconds(10))
    }

    @Test func errorsSlowItDown() throws {
        var b = PullWatch(try pull(), readAt: now), sequence: [Duration?] = []
        for _ in 0..<6 { b.failed(); sequence.append(b.pause(now)) }
        #expect(sequence == [30, 60, 120, 240, 300, 300].map { .seconds($0) })
        b.read(b.pull, at: now)
        #expect(b.pause(now) == .seconds(15))
    }

    /// An old state does not wait for the full pause again. Still, nobody asks while paging quickly.
    @Test func oldStateFirst() throws {
        func first(_ age: TimeInterval) throws -> Duration? { try PullWatch(pull(), readAt: now - age).pause(now) }
        #expect(try first(4) == .seconds(6))
        #expect(try first(600) == .seconds(1))
        #expect(try PullWatch(pull(), readAt: nil).pause(now) == .seconds(1))
        // A wrong clock does not hold up the app.
        #expect(try first(-5000) == .seconds(10))
    }

    /// After a push Gitea briefly reports `mergeable: false`.
    @Test func newConflictIsJustACheckAtFirst() throws {
        let green = [("ci", "success")]
        var b = PullWatch(try pull(), readAt: now)
        let bad = try pull(green, addition: conflict)
        b.read(bad, at: now)
        #expect(b.pull.standing == .beingChecked)
        #expect(b.pull.light.color == .orange && b.pull.group == .waitingForChecks)
        #expect(b.pull.obstacle != nil)
        #expect(b.pause(now) != nil)

        // If it goes away, the pull request is ready.
        var good = b
        good.read(try pull(green), at: now)
        #expect(good.pull.obstacle == nil && good.pull.light.color == .green)

        // If it stays, it is one, and then there is quiet.
        var rounds = 0
        while b.pause(now) != nil, rounds < 10 { b.read(bad, at: now); rounds += 1 }
        #expect(rounds == 3)
        #expect(b.pull.light.color == .red && b.pull.standing == .conflict)
    }
    @Test func oldConflictStaysRed() throws {
        var b = PullWatch(try pull(addition: conflict), readAt: now)
        b.read(try pull([("ci", "success")], addition: conflict), at: now)
        #expect(b.pull.light.color == .red)
        #expect(b.pause(now) == nil)
    }
    @Test func redBeatsChecking() throws {
        var b = PullWatch(try pull(), readAt: now)
        b.read(try pull([("ci", "failure")], addition: conflict), at: now)
        #expect(b.pull.standing == .checkFailed("ci") && b.pull.group == .needsWork)
    }

    /// Checks report on new commits only bit by bit.
    @Test func newCommitsDoNotEndItAtOnce() throws {
        var b = PullWatch(try pull(protection: .unprotected), readAt: now)
        b.read(try pull([], sha: "s2", protection: .unprotected), at: now)
        #expect(b.pause(now) == .seconds(10))
        for _ in 0..<3 { b.read(b.pull, at: now) }
        #expect(b.pause(now) == nil)
    }

    @Test func progress() throws {
        let f = try pull([("a", "success"), ("b", "failure"), ("c", "skipped"), ("d", "pending"), ("e", "odd")]).progress
        // The missing required check counts, too.
        #expect(f.finished == 3 && f.total == 6)
        #expect(Check(context: "a", status: "pending", description: "In progress").isRunning)
        #expect(!Check(context: "a", status: "pending", description: "Waiting to run").isRunning)
        #expect(!Check(context: "a", status: "success", description: "In progress").isRunning)
    }
}

/// The button never silently merges anything other than what was there when it was opened.
@Suite struct SeenPullsTests {
    @Test func newPartsHaveToBeLookedAt() throws {
        var g = SeenPulls()
        let old = try pull(), new = try pull(sha: "s2"), target = try pull(target: "release")
        #expect(g.news(old) == nil)
        g.opened(old)
        #expect(g.news(old) == nil)
        #expect(g.news(try pull([("ci", "success")])) == nil)
        #expect(g.news(new) == .commits)
        #expect(g.news(target) == .target("release"))
        // Collapsing it or looking elsewhere for a moment confirms nothing.
        g.opened(new)
        #expect(g.news(new) == .commits)
        g.confirmed(new)
        #expect(g.news(new) == nil)
        // Going back to the old commit is a change as well.
        #expect(g.news(old) == .commits)
    }
}

extension NetworkTests { @Suite struct RefreshTests {
    private func gitea() -> Gitea { Gitea(base: URL(string: "https://git.test")!, token: "secret", account: 7, configuration: fakeNetwork) }
    private func install(sha: String = "s1", target: String = "main", status: Int = 200, rules: Int = 200) {
        FakeServer.install { r in
            switch r.url!.path().replacing("/api/v1/repos/a/b/", with: "") {
            case "pulls/1": (200, [:], Data(prJSON(sha: sha, target: target).utf8))
            case "commits/\(sha)/status": (status, ["X-Total-Count": "1"], Data(#"{"statuses":[{"id":1,"context":"ci","status":"success"}]}"#.utf8))
            case "branch_protections": (rules, [:], Data(#"[{"rule_name":"*","enable_status_check":true,"status_check_contexts":["ci"],"protected_file_patterns":"x"}]"#.utf8))
            case "pulls/1/files": (200, ["X-Total-Count": "1"], Data(#"[{"filename":"x","status":"changed","additions":1,"deletions":0}]"#.utf8))
            default: (404, [:], Data())
            }
        }
    }

    @Test func oneRoundCostsTwoRequests() async throws {
        install()
        let v = try await gitea().refresh(pull())
        #expect(v.obstacle == nil)
        #expect(FakeServer.requests.count == 2)
        #expect(FakeServer.requests.allSatisfy { $0.httpMethod == "GET" })
    }

    /// Then other rules and files apply, too.
    @Test(arguments: [("s2", "main"), ("s1", "release")]) func newCommitsAreReadCompletely(sha: String, target: String) async throws {
        install(sha: sha, target: target)
        let v = try await gitea().refresh(pull())
        #expect(v.pr.head.sha == sha && v.pr.base.ref == target)
        #expect(v.checks.map(\.status) == ["success"])
        #expect(v.changesProtected && v.obstacle != nil)
    }

    @Test func unknownRulesNeverStayUnknownSilently() async throws {
        install()
        #expect(try await !gitea().refresh(pull(protection: nil)).protectionUnknown)
        install(rules: 500)
        #expect(try await gitea().refresh(pull(protection: nil)).protectionUnknown)
    }

    @Test func outageIsAnError() async throws {
        install(status: 502)
        await #expect(throws: FetchError.http(502)) { try await gitea().refresh(pull()) }
    }
} }
