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

/// Only how the state gets stored and passed on. When there is a notification is in `cases/notifying/`.
@Suite struct NotificationStateTests {
    @Test func contentForTheApp() throws {
        var m = NotificationState()
        let w = SenderChoice(NotificationChoice(), RepoLevels(server: "git.test"), AutomaticLabels(server: "git.test")), s = try #require(Server(input: "git.test:8443"))
        for (v, t) in [(pr(1, running), 0.0), (pr(), 60)] {
            let e = m.compare(Overview(pulls: [v], notLoaded: [], completeRepos: ["a/b"], mergeableRepos: ["a/b"]), w, .sample, now: start + t)
            guard t > 0 else { continue }
            guard case .item(let target, let reason, let title, let status) = try #require(e.due.first).content(s) else { Issue.record("not a pull request"); return }
            #expect(target == NotificationTarget(server: "git.test:8443", repo: "a/b", number: 1, kind: .pull) && reason == "ready" && title == v.pr.shortTitle && status == .green)
        }
    }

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
    @Test func unreadableMeansStartingOver() {
        #expect(NotificationState.read(nil) == NotificationState() && NotificationState.read(Data("{".utf8)) == NotificationState() && NotificationState.read(Data(#"{"pulls":{}}"#.utf8)) == NotificationState())
    }
}
