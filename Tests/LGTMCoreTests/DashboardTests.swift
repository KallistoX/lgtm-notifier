import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import LGTMCore

private func time(_ s: String) -> Date { try! Date(s, strategy: .iso8601) }
private let berlin = TimeZone(identifier: "Europe/Berlin")!
private let now = time("2026-12-23T12:00:00Z")
private let everything = RepoLevels(server: "git.test")
private func without(_ repo: String) -> RepoLevels { var a = everything; a.set(repo, .hidden); return a }

private func merged(_ number: Int, _ mergedAt: String, repo: String = "a/b") -> MergedPull {
    MergedPull(repo: repo, number: number, title: "t", text: "", mergedAt: time(mergedAt))
}
private func pull(_ number: Int = 1, repo: String = "a/b", _ checks: [(String, String?)] = []) throws -> Pull {
    let pr = try giteaDecoder().decode(PullRequest.self, from: Data("""
    {"number":\(number),"title":"t","html_url":"https://x.test/1","created_at":"2026-12-20T10:00:00Z","updated_at":"2026-12-20T10:00:00Z",
     "user":{"login":"a"},"head":{"sha":"abc","ref":"b"},"base":{"ref":"main"}}
    """.utf8))
    return Pull(repo: repo, pr: pr, checks: checks.map { Check(context: "ci", status: $0.0, description: $0.1) }, files: nil, protection: .unprotected)
}

@Suite struct DashboardTests {
    @Test func onlyWhatGiteaCallsRunningIsRunning() throws {
        #expect(try pull(1, [("success", nil), ("pending", "In progress")]).isRunning)
        for c: (String, String?) in [("pending", "Waiting to run"), ("pending", nil), ("pending", "waiting until 2026-12-28 02:08 UTC"),
                                     ("success", "In progress"), ("new", "In progress"), ("failure", "In progress")] {
            #expect(try !pull(1, [c]).isRunning, "\(c)")
        }
        #expect(try !pull().isRunning)
    }

    @Test func reposWithTheMostOpenPullsFirst() throws {
        let v = [try pull(1, repo: "x/small"), try pull(1, repo: "x/large"), try pull(2, repo: "x/large"), try pull(1, repo: "x/Alpha")]
        let r = v.byRepo()
        #expect(r.map(\.name) == ["large", "Alpha", "small"])
        #expect(r.map(\.open) == [2, 1, 1])
        #expect([Pull]().byRepo().isEmpty)
    }

    /// Two owners, same name: Then the owner is shown as well.
    @Test func sameNamesWithOwner() throws {
        let r = [try pull(1, repo: "x/app"), try pull(1, repo: "y/app"), try pull(1, repo: "y/web")].byRepo()
        #expect(r.map(\.name) == ["web", "x/app", "y/app"])
    }

    @Test func everyDayIsListedEvenWithoutAMerge() {
        let t = [merged(1, "2026-12-23T08:00:00Z"), merged(2, "2026-12-23T09:00:00Z"), merged(3, "2026-12-20T09:00:00Z")]
            .perDay(until: now, zone: berlin)
        #expect(t.map(\.count) == [0, 0, 0, 1, 0, 0, 2])
        #expect(t.first?.id == time("2026-12-16T23:00:00Z") && t.last?.id == time("2026-12-22T23:00:00Z"))
    }

    /// 23:30 UTC is already the next day in Berlin. Whatever is older than the week does not count.
    @Test func daysInLocalTime() {
        let t = [merged(1, "2026-12-21T23:30:00Z"), merged(2, "2026-12-16T22:59:59Z"), merged(3, "2026-12-16T23:00:00Z")]
            .perDay(until: now, zone: berlin)
        #expect(t.map(\.count) == [1, 0, 0, 0, 0, 1, 0])
    }

    /// On 2026-10-25 the day has 25 hours.
    @Test func clockChange() {
        let t = [merged(1, "2026-10-24T22:00:00Z"), merged(2, "2026-10-25T22:59:59Z"), merged(3, "2026-10-25T23:00:00Z")]
            .perDay(until: time("2026-10-27T12:00:00Z"), zone: berlin)
        #expect(t.count == 7 && Set(t.map(\.id)).count == 7)
        #expect(t.map(\.count) == [0, 0, 0, 0, 2, 1, 0])
    }

