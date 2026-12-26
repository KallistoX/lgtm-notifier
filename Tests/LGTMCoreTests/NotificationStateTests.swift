import Foundation
import Testing
@testable import LGTMCore

private let start = Date(timeIntervalSince1970: 1_798_027_200)
private let green = [("ci", "success")], red = [("ci", "failure")], running = [("ci", "pending")]

private func pr(_ n: Int = 1, _ checks: [(String, String)] = green, repo: String = "a/b", sha: String = "s1", labels: [String] = [], age: TimeInterval = 86400,
                protection: BranchProtection? = .unprotected, extra: String = "") -> Pull {
    let l = labels.map { #"{"name":"\#($0)"}"# }.joined(separator: ","), mergedAt = (start - age).formatted(.iso8601)
    let json = """
    {"number":\(n),"title":"fix: t\(n)","body":null,"html_url":"https://git.test/\(n)","created_at":"\(mergedAt)","updated_at":"\(mergedAt)","mergeable":true,
     "labels":[\(l)],"user":{"login":"a"},"head":{"sha":"\(sha)","ref":"b"},"base":{"ref":"main"}\(extra)}
    """
    return Pull(repo: repo, pr: try! giteaDecoder().decode(PullRequest.self, from: Data(json.utf8)),
                   checks: checks.map { Check(context: $0.0, status: $0.1, description: nil) }, files: nil, protection: protection)
}

/// A notifier whose clock is moved by hand.
private struct Run {
    var m = NotificationState()
    var settings: NotificationChoice = { var a = NotificationChoice(); a.isOn = true; return a }()
    var levels = RepoLevels(server: "git.test")
    var automatic: Set<String> = []
    var complete: Set<String> = ["a/b"], mergeable: Set<String>?
    var clock = start
    /// Does the relay accept?
    var accepts = true
    private(set) var lookAgain: Date?

    /// The next look, `after` seconds later. Returns what would be sent, such as "ready a/b#1".
    @discardableResult mutating func look(_ v: [Pull], after: TimeInterval = 60, missing: [String] = [], skipped: Set<String> = [], closed: Set<String> = [], aside: Set<String> = []) -> [String] {
        clock += after
        let s = Overview(pulls: v, notLoaded: missing, leftOut: skipped, onRequest: aside, completeRepos: complete, mergeableRepos: mergeable ?? complete, closed: closed)
        let e = m.compare(s, settings, .sample, levels, automatic: automatic, now: clock)
        lookAgain = e.lookAgain
        if accepts { for x in e.due { m.accepted(x) } }
        // Every state has to survive a restart.
        let restored = NotificationState.read(try! m.encoded())
        #expect(restored == m)
        m = restored
        return e.due.map { "\($0.reason.rawValue) \($0.id)" }.sorted()
    }
    mutating func choose(_ a: Reason, _ change: (inout ReasonChoice) -> Void) { change(&settings[a.rawValue, .sample]) }
    mutating func allReasons() { for a in [Reason.new, .ready, .red] { choose(a) { $0.isOn = true } } }
    /// Has been going for a while.
    init(_ v: [Pull] = [pr(1, running)]) { look(v) }
}

@Suite struct NotificationStateTests {
    // MARK: Ready, red, new

    @Test func readyExactlyOnce() {
        var l = Run()
        #expect(l.look([pr()]) == ["ready a/b#1"])
        #expect(l.look([pr()]) == [] && l.look([pr(1, running)]) == [] && l.look([pr()]) == [])
        // A new commit counts again.
        #expect(l.look([pr(1, running, sha: "s2")]) == [])
        #expect(l.look([pr(sha: "s2")]) == ["ready a/b#1"])
    }
    @Test func everythingIsKnownAtTheFirstLook() {
        var l = Run([pr(1), pr(2, red), pr(3, running)])
        l.allReasons()
        l.m = NotificationState()
        #expect(l.look([pr(1), pr(2, red), pr(3, running)]) == [])
        #expect(l.look([pr(1), pr(2, red), pr(3)]) == ["ready a/b#3"])
    }
    @Test func redAndGreenAgain() {
        var l = Run()
        #expect(l.look([pr()]) == ["ready a/b#1"])
        #expect(l.look([pr(1, red)]) == [])
        #expect(l.look([pr()]) == ["ready a/b#1"])
        // Also one that was ready at the first look.
        var s = Run([pr()])
        s.look([pr(1, red)])
        #expect(s.look([pr()]) == ["ready a/b#1"])
    }
    @Test func redOncePerCommit() {
        var l = Run()
        l.choose(.red) { $0.isOn = true }
        #expect(l.look([pr(1, running)]) == [])
        #expect(l.look([pr(1, red)]) == ["red a/b#1"])
        l.look([pr(1, running)])
        #expect(l.look([pr(1, red)]) == [])
        #expect(l.look([pr(1, red, sha: "s2")]) == ["red a/b#1"])
    }
    @Test func newOncePerPull() {
        var l = Run()
        l.choose(.new) { $0.isOn = true }
        #expect(l.look([pr(1, running)]) == [])
        #expect(l.look([pr(1, running), pr(2, running, age: 0)]) == ["new a/b#2"])
        #expect(l.look([pr(1, running), pr(2, running, sha: "s2", age: 0)]) == [])
    }
    /// By default only "ready" is on.
    @Test func onlyWhatIsChosen() {
        var l = Run()
        #expect(l.look([pr(1, red), pr(2, running, age: 0)]) == [])
        l.choose(.ready) { $0.isOn = false }
        #expect(l.look([pr()]) == [])
    }
    @Test func mergesOnItsOwn() {
        var l = Run([pr(1, running, labels: ["auto"])])
        l.automatic = ["auto"]
        l.look([pr(1, running, labels: ["auto"])])
        #expect(l.look([pr(labels: ["auto"])]) == [])
        // The label is gone, now it does wait for someone.
        #expect(l.look([pr()]) == ["ready a/b#1"])
    }
    @Test func labelNoLongerMeansAutomatic() {
        var l = Run([pr(1, running, labels: ["auto"]), pr(2, running, labels: ["auto"])])
        l.automatic = ["auto"]
        l.look([pr(1, labels: ["auto"]), pr(2, running, labels: ["auto"])])
        l.automatic = []
        #expect(l.look([pr(1, labels: ["auto"]), pr(2, running, labels: ["auto"])]) == [])
        #expect(l.look([pr(1, labels: ["auto"]), pr(2, labels: ["auto"])]) == ["ready a/b#2"])
    }
    /// Rules that cannot be read right now make nothing ready, and are no reason to forget anything.
    @Test func unknownRules() {
        var l = Run()
        #expect(l.look([pr(protection: nil)]) == [])
        #expect(l.look([pr()]) == ["ready a/b#1"])
        #expect(l.look([pr(protection: nil)]) == [] && l.look([pr()]) == [])
        // A running delay keeps running.
        l.choose(.ready) { $0.delay = 5 }
        l.look([pr(1, running, sha: "s2")]); l.look([pr(sha: "s2")]); l.look([pr(sha: "s2", protection: nil)], after: 200)
        #expect(l.look([pr(sha: "s2")], after: 100) == ["ready a/b#1"])
        l.choose(.ready) { $0.delay = 0 }
        // Red is red even without rules.
        l.look([pr(1, red, sha: "s2", protection: nil)])
        #expect(l.look([pr(sha: "s2")]) == ["ready a/b#1"])
    }
    @Test func draftBecomesReady() {
        var l = Run([pr(extra: #","draft":true"#)])
        #expect(l.look([pr(extra: #","draft":true"#)]) == [])
        #expect(l.look([pr()]) == ["ready a/b#1"])
    }

    // MARK: Time

    @Test func freshCommitWaitsBriefly() {
        var l = Run()
        #expect(l.look([pr(sha: "s2")]) == [])
        #expect(l.lookAgain == l.clock + 20)
        #expect(l.look([pr(sha: "s2")], after: 19) == [])
        #expect(l.look([pr(sha: "s2")], after: 1) == ["ready a/b#1"] && l.lookAgain == nil)
        // Meanwhile the checks arrived.
        l.look([pr(sha: "s3")])
        #expect(l.look([pr(1, running, sha: "s3")], after: 20) == [] && l.lookAgain == nil)
    }
    @Test func delay() {
        var l = Run()
        l.choose(.ready) { $0.delay = 5 }
        #expect(l.look([pr()]) == [])
        let dueAt = l.clock + 300
        #expect(l.lookAgain == dueAt)
        #expect(l.look([pr()], after: 299) == [] && l.lookAgain == dueAt)
        #expect(l.look([pr()], after: 1) == ["ready a/b#1"])
    }
    @Test func settlesDuringTheDelay() {
        var l = Run()
        l.choose(.ready) { $0.delay = 5 }
        l.look([pr()])
        #expect(l.look([pr(1, running)]) == [])
        // After that it starts over.
        #expect(l.look([pr()], after: 600) == [])
        #expect(l.look([], after: 600) == [] && l.m.pulls.isEmpty)
    }
    @Test func reasonTurnedOffDuringTheDelay() {
        var l = Run()
        l.choose(.ready) { $0.delay = 5 }
        l.look([pr()])
        l.choose(.ready) { $0.isOn = false }
        l.look([pr()])
        l.choose(.ready) { $0.isOn = true }
        #expect(l.look([pr()], after: 600) == [] && l.look([pr()], after: 600) == [])
    }

    // MARK: Handing over

    @Test func comesBackUntilAccepted() {
        var l = Run()
        l.accepts = false
        #expect(l.look([pr()]) == ["ready a/b#1"] && l.look([pr()]) == ["ready a/b#1"])
        // Once it no longer applies, it stops coming.
        #expect(l.look([pr(1, running)]) == [])
        l.accepts = true
        #expect(l.look([pr()]) == ["ready a/b#1"] && l.look([pr()]) == [])
    }
    @Test func droppedStaysQuiet() throws {
        var m = NotificationState()
        let l = Run()
        func loaded(_ v: Pull) -> Overview { Overview(pulls: [v], notLoaded: [], completeRepos: ["a/b"], mergeableRepos: ["a/b"]) }
        func compared(_ v: Pull, _ t: TimeInterval) -> [DueNotification] { m.compare(loaded(v), l.settings, .sample, l.levels, automatic: [], now: start + t).due }
        #expect(compared(pr(1, running), 0) == [])
        let x = try #require(compared(pr(), 60).first)
        m.dropped(x)
        #expect(compared(pr(), 120) == [])
        // A late answer about the old commit changes nothing for the new one.
        _ = compared(pr(sha: "s2"), 180)
        m.accepted(x)
        #expect(compared(pr(sha: "s2"), 240).count == 1)
    }
    @Test func contentForTheApp() throws {
        var m = NotificationState()
        let l = Run(), s = try #require(Server(input: "git.test:8443"))
        for (v, t) in [(pr(1, running), 0.0), (pr(), 60)] {
            let e = m.compare(Overview(pulls: [v], notLoaded: [], completeRepos: ["a/b"], mergeableRepos: ["a/b"]), l.settings, .sample, l.levels, automatic: [], now: start + t)
            guard t > 0 else { continue }
            guard case .item(let target, let reason, let title, let status) = try #require(e.due.first).content(s) else { Issue.record("not a pull request"); return }
            #expect(target == NotificationTarget(server: "git.test:8443", repo: "a/b", number: 1, kind: .pull) && reason == "ready" && title == v.pr.shortTitle && status == .green)
        }
    }

    // MARK: No flood

    @Test func offAndOnAgain() {
        var l = Run([pr(1, running), pr(2, running)])
        l.settings.isOn = false
        #expect(l.look([pr(1), pr(2, running)]) == [] && l.m == NotificationState())
        l.settings.isOn = true
        #expect(l.look([pr(1), pr(2, running)]) == [])
        #expect(l.look([pr(1), pr(2)]) == ["ready a/b#2"])
    }
    @Test func reasonAdded() {
        var l = Run([pr(1, red), pr(2, running)])
        l.choose(.red) { $0.isOn = true }; l.choose(.new) { $0.isOn = true }
        #expect(l.look([pr(1, red), pr(2, running)]) == [] && l.look([pr(1, red), pr(2, running)]) == [])
        #expect(l.look([pr(1, red), pr(2, red)]) == ["red a/b#2"])
    }
    @Test func labelsInTheSettings() {
        var l = Run([pr(1, running, labels: ["x"]), pr(2, running), pr(3, running)])
        l.choose(.ready) { $0.labels = LabelFilter(kind: .only, labels: ["x"]) }
        #expect(l.look([pr(1, labels: ["x"]), pr(2), pr(3)]) == ["ready a/b#1"])
        // The pull request got the label, that is news.
        #expect(l.look([pr(1, labels: ["x"]), pr(2, labels: ["x"]), pr(3)]) == ["ready a/b#2"])
        // Only the filter is gone.
        l.choose(.ready) { $0.labels = LabelFilter() }
        #expect(l.look([pr(1, labels: ["x"]), pr(2, labels: ["x"]), pr(3)]) == [])
    }
    @Test func repoShownAgain() {
        var l = Run([pr(1, running)])
        l.levels.set("a/b", .hidden); l.complete = []; l.mergeable = ["a/b"]
        #expect(l.look([]) == [] && l.m.pulls.count == 1)
        l.levels.set("a/b", .all); l.complete = ["a/b"]
        l.allReasons()
        #expect(l.look([pr(1), pr(2, red, age: 0), pr(3, running)]) == [])
        #expect(l.look([pr(1), pr(2, red, age: 0), pr(3)]) == ["ready a/b#3"])
    }
    @Test func hiddenButWanted() {
        var l = Run([])
        l.levels.set("a/b", .hidden); l.complete = []; l.mergeable = ["a/b"]
        l.look([])
        l.settings.evenIfHidden = ["a/b"]; l.complete = ["a/b"]
        #expect(l.look([pr(1), pr(2, running)]) == [])
        #expect(l.look([pr(1), pr(2)]) == ["ready a/b#2"])
        // Without the exception it stays silent, even if the list still names the pull request.
        l.settings.evenIfHidden = []
        #expect(l.look([pr(1, running, sha: "s2")]) == [] && l.look([pr(1, sha: "s2")]) == [])
    }
    /// From "only what concerns me" to "all".
    @Test func levelWidened() {
        var l = Run([])
        l.allReasons()
        l.levels.set("a/b", .mine)
        l.look([pr(1, running)], skipped: ["a/b#2", "a/b#3"])
        #expect(l.look([pr(1)], skipped: ["a/b#2", "a/b#3"]) == ["ready a/b#1"])
        l.levels.set("a/b", .all)
        // The brand-new one is still new.
        #expect(l.look([pr(1), pr(2), pr(3, running), pr(4, running, age: -170)]) == ["new a/b#4"])
        #expect(l.look([pr(1), pr(2), pr(3), pr(4, running, age: -170)]) == ["ready a/b#3"])
        // And back and forth once more: what we already knew is not new either.
        l.levels.set("a/b", .mine)
        l.look([pr(1)], skipped: ["a/b#2", "a/b#3", "a/b#4"])
        l.levels.set("a/b", .all)
        #expect(l.look([pr(1), pr(2, red), pr(3), pr(4, running, age: -170)]) == [])
    }
    /// With "only what concerns me", an old pull request gets assigned to me.
    @Test func concernsMeNow() {
        var l = Run([])
        l.mergeable = []
        l.look([], skipped: ["a/b#1"])
        l.look([pr()])
        #expect(l.look([pr()]) == ["ready a/b#1"])
    }
    @Test func newRepo() {
        var l = Run([])
        l.allReasons()
        l.complete = ["a/b", "c/d"]
        // Invited to an old repository, and to one that was just created.
        #expect(l.look([pr(1, repo: "c/d")]) == [])
        l.complete.insert("e/f")
        #expect(l.look([pr(1, repo: "c/d"), pr(1, running, repo: "e/f", age: -100)]) == ["new e/f#1"])
    }

    // MARK: Not everything loaded

    /// What was missing at the first look is not new at the second.
    @Test(arguments: ["a", "a/b", "a/b#1"]) func notLoadedAtFirst(what: String) {
        var l = Run([])
        l.m = NotificationState()
        l.allReasons()
        l.look([], missing: [what])
        l.look([], missing: [what])
        // The outage can shrink before it is over.
        l.look([], missing: ["a/b#1"])
        #expect(l.look([pr()]) == [] && l.look([pr()]) == [])
        #expect(l.look([pr(1, running, sha: "s2")]) == [] && l.look([pr(1, sha: "s2")]) == ["ready a/b#1"])
    }
    /// The same with "only what concerns me", where the age of the pull request does not help.
    @Test func notLoadedAtFirstAndOnlyMine() {
        var l = Run([])
        l.m = NotificationState(); l.mergeable = []
        l.look([], missing: ["a"])
        l.look([], missing: ["a/b#1"])
        #expect(l.look([pr()]) == [] && l.look([pr()]) == [])
    }
    @Test(arguments: ["a", "a/b", "a/b#1"]) func notLoadedInBetween(what: String) {
        var l = Run([pr(1), pr(2, running)])
        l.allReasons()
        l.look([pr(1), pr(2, running)])
        #expect(l.look([], missing: [what, "a/b#2"]) == [] && l.m.pulls.count == 2)
        // What happened meanwhile follows. What was already known does not.
        #expect(l.look([pr(1), pr(2)]) == ["ready a/b#2"])
    }
    @Test func widenedButNotLoaded() {
        var l = Run([])
        l.levels.set("a/b", .mine)
        l.look([], skipped: ["a/b#1", "a/b#2"])
        l.levels.set("a/b", .all)
        #expect(l.look([pr(2)], missing: ["a/b#1"]) == [])
        #expect(l.look([pr(1), pr(2)]) == [] && l.look([pr(1), pr(2)]) == [])
        // The same if the whole repository is missing during the switch.
        l.levels.set("a/b", .mine)
        l.look([], skipped: ["a/b#1", "a/b#2", "a/b#3"])
        l.levels.set("a/b", .all)
        l.look([], missing: ["a/b"])
        #expect(l.look([pr(1), pr(2), pr(3)]) == [] && l.look([pr(1), pr(2), pr(3)]) == [])
    }
    /// What becomes ready at the very moment someone adds the whole repository does not get lost.
    @Test func widenedAndReadyAtOnce() {
        var l = Run([])
        l.levels.set("a/b", .mine)
        l.look([pr(1, running)])
        l.levels.set("a/b", .all)
        #expect(l.look([pr()]) == ["ready a/b#1"])
    }

    // MARK: Settings from the app

    @Test func storedSettingsApplyTheSame() {
        var a = NotificationChoice(), s = RepoLevels(server: "git.test")
        a["red", .sample] = ReasonChoice(isOn: true, labels: LabelFilter(kind: .only, labels: ["x"]), delay: 5)
        a.evenIfHidden = ["a/b"]
        s.set("a/b", .hidden); s.set("c/d", .mine); s.set("e/f", .all)
        let w = SenderChoice(a, s, AutomaticLabels(server: "git.test", labels: ["auto"]))
        // The main switch is not part of it. If there are settings, notifications are on.
        a.isOn = true
        #expect(w.settings == a && w.levels.chosenLevels == s.chosenLevels)

        var m = NotificationState()
        func look(_ v: [Pull], _ t: TimeInterval) -> [String] {
            m.compare(Overview(pulls: v, notLoaded: [], completeRepos: ["a/b"], mergeableRepos: ["a/b"]), w, .sample, now: start + t).due.map { "\($0.reason.rawValue) \($0.id)" }
        }
        #expect(look([pr(1, running), pr(2, running, labels: ["auto"]), pr(3, running, labels: ["x"])], 0) == [])
        #expect(look([pr(1), pr(2, labels: ["auto"]), pr(3, red, labels: ["x"])], 60) == ["ready a/b#1"])
        #expect(look([pr(1), pr(2, labels: ["auto"]), pr(3, red, labels: ["x"])], 360) == ["ready a/b#1", "red a/b#3"])
    }

    // MARK: Forgetting

    @Test func closedMeansForgotten() {
        var l = Run([pr(1), pr(2, running)])
        l.look([pr(2, running)])
        #expect(l.m.pulls.keys.sorted() == ["a/b#2"])
        l.complete = []
        l.look([], closed: ["a/b#2"])
        #expect(l.m.pulls.isEmpty)
    }
    @Test func doesNotForgetTooSoon() {
        var l = Run([pr(1)])
        l.look([], skipped: ["a/b#1"])
        l.complete = []
        l.look([])
        #expect(l.m.pulls.count == 1)
        l.look([], after: 30 * 86400)
        #expect(l.m.pulls.isEmpty)
    }
    @Test func asideReportsNothing() {
        var l = Run()
        #expect(l.look([pr()], aside: ["a/b#1"]) == [])
    }
    @Test func unreadableMeansStartingOver() {
        #expect(NotificationState.read(nil) == NotificationState() && NotificationState.read(Data("{".utf8)) == NotificationState() && NotificationState.read(Data(#"{"pulls":{}}"#.utf8)) == NotificationState())
    }
}
