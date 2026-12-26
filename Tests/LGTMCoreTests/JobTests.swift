import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import LGTMCore

private func pull(_ checks: [Check], page: String = "https://git.test/a/b/pulls/1", repo: String = "a/b") throws -> Pull {
    let pr = try giteaDecoder().decode(PullRequest.self, from: Data("""
    {"number":1,"title":"t","body":null,"html_url":"\(page)","created_at":"2026-12-20T10:00:00Z","updated_at":"2026-12-20T10:00:00Z",
     "mergeable":true,"labels":null,"user":{"login":"a"},"head":{"sha":"s","ref":"b"},"base":{"ref":"main"}}
    """.utf8))
    return Pull(repo: repo, pr: pr, checks: checks, files: nil, protection: .unprotected)
}
private func check(_ id: Int = 1, _ name: String = "ci", _ status: String = "success", _ target: String? = nil, _ text: String? = nil) -> Check {
    Check(id: id, context: name, status: status, description: text, targetUrl: target)
}
private func job(_ status: String, _ result: String = "", _ allSteps: [(String, String, String)] = [], times: String = "", path: String = "/a/b/actions/runs/7/jobs/9") -> Data {
    let s = allSteps.enumerated().map { #"{"name":"\#($1.0)","number":\#($0),"status":"\#($1.1)","conclusion":"\#($1.2)","started_at":"1970-01-01T00:00:00Z","completed_at":"1970-01-01T00:00:00Z"}"# }
    return Data(#"{"id":9,"html_url":"https://git.test\#(path)","status":"\#(status)","conclusion":"\#(result)","steps":[\#(s.joined(separator: ","))]\#(times)}"#.utf8)
}
private func read(_ d: Data) throws -> Job { try giteaDecoder().decode(Job.self, from: d) }

@Suite struct JobTests {
    @Test func jobLink() throws {
        let k = try #require(try pull([check(1, "ci", "failure", "/a/b/actions/runs/7/jobs/9")]).cards.first)
        #expect(k.link == JobLink(run: 7, job: 9))
        #expect(k.url?.absoluteString == "https://git.test/a/b/actions/runs/7/jobs/9")
        // Gitea under a subpath.
        let u = try #require(try pull([check(1, "ci", "failure", "/git/a/b/actions/runs/7/jobs/9")], page: "https://x.test/git/a/b/pulls/1").cards.first)
        #expect(u.link == JobLink(run: 7, job: 9))
        #expect(u.url?.absoluteString == "https://x.test/git/a/b/actions/runs/7/jobs/9")
    }

    /// An address like this must never become a request with the token.
    @Test(arguments: ["/c/d/actions/runs/7/jobs/9", "/a/b/actions/runs/7/jobs/9/../8", "/a/b/actions/runs/7/jobs/", "/a/b/actions/runs/x/jobs/9",
                      "/a/b/actions/runs/-7/jobs/9", "/a/b/actions/runs/7/jobs/9?x=1", "/a/b/actions/runs/7", "//evil.test/a/b/actions/runs/7/jobs/9",
                      "https://evil.test/a/b/actions/runs/7/jobs/9", "/a/b/actions/runs/7/jobs/99999999999999999999", "", " "])
    func foreignAddressIsNoJob(target: String) throws {
        #expect(try pull([check(1, "ci", "failure", target)]).cards.first?.link == nil)
    }

    @Test func foreignChecksOnlyWithHttps() throws {
        func address(_ s: String?) throws -> String? { try pull([check(1, "ci", "success", s)]).cards.first?.url?.absoluteString }
        #expect(try address("https://ci.test/run/3") == "https://ci.test/run/3")
        for s in ["http://ci.test/3", "javascript:alert(1)", "tel:123", "https://", "https://a:b@ci.test/", "/a/b/x", nil] { #expect(try address(s) == nil) }
    }

    @Test func cardsByUrgency() throws {
        let v = try pull([check(1, "a", "success"), check(2, "b", "skipped"), check(3, "c", "pending", nil, "Waiting to run"),
                             check(4, "d", "pending", nil, "In progress"), check(5, "e", "failure")])
        #expect(v.cards.map(\.check.context) == ["e", "d", "c", "a", "b"])
    }

    /// The same card stays the same when the check reports again or runs again. Otherwise it collapses.
    @Test func idSurvivesReportAndRestart() throws {
        func ids(_ c: [Check]) throws -> [CheckCard.ID] { try pull(c).cards.map(\.id) }
        #expect(try ids([check(1, "ci", "pending", "/a/b/actions/runs/7/jobs/9")]) == ids([check(5, "ci", "failure", "/a/b/actions/runs/7/jobs/12")]))
        // Two with the same name stay two, even without an address.
        let twice = try ids([check(1, "ci", "success", "/a/b/actions/runs/7/jobs/9"), check(2, "ci", "success", "/a/b/actions/runs/8/jobs/10"),
                               check(3, "x", "skipped"), check(4, "x", "skipped")])
        #expect(Set(twice).count == 4)
    }

    @Test func openAtFirst() throws {
        #expect(try pull([check(1, "a", "failure"), check(2, "b", "pending", nil, "In progress")]).openAtFirst?.name == "a")
        #expect(try pull([check(1, "a", "failure"), check(2, "b", "failure")]).openAtFirst == nil)
        #expect(try pull([check(1, "a", "success"), check(2, "b", "pending", nil, "In progress")]).openAtFirst?.name == "b")
        #expect(try pull([check(1, "a", "success")]).openAtFirst == nil)
    }

    @Test(arguments: [("queued", "", Job.State.waiting), ("pending", "", .waiting), ("requested", "", .waiting), ("in_progress", "", .running),
                      ("completed", "success", .green), ("completed", "failure", .red), ("completed", "cancelled", .canceled), ("completed", "skipped", .skipped),
                      ("completed", "", .unknown), ("completed", "new", .unknown), ("new", "success", .unknown)])
    func states(status: String, result: String, wanted: Job.State) throws {
        let j = try read(job(status, result, [("a", status, result)]))
        #expect(j.state == wanted)
        #expect(j.allSteps.first?.state == wanted)
        #expect(j.finished == (status == "completed"))
    }

    @Test func withoutSteps() throws {
        #expect(try read(Data(#"{"id":9,"html_url":"x","status":"queued","conclusion":null,"steps":null}"#.utf8)).standing == .notStarted)
    }

    @Test func sentences() throws {
        let ok = ("Fetch code", "completed", "success")
        #expect(try read(job("in_progress", "", [ok, ("Build", "in_progress", ""), ("End", "queued", "")])).standing == .step(2, of: 3, "Build"))
        #expect(try read(job("in_progress", "", [ok])).standing == .running)
        // Red is certain, even while it is still cleaning up.
        #expect(try read(job("in_progress", "", [ok, ("Build", "completed", "failure"), ("End", "in_progress", "")])).standing == .redAt("Build"))
        #expect(try read(job("completed", "failure", [("Build", "completed", "cancelled")])).standing == .setupFailed)
        #expect(try read(job("completed", "cancelled", [ok])).standing == .canceled)
        #expect(try read(job("completed", "success", [ok])).standing == .green)
        #expect(try read(job("completed", "new", [ok])).standing == .unknown)
    }

    @Test func greenBefore() throws {
        let ok = ("a", "completed", "success"), red = ("b", "completed", "failure")
        #expect(try read(job("completed", "failure", [ok, ok, red, ok])).greenBefore == 2)
        // Summarizing a single line saves nothing.
        #expect(try read(job("completed", "failure", [ok, red])).greenBefore == 0)
        #expect(try read(job("completed", "success", [ok, ok])).greenBefore == 0)
        #expect(try read(job("completed", "failure", [ok, ("s", "completed", "skipped"), ok, red])).greenBefore == 0)
    }

    @Test func duration() throws {
        let start = Date(timeIntervalSince1970: 1_797_000_000), iso = ISO8601DateFormatter()
        func j(_ status: String, _ from: Date, _ until: Date) throws -> Job {
            try read(job(status, "success", times: #","started_at":"\#(iso.string(from: from))","completed_at":"\#(iso.string(from: until))""#))
        }
        let never = Date(timeIntervalSince1970: 0)
        #expect(try j("completed", start, start + 95).duration() == 95)
        #expect(try j("in_progress", start, never).duration(start + 7) == 7)
        // If the clock of the device is behind, nothing runs backwards.
        #expect(try j("in_progress", start, never).duration(start - 7) == 0)
        #expect(try j("queued", never, never).duration(start) == nil)
        #expect(try j("completed", never, start).duration() == nil)
    }

    /// The job is often read sooner than the check. Unknown ones never turn green this way either.
    @Test func stateWithJob() throws {
        let open = check(1, "ci", "pending")
        #expect(open.state(with: try read(job("completed", "success"))) == .green)
        #expect(open.state(with: try read(job("completed", "failure"))) == .red)
        #expect(open.state(with: try read(job("completed", "new"))) == .open)
        #expect(open.state(with: nil) == .open)
        #expect(check(1, "ci", "failure").state(with: try read(job("completed", "success"))) == .red)
        #expect(check(1, "ci", "success").state(with: try read(job("in_progress"))) == .green)
    }

    @Test func interval() throws {
        var t = JobPolling()
        let running = try read(job("in_progress")), finished = try read(job("completed", "failure"))
        #expect(t.pause(running) == .seconds(5))
        #expect(t.pause(finished) == nil)
        // Red, but the log has not arrived yet.
        #expect(t.pause(finished, logMissing: true) == .seconds(5))
        var sequence: [Duration?] = []
        for _ in 1...5 { t.failed(URLError(.timedOut)); sequence.append(t.pause(running)) }
        #expect(sequence == [.seconds(10), .seconds(20), .seconds(40), .seconds(60), .seconds(60)])
        t.read()
        #expect(t.pause(running) == .seconds(5))
        // Waiting does not make that better.
        for e in [FetchError.noActions, .noDetails, .noLog] { var t = JobPolling(); t.failed(e); #expect(t.pause(nil) == nil && t.pause(finished, logMissing: true) == nil) }
    }

    @Test func sampleHasRedAndRunningOnes() async throws {
        let b = SampleSource()
        var seen: Set<Job.State> = [], mostlyRed = 0
        for v in try await b.load().pulls {
            mostlyRed = max(mostlyRed, v.cards.count { $0.link != nil && $0.check.state == .red })
            for k in v.cards {
                guard let l = k.link else { continue }
                let j = try await b.job(v, l)
                seen.insert(j.state)
                #expect(k.check.state == k.check.state(with: j) && !j.allSteps.isEmpty, "\(v.id) \(k.check.context)")
                // Running ones should not have been running for days.
                if j.state == .running { #expect(try #require(j.duration()) < 600) }
            }
        }
        #expect(seen.isSuperset(of: [.red, .running, .green]))
        #expect(mostlyRed > 1)
    }
}

extension NetworkTests { @Suite struct JobTests {
    private let link = JobLink(run: 7, job: 9)
    private func gitea() -> Gitea { Gitea(base: URL(string: "https://git.test")!, token: "secret", account: 7, configuration: fakeNetwork) }

    @Test func reads() async throws {
        FakeServer.install { _ in (200, [:], job("completed", "failure", [("a", "completed", "failure")])) }
        #expect(try await gitea().job(try pull([]), link).state == .red)
        let r = try #require(FakeServer.requests.first)
        #expect(FakeServer.requests.count == 1 && r.httpMethod == "GET")
        #expect(r.url?.host() == "git.test" && r.url?.path() == "/api/v1/repos/a/b/actions/jobs/9")
    }

    @Test(arguments: [(403, FetchError.noActions), (404, .noDetails), (500, .http(500))])
    func events(code: Int, wanted: FetchError) async throws {
        FakeServer.install { _ in (code, [:], Data()) }
        await #expect(throws: wanted) { try await gitea().job(try pull([]), link) }
    }

    /// Up to 1.25, Gitea names the position of the job in the check instead of its ID. Then a foreign job would come.
    @Test func anotherJobIsNotShown() async throws {
        FakeServer.install { _ in (200, [:], job("completed", "success", path: "/a/b/actions/runs/3/jobs/0")) }
        await #expect(throws: FetchError.noDetails) { try await gitea().job(try pull([]), link) }
    }

    #if !os(Linux)
    /// Every call of the app builds its own `HTTPClient`. Without cleaning up, every session would stay around forever along with its delegate.
    @Test func networkCleansUp() async throws {
        FakeServer.install { _ in (200, [:], Data()) }
        weak var delegate: (any URLSessionDelegate)?
        do {
            let n = HTTPClient(fakeNetwork)
            delegate = n.session?.delegate
            #expect(delegate != nil)
            _ = try await n.fetch(URLRequest(url: URL(string: "https://git.test")!))
        }
        for _ in 1...100 where delegate != nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(delegate == nil)
    }
    #else
    /// Here it has to stay, because Swift's library on Linux can crash when a session goes away.
    @Test func theSessionStays() {
        weak var session: URLSession?
        do { session = HTTPClient(.ephemeral).session }
        #expect(session != nil)
    }
    #endif
} }