    @Test func sampleHasSomethingToShow() async throws {
        let v = try await SampleSource().load().pulls
        #expect(v.contains(where: \.isRunning) && v.byRepo().count > 1)
        var w = MergeWeek()
        try await SampleSource().refresh(&w, everything, now: SampleSource.recorded)
        #expect(w.list.perDay(until: SampleSource.recorded, zone: berlin).map(\.count).reduce(0, +) >= 3)
    }
}

extension NetworkTests { @Suite struct MergeWeekTests {
    private func gitea() -> Gitea { Gitea(base: URL(string: "https://git.test")!, token: "secret", account: 7, configuration: fakeNetwork) }
    private func since(_ i: Int) throws -> Date {
        let u = try #require(ownerSearches().dropFirst(i).first?.url)
        let s = URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "since" }?.value
        return time(try #require(s))
    }

    @Test func loadsExactlyTheWeek() async throws {
        serveClosed([Closed(1, time("2026-12-23T08:00:00Z")), Closed(2, nil), Closed(3, time("2026-12-10T08:00:00Z"), modified: time("2026-12-22T08:00:00Z"))])
        var w = MergeWeek()
        try await gitea().refresh(&w, everything, now: now, zone: berlin)
        #expect(try since(0) == time("2026-12-16T23:00:00Z"))
        #expect(searches() == 1 && FakeServer.requests.allSatisfy { $0.httpMethod == "GET" })
        // The late comment on #3 does not make the old merge new.
        #expect(w.list.perDay(until: now, zone: berlin).map(\.count) == [0, 0, 0, 0, 0, 0, 1])
    }

    /// After that only what is new. The hour in reserve is for clocks that do not agree.
    @Test func afterThatOnlyWhatIsNew() async throws {
        serveClosed([Closed(1, time("2026-12-22T08:00:00Z"))])
        var w = MergeWeek()
        try await gitea().refresh(&w, everything, now: now, zone: berlin)
        serveClosed([Closed(1, time("2026-12-22T08:00:00Z")), Closed(2, time("2026-12-23T12:03:00Z"))])
        try await gitea().refresh(&w, everything, now: now + 300, zone: berlin)
        #expect(try since(0) == now - 3600)
        #expect(w.list.map(\.number).sorted() == [1, 2])
    }

    /// After a break of two weeks the week begins later than the last state, and old ones drop out.
    @Test func afterALongBreak() async throws {
        serveClosed([Closed(1, time("2026-12-22T08:00:00Z"))])
        var w = MergeWeek()
        try await gitea().refresh(&w, everything, now: now, zone: berlin)
        serveClosed([])
        try await gitea().refresh(&w, everything, now: time("2027-01-06T12:00:00Z"), zone: berlin)
        #expect(try since(0) == time("2026-12-30T23:00:00Z"))
        #expect(w.list.isEmpty)
    }

    @Test func oneOwnerFails() async throws {
        let prs = [Closed(1, time("2026-12-22T08:00:00Z")), Closed(2, time("2026-12-23T08:00:00Z"), repo: "c/d")]
        serveClosed(prs, brokenOwners: ["c"])
        var w = MergeWeek()
        await #expect(throws: FetchError.http(502)) { try await gitea().refresh(&w, everything, now: now, zone: berlin) }
        serveClosed(prs)
        try await gitea().refresh(&w, everything, now: now + 60, zone: berlin)
        #expect(w.list.map(\.number).sorted() == [1, 2])
    }

    /// Otherwise the next time would miss what was in the failed request.
    @Test func failingChangesNothing() async throws {
        serveClosed([Closed(1, time("2026-12-22T08:00:00Z"))])
        var w = MergeWeek()
        try await gitea().refresh(&w, everything, now: now, zone: berlin)
        serveClosed([], brokenFrom: 0)
        await #expect(throws: FetchError.http(502)) { try await gitea().refresh(&w, everything, now: now + 7200, zone: berlin) }
        #expect(w.list.map(\.number) == [1])
        serveClosed([])
        try await gitea().refresh(&w, everything, now: now + 7300, zone: berlin)
        #expect(try since(0) == now - 3600)
    }

    @Test func hiddenOnesDoNotCount() async throws {
        serveClosed([Closed(1, time("2026-12-23T08:00:00Z")), Closed(2, time("2026-12-23T08:00:00Z"), repo: "c/d")])
        var w = MergeWeek()
        try await gitea().refresh(&w, everything, now: now, zone: berlin)
        #expect(without("c/d").visible(w.list).perDay(until: now, zone: berlin).last?.count == 1)
    }
} }
