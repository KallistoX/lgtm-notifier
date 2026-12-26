import Foundation
import Testing
@testable import LGTMCore

private let berlin = TimeZone(identifier: "Europe/Berlin")!
private func at(_ s: String) -> Date { try! Date(s, strategy: .iso8601) }
private let now = at("2026-12-23T12:00:00Z")
private let rules = BranchProtection(enableStatusCheck: true, statusCheckContexts: ["ci"])

private func pull(_ checks: [(String, String, String)], number: Int = 1, label: String = "", protection: BranchProtection? = rules) throws -> Pull {
    let pr = try giteaDecoder().decode(PullRequest.self, from: Data("""
    {"number":\(number),"title":"t","html_url":"https://x.test/1","created_at":"2026-12-20T10:00:00Z","updated_at":"2026-12-20T10:00:00Z",
     "user":{"login":"a"},"head":{"sha":"abc","ref":"b"},"base":{"ref":"main"},"mergeable":true,"labels":[\(label)]}
    """.utf8))
    return Pull(repo: "a/b", pr: pr, checks: checks.map { Check(context: $0.0, status: $0.1, description: $0.2) }, files: [], protection: protection)
}
private let green = ("ci", "success", "")

/// Checks that wait for a date. Gitea has no state for that, it is only in the text.
@Suite struct DueDateTests {
    @Test(arguments: [
        ("waiting until 2026-12-28 02:08 UTC", "2026-12-28T02:08:00Z"),
        ("Merge after 2026-12-28T02:08:30Z", "2026-12-28T02:08:00Z"),
        ("soak until 2026-12-28 03:08+01:00.", "2026-12-28T02:08:00Z"),
        ("until 2026-12-28T03:08:00.123+0100", "2026-12-28T02:08:00Z"),
        // Without a time zone we assume UTC.
        ("until 2026-12-28 02:08", "2026-12-28T02:08:00Z"),
        ("not before 2026-12-28", "2026-12-28T00:00:00Z"),
    ])
    func readsTheDate(_ text: String, _ end: String) { #expect(DueDate.parse(text)?.end == at(end)) }

    @Test(arguments: ["", "In progress", "Successful in 31s", "v2026.12.28", "2026-13-28", "2026-02-30", "12026-12-28", "2026-12-281", "2026-12-28 27:08"])
    func withoutAUsableDate(_ text: String) { #expect(DueDate.parse(text) == nil) }

    @Test func showsLocalTimeAndLeavesTheRest() {
        func display(_ d: String, _ status: String = "pending", _ language: String = "de_DE") -> String? {
            Check(context: "x", status: status, description: d).display(berlin, Locale(identifier: language))
        }
        // The rest is someone else's text and stays. iOS writes the date the way the iPhone usually does.
        #expect(display("waiting until 2026-12-28 02:08 UTC", "pending", "en_GB") == "waiting until Mon 28 Dec at 03:08")
        #expect(display("free from 2026-12-28, then on", "pending", "en_GB") == "free from Mon 28 Dec, then on")
        #expect(display("waiting until 2026-12-28 02:08 UTC") == "waiting until Mo. 28. Dez., 03:08")
        #expect(display("free from 2026-12-28, then on") == "free from Mo. 28. Dez., then on")
        #expect(display("In progress") == "In progress")
        // Finished checks keep their text.
        #expect(display("As of 2026-12-28 02:08 UTC", "success") == "As of 2026-12-28 02:08 UTC")
        #expect(display("") == nil)
    }

    @Test func onlyADateLeftMeansScheduled() throws {
        // The name of the check does not matter.
        for name in ["waiting-period", "soak-time"] {
            let v = try pull([green, (name, "pending", "until 2026-12-28 02:08 UTC")])
            #expect(v.group(automatic: [], now: now) == .scheduled)
            #expect(v.standing(automatic: [], now: now) == .waitsUntil(try #require(v.waitsUntil(now)), protected: false))
            #expect(v.obstacle != nil)
        }
    }

    @Test func somethingRunningAlongsideCounts() throws {
        let timeout = ("deadline", "pending", "until 2026-12-28 02:08 UTC")
        let v = try pull([("ci", "pending", "In progress"), timeout])
        #expect(v.group(automatic: [], now: now) == .waitingForChecks)
        #expect(v.standing(automatic: [], now: now) == .checkRunning("ci"))
        // A required check has not reported at all yet.
        let missing = try pull([timeout])
        #expect(missing.group(automatic: [], now: now) == .waitingForChecks)
        #expect(missing.standing(automatic: [], now: now) == .checkMissing("ci"))
        #expect(try pull([green, timeout, ("x", "warning", "since 2026-12-28")]).group(automatic: [], now: now) == .waitingForChecks)
    }

    @Test func onceItHasPassedItIsANormalCheckAgain() throws {
        let v = try pull([green, ("deadline", "pending", "until 2026-12-23 11:59 UTC")])
        #expect(v.group(automatic: [], now: now) == .waitingForChecks)
        #expect(v.stillWaiting(now))
    }

    @Test func redDraftProtectionAndLabelComeFirst() throws {
        let timeout = ("deadline", "pending", "until 2026-12-28 02:08 UTC")
        #expect(try pull([("ci", "failure", ""), timeout]).group(automatic: [], now: now) == .needsWork)
        #expect(try pull([green, timeout], protection: nil).group(automatic: [], now: now) == .waitingForChecks)
        #expect(try pull([green, timeout], label: #"{"name":"bot"}"#).group(automatic: ["bot"], now: now) == .automatic)
    }

    @Test func thePullWaitsForTheLatestDate() throws {
        let v = try pull([green, ("a", "pending", "until 2026-12-24"), ("b", "pending", "until 2026-12-28")])
        #expect(v.waitsUntil(now)?.end == at("2026-12-28T00:00:00Z"))
    }

    @Test func scheduledOnesAreSortedByDate() throws {
        let all = try [(1, "2026-12-28"), (2, "2026-12-24"), (3, "2026-12-26")].map { try pull([green, ("f", "pending", "until \($0.1)")], number: $0.0) }
        #expect(PullGroup.scheduled.sorted(all, now).map(\.pr.number) == [2, 3, 1])
        // Otherwise, at the same age, as before.
        #expect(PullGroup.waitingForChecks.sorted(all, now).map(\.pr.number) == [3, 2, 1])
    }

    /// Otherwise "Scheduled" would be empty in the sample after a few days.
    @Test func dueDatesInTheSampleMoveAlong() async throws {
        func scheduledOnes(_ days: Double) async throws -> [Date] {
            let day = SampleSource.recorded.addingTimeInterval(days * 86400)
            return try await SampleSource(now: day).load().pulls.filter { $0.group(automatic: [], now: day) == .scheduled }
                .compactMap { $0.waitsUntil(day)?.end }.sorted()
        }
        let start = try await scheduledOnes(0)
        #expect(start.count > 1)
        #expect(try await scheduledOnes(400) == start.map { $0.addingTimeInterval(400 * 86400) })
        // A wrong clock does not push anything back.
        #expect(try await scheduledOnes(-3) == start)
    }

    /// Renovate's own check names no date. Its name can be configured there, the text cannot.
    @Test func renovatesMinimumAgeIsScheduledWithoutADate() throws {
        let text = "Updates have not met minimum release age requirement"
        for name in ["renovate/stability-days", "bot/age"] {
            let v = try pull([green, (name, "pending", text)])
            #expect(v.group(automatic: [], now: now) == .scheduled)
            #expect(v.standing(automatic: [], now: now) == .minimumAge(protected: false))
            #expect(v.obstacle == .minimumAge(protected: false))
            // That takes days, nobody sits there waiting for it.
            #expect(!v.stillWaiting(now))
        }
        let age = ("renovate/stability-days", "pending", text)
        #expect(try pull([("ci", "pending", "In progress"), age]).standing(automatic: [], now: now) == .checkRunning("ci"))
        #expect(try pull([age]).group(automatic: [], now: now) == .waitingForChecks)
        #expect(try pull([green, ("renovate/stability-days", "pending", "")]).group(automatic: [], now: now) == .waitingForChecks)
        #expect(try pull([green, ("renovate/stability-days", "success", "Updates have met minimum release age requirement")])
            .group(automatic: [], now: now) == .waitingForYou)
    }

    @Test func thoseWithoutADateAreLast() throws {
        let age = ("renovate/stability-days", "pending", "Updates have not met minimum release age requirement")
        let timeout = ("deadline", "pending", "until 2026-12-28 02:08 UTC")
        let onlyOldOnes = try pull([green, age], number: 1), both = try pull([green, age, timeout], number: 2)
        let date = try pull([green, timeout], number: 3)
        // Nobody knows when the age is reached. Then the known date would be a false promise, too.
        #expect(both.waitsUntil(now) == nil && both.group(automatic: [], now: now) == .scheduled)
        #expect(both.standing(automatic: [], now: now) == .minimumAge(protected: false))
        #expect(PullGroup.scheduled.sorted([onlyOldOnes, both, date], now).map(\.pr.number) == [3, 1, 2])
    }
}
