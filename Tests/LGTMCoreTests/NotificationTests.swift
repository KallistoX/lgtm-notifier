import Foundation
import Testing
@testable import LGTMCore

private func pull(_ number: Int = 12, repo: String = "example/infra", title: String = "feat: Rainfall", text: String = "",
                     addition: String = "", checks: [(String, String)] = [("test", "success")],
                     protection: BranchProtection? = .unprotected, files: [ChangedFile]? = nil) throws -> Pull {
    let body = String(decoding: try JSONEncoder().encode(text), as: UTF8.self)
    let pr = try giteaDecoder().decode(PullRequest.self, from: Data("""
    {"number":\(number),"title":"\(title)","body":\(body),"html_url":"https://x.test/1","created_at":"2026-12-20T10:00:00Z",
     "updated_at":"2026-12-20T10:00:00Z","user":{"login":"a"},"head":{"sha":"abc","ref":"b"},"base":{"ref":"main"}\(addition)}
    """.utf8))
    return Pull(repo: repo, pr: pr, checks: checks.map { Check(context: $0.0, status: $0.1, description: nil) },
                   files: files, protection: protection)
}

struct ReasonTests {
    @Test func readyExactlyWhenTheButtonIsThere() async throws {
        #expect(try pull().reason == .ready)
        #expect(try pull(checks: []).reason == .ready)
        for v in try await SampleSource().load().pulls { #expect((v.reason == .ready) == (v.obstacle == nil)) }
    }
    @Test func red() throws {
        #expect(try pull(checks: [("test", "failure"), ("lint", "success")]).reason == .red)
        #expect(try pull(addition: #","state":"closed""#, checks: [("test", "failure")]).reason == nil)
    }
    @Test func neverReady() throws {
        #expect(try pull(addition: #","draft":true"#).reason == nil)
        #expect(try pull(addition: #","mergeable":false"#).reason == nil)
        #expect(try pull(addition: #","merged":true"#).reason == nil)
        #expect(try pull(checks: [("test", "pending")]).reason == nil)
        #expect(try pull(checks: [("test", "warning")]).reason == nil)
        #expect(try pull(protection: nil).reason == nil)
        #expect(try pull(protection: BranchProtection(protectedFilePatterns: "a/**"),
                            files: [ChangedFile(filename: "a/b", status: "changed", additions: 1, deletions: 0)]).reason == nil)
    }
    /// The button is there, so the pull request is waiting, too.
    @Test func protectedWithOverrideIsReady() throws {
        #expect(try pull(protection: BranchProtection(protectedFilePatterns: "a/**", blockAdminMergeOverride: false),
                            files: [ChangedFile(filename: "a/b", status: "changed", additions: 1, deletions: 0)]).reason == .ready)
    }
}

struct NotificationTextTests {
    private let renovate = """
    | Package | Change |
    |---|---|
    | traefik | `3.6.2` → `3.7.0` |
    """

    @Test func everyDetail() throws {
        let v = try pull(text: renovate)
        func t(_ detail: NotificationDetail) -> NotificationText { NotificationText(.ready, for: v, detail: detail) }
        #expect(t(.neutral) == .neutral(.ready))
        #expect(t(.number) == .number(.ready, 12))
        #expect(t(.title) == .title(.ready, "#12 traefik 3.6.2 → 3.7.0"))
        #expect(t(.everything) == .everything(.ready, "#12 traefik 3.6.2 → 3.7.0", repo: "infra", .green))
    }
    @Test func everyReasonInEveryDetail() {
        let b = Subject(repo: "example/infra", number: 12, title: "Rainfall")
        for a in Reason.allCases {
            #expect(NotificationText(a, b, detail: .neutral) == .neutral(a))
            #expect(NotificationText(a, b, detail: .number) == .number(a, 12))
            #expect(NotificationText(a, b, detail: .title) == .title(a, "#12 Rainfall"))
            #expect(NotificationText(a, b, detail: .everything) == .everything(a, "#12 Rainfall", repo: "infra", nil))
        }
    }
    /// The default must not tell Apple anything: It only knows the reason, so the sentence cannot say more either.
    @Test func neutralRevealsNothing() async throws {
        for v in try await SampleSource().load().pulls {
            for a in Reason.allCases { #expect(NotificationText(a, for: v, detail: .neutral) == .neutral(a)) }
        }
    }
    @Test func neutralIfTheDetailIsMissingOrUnknown() {
        #expect(NotificationDetail(stored: nil) == .neutral)
        #expect(NotificationDetail(stored: "hologram") == .neutral)
        #expect(NotificationDetail(stored: "alles") == .everything)
        #expect(NotificationChoice().detail == .neutral)
    }
    @Test func checksOnlyForAMatchingReason() throws {
        func standing(_ a: Reason, _ checks: [(String, String)]) throws -> ChecksSummary? {
            guard case .everything(a, "#12 Rainfall", repo: "infra", let l) = NotificationText(a, for: try pull(checks: checks), detail: .everything)
            else { Issue.record("other text"); return nil }
            return l
        }
        let red = [("test / a (pull_request)", "failure")]
        #expect(try standing(.red, red) == .checkFailed("test / a"))
        #expect(try standing(.red, [("a", "failure"), ("b", "error")]) == .checksFailed(2))
        #expect(try standing(.ready, []) == .noChecks)
        // Never call something green that is not.
        #expect(try standing(.ready, [("a", "skipped")]) == .allSkipped)
        #expect(try standing(.ready, red) == nil)
        #expect(try standing(.new, red) == nil)
    }
    @Test func severalBumpsAreNamedLikeThePull() throws {
        let v = try pull(title: "chore(deps): update everything", text: renovate + "\n| redis | `7.0` → `8.0` |")
        #expect(NotificationText(.ready, for: v, detail: .title) == .title(.ready, "#12 update everything"))
    }
}

struct NotificationTargetTests {
    private func read(_ json: String) throws -> NotificationTarget? {
        NotificationTarget(try JSONSerialization.jsonObject(with: Data(json.utf8)) as! [AnyHashable: Any])
    }
    private func one(server: String = #""git.example.com""#, repo: String = #""a/b""#, number: String = "12",
                      kind: String = #""pull""#) throws -> NotificationTarget? {
        try read(#"{"aps":{},"lgtm":{"server":\#(server),"repo":\#(repo),"number":\#(number),"kind":\#(kind)}}"#)
    }

    @Test func pullAndIssue() throws {
        let m = try #require(try one())
        #expect(m.server == "git.example.com" && m.repo == "a/b" && m.number == 12 && m.kind == .pull)
        #expect(m.name == "b #12")
        #expect(try one(kind: #""issue""#)?.kind == .issue)
        #expect(try one(repo: #""a.b_c/D-1.nix""#)?.repo == "a.b_c/D-1.nix")
    }
    /// A new reason does not change how it opens.
    @Test func unknownAdditionsDoNoHarm() throws {
        #expect(try read(#"{"lgtm":{"server":"s","repo":"a/b","number":1,"kind":"pull","reason":"uncharted","x":[1]}}"#) != nil)
    }
    @Test func foreignInputIsRejected() throws {
        #expect(try read("{}") == nil)
        #expect(try read(#"{"lgtm":"a/b#1"}"#) == nil)
        #expect(try read(#"{"lgtm":{"repo":"a/b","number":1,"kind":"pull"}}"#) == nil)
        for kind in [#""wiki""#, "1", "null"] { #expect(try one(kind: kind) == nil) }
        for n in ["0", "-3", "1.5", #""12""#, "true", "null", "99999999999999999999"] { #expect(try one(number: n) == nil) }
        for r in ["", "b", "/b", "a/", "a/b/c", "../b", "a/..", "a/.", "a b/c", "a/b?x=1", "a/b#1", "a/b\\n", "ä/b"] {
            #expect(try one(repo: "\"\(r)\"") == nil, "\(r)")
        }
        for s in [#""""#, "7"] { #expect(try one(server: s) == nil) }
    }
    @Test func noCrashWithoutJSON() {
        #expect(NotificationTarget(["lgtm": Date.now]) == nil)
        #expect(NotificationTarget(["lgtm": ["server": Date.now]]) == nil)
    }
    @Test func onlyTheServerOfTheLogin() throws {
        let m = try #require(try one())
        #expect(m.belongs(to: "git.example.com"))
        #expect(m.belongs(to: "GIT.example.com"))
        #expect(!m.belongs(to: "git.example.org"))
        #expect(!m.belongs(to: nil))
    }
    /// The address comes from the server someone is signed in to, never from the notification.
    @Test func addressOfTheIssue() throws {
        let s = try #require(Server(input: "git.example.com:3000"))
        #expect(try one(kind: #""issue""#)?.issueURL(on: s)?.absoluteString == nil)
        #expect(try one(server: #""git.example.com:3000""#, kind: #""issue""#)?.issueURL(on: s)?.absoluteString
            == "https://git.example.com:3000/a/b/issues/12")
        #expect(try one(server: #""git.example.com:3000""#)?.issueURL(on: s) == nil)
    }
}

struct JumpDestinationTests {
    private func m(_ number: Int = 12, _ repo: String = "example/infra", server: String = "s", kind: NotificationTarget.Kind = .pull) -> NotificationTarget {
        NotificationTarget(server: server, repo: repo, number: number, kind: kind)
    }
    private func state(_ v: [Pull], missing: [String] = []) -> Overview { Overview(pulls: v, notLoaded: missing, completeRepos: ["example/infra", "example/other"]) }

    @Test func inTheList() throws {
        let s = state([try pull(12, repo: "example/other"), try pull(12)])
        #expect(m().destination(in: s, fresh: false) == .open("example/infra#12"))
        #expect(m().destination(in: s, fresh: true) == .open("example/infra#12"))
        // Gitea does not distinguish upper and lower case in names.
        #expect(m(12, "Example/Infra").destination(in: s, fresh: true) == .open("example/infra#12"))
    }
    @Test func anOldListSaysNothingAboutMissingOnes() throws {
        #expect(m().destination(in: state([]), fresh: false) == .wait)
        #expect(m().destination(in: state([], missing: ["example/infra"]), fresh: false) == .wait)
    }
    @Test func noLongerOpen() throws {
        #expect(m().destination(in: state([try pull(12, repo: "example/other"), try pull(13)]), fresh: true) == .noLongerOpen)
        #expect(m().destination(in: state([], missing: ["example/other", "example/infra#13"]), fresh: true) == .noLongerOpen)
    }
    @Test func notLoadedNeverMeansNoLongerOpen() {
        #expect(m().destination(in: state([], missing: ["example/infra"]), fresh: true) == .notLoaded)
        #expect(m().destination(in: state([], missing: ["example/infra#12"]), fresh: true) == .notLoaded)
        #expect(m(12, "Example/Infra").destination(in: state([], missing: ["example/infra"]), fresh: true) == .notLoaded)
    }

    /// Open, but not loaded because of the level of its repository: neither "no longer open" nor to be cleaned up.
    @Test func leftOutNeverMeansNoLongerOpen() {
        let s = Overview(pulls: [], notLoaded: [], leftOut: ["example/infra#12"], completeRepos: ["example/infra"])
        #expect(m().destination(in: s, fresh: true) == .wait)
        #expect(m(12, "Example/Infra").destination(in: s, fresh: true) == .wait)
        #expect(m(13).destination(in: s, fresh: true) == .noLongerOpen)
        let present = [12, 13].map { Delivered(id: "\($0)", at: .distantPast, target: m($0)) }
        #expect(s.obsolete(present, server: "s", loadStarted: .now) == ["13"])
        #expect(m(12, "Example/Infra").pullID == "Example/Infra#12")
    }

    /// A repository the app does not know completely: A missing pull request says nothing there. Only asking for that one counts.
    @Test func inAForeignRepoOnlyAskingCounts() {
        let present = [12, 13].map { Delivered(id: "\($0)", at: .distantPast, target: m($0, "Eva/Foreign")) }
        let s = Overview(pulls: [], notLoaded: [], completeRepos: ["example/infra"], closed: ["eva/foreign#13"])
        #expect(m(12, "Eva/Foreign").destination(in: s, fresh: true) == .wait)
        #expect(m(13, "Eva/Foreign").destination(in: s, fresh: true) == .noLongerOpen)
        #expect(m(13, "Eva/Foreign").destination(in: s, fresh: false) == .wait)
        #expect(s.obsolete(present, server: "s", loadStarted: .now) == ["13"])
        // The whole owner did not arrive. Asking for the single pull request counts all the same.
        let t = Overview(pulls: [], notLoaded: ["Eva"], closed: ["eva/foreign#13"])
        #expect(m(12, "eva/foreign").destination(in: t, fresh: true) == .notLoaded && m(13, "eva/foreign").destination(in: t, fresh: true) == .noLongerOpen)
    }

    /// The app asks for these pull requests when it loads.
    @Test func toAskFor() {
        let present = [m(1), m(2, kind: .issue), m(3, server: "x"), m(4, "Eva/Foreign")].map { Delivered(id: "\($0.number)", at: .now, target: $0) }
        #expect(present.prs(on: "S") == ["example/infra#1", "Eva/Foreign#4"])
        #expect(present.prs(on: nil).isEmpty)
    }

    @Test func cleanUp() throws {
        let load = Date(timeIntervalSince1970: 1000)
        let previously = load - 60
        // Right after a merge Gitea briefly reports the others as a conflict.
        let s = state([try pull(1), try pull(2, addition: #","mergeable":false"#)], missing: ["example/gone", "example/infra#3"])
        let present: [Delivered] = [
            .init(id: "open", at: previously, target: m(1)),
            .init(id: "conflict", at: previously, target: m(2)),
            .init(id: "single one not loaded", at: previously, target: m(3)),
            .init(id: "merged", at: previously, target: m(4)),
            .init(id: "repo not loaded", at: previously, target: m(4, "example/gone")),
            .init(id: "issue", at: previously, target: m(4, kind: .issue)),
            .init(id: "other server", at: previously, target: m(4, server: "x")),
            // Arrived during loading, so the list cannot know this pull request yet.
            .init(id: "newer than the list", at: load + 1, target: m(5)),
        ]
        #expect(s.obsolete(present, server: "s", loadStarted: load) == ["merged"])
        #expect(s.obsolete(present, server: nil, loadStarted: load) == [])
    }
}

/// What happens after the tap, step by step.
struct JumpTests {
    private let tap = Date(timeIntervalSince1970: 1000)
    private let id = "example/infra#12"
    private var jump: Jump {
        Jump(NotificationTarget(server: "s", repo: "example/infra", number: 12, kind: .pull), changes: false, at: tap)
    }
    private func present() throws -> Overview { Overview(pulls: [try pull(12)], notLoaded: []) }
    private let gone = Overview(pulls: [], notLoaded: [], completeRepos: ["example/infra"])
    private let broken = Overview(pulls: [], notLoaded: ["example/infra"])

    @Test func anOldListOpensAndLoadingConfirms() throws {
        var s = jump
        #expect(s.advance(with: try present(), loadStarted: tap - 60) == .select(id))
        #expect(!s.finished)
        #expect(s.advance(with: try present(), loadStarted: tap + 1) == .keep)
        #expect(s.finished)
    }
    @Test func theFirstLoadOpens() throws {
        var s = jump
        #expect(s.advance(with: gone, loadStarted: nil) == .clear)
        #expect(s.destination == .wait && !s.finished)
        #expect(s.advance(with: try present(), loadStarted: tap) == .select(id))
        #expect(s.finished)
    }
    /// Otherwise another pull request would be next to the merge button afterwards.
    @Test(arguments: [false, true]) func disappearsAndComesBack(onlyNotLoaded: Bool) throws {
        var s = jump
        #expect(s.advance(with: try present(), loadStarted: tap - 60) == .select(id))
        #expect(s.advance(with: onlyNotLoaded ? broken : gone, loadStarted: tap + 1) == .clear)
        #expect(s.destination == (onlyNotLoaded ? .notLoaded : .noLongerOpen))
        #expect(!s.finished)
        #expect(s.advance(with: try present(), loadStarted: tap + 30) == .select(id))
        #expect(s.finished)
    }
}

struct NotificationChoiceTests {
    private let catalog = Catalog.sample
    private var turnedOn: NotificationChoice { var a = NotificationChoice(); a.isOn = true; return a }
    private func choice(_ f: LabelFilter) -> NotificationChoice {
        var a = turnedOn
        a["ready", catalog] = ReasonChoice(isOn: true, labels: f)
        return a
    }
    private func notifies(_ f: LabelFilter, _ labels: [String]) -> Bool {
        choice(f).notifies("ready", repo: "a/b", labels: labels, catalog, RepoLevels(server: "s"))
    }

    /// Notifications only exist once someone turns them on deliberately.
    @Test func atFirstEverythingIsSilent() {
        #expect(!NotificationChoice().isOn)
        #expect(Reason.allCases.allSatisfy { !NotificationChoice().notifies($0.rawValue, repo: "a/b", labels: [], catalog, RepoLevels(server: "s")) })
    }
    /// Turning them off and on again keeps what was set.
    @Test func turningOffKeepsTheChoice() {
        var a = turnedOn
        a["new", catalog].isOn = true
        a.isOn = false
        #expect(!a.notifies("new", repo: "a/b", labels: [], catalog, RepoLevels(server: "s")))
        a.isOn = true
        #expect(a.notifies("new", repo: "a/b", labels: [], catalog, RepoLevels(server: "s")))
    }
    @Test func turnedOnTheDefaultsApply() {
        let a = turnedOn
        #expect(Reason.allCases.filter { a.notifies($0.rawValue, repo: "a/b", labels: [], catalog, RepoLevels(server: "s")) } == [.ready])
        #expect(catalog.reasons.map(\.key) == Reason.allCases.map(\.rawValue))
        #expect(a["ready", catalog] == ReasonChoice(isOn: true))
        #expect(a["ready", catalog].delay == 0)
    }
    @Test func allLabels() {
        #expect(notifies(LabelFilter(), []) && notifies(LabelFilter(), ["x"]))
    }
    @Test func onlyWithLabel() {
        let f = LabelFilter(kind: .only, labels: ["bug", "urgent"])
        #expect(notifies(f, ["bug"]) && notifies(f, ["x", "urgent"]))
        #expect(!notifies(f, ["x"]) && !notifies(f, []))
    }
    @Test func allExcept() {
        let f = LabelFilter(kind: .except, labels: ["bug"])
        #expect(!notifies(f, ["bug"]) && !notifies(f, ["x", "bug"]))
        #expect(notifies(f, ["x"]) && notifies(f, []))
    }
    @Test func unlabeled() {
        let only = LabelFilter(kind: .only, unlabeled: true)
        #expect(notifies(only, []) && !notifies(only, ["x"]))
        let both = LabelFilter(kind: .only, labels: ["bug"], unlabeled: true)
        #expect(notifies(both, []) && notifies(both, ["bug"]) && !notifies(both, ["x"]))
        let except = LabelFilter(kind: .except, unlabeled: true)
        #expect(!notifies(except, []) && notifies(except, ["x"]))
    }
    /// Otherwise it keeps filtering, and nobody sees why.
    @Test func deletedLabelStaysVisible() {
        let f = LabelFilter(kind: .only, labels: ["no longer exists"])
        #expect(!notifies(f, ["bug"]))
        #expect(catalog.selectable(f) == (catalog.labels + ["no longer exists"]).sorted())
        #expect(catalog.selectable(LabelFilter()) == catalog.labels.sorted())
    }
    @Test func hiddenRepoIsSilent() {
        var a = turnedOn, levels = RepoLevels(server: "s")
        levels.set("a/b", .hidden)
        #expect(!a.notifies("ready", repo: "a/b", labels: [], catalog, levels))
        #expect(a.notifies("ready", repo: "a/c", labels: [], catalog, levels))
        a.evenIfHidden = ["a/b"]
        #expect(a.notifies("ready", repo: "a/b", labels: [], catalog, levels))
        #expect(!a.notifies("new", repo: "a/b", labels: [], catalog, levels))
    }
    @Test func unknownReasonStaysSilent() {
        #expect(!turnedOn.notifies("uncharted", repo: "a/b", labels: [], catalog, RepoLevels(server: "s")))
    }
    /// A new reason comes from the sender, the app draws it without an update.
    @Test func catalogWithANewReasonAndNewFields() throws {
        let k = try JSONDecoder().decode(Catalog.self, from: Data(#"""
        {"version":9,"labels":["bug"],"reasons":[{"key":"review","name":"New review","onByDefault":true,"color":"red"}]}
        """#.utf8))
        #expect(k.reasons.map(\.name) == ["New review"])
        // The app shows this name as it comes. It translates the known ones itself.
        #expect(k.reasons.map(\.reason) == [nil])
        #expect(catalog.reasons.map(\.reason) == Reason.allCases)
        #expect(turnedOn.notifies("review", repo: "a/b", labels: [], k, RepoLevels(server: "s")))
    }
}

struct DeviceTokenTests {
    private let k = DeviceToken(Data([0x0a, 0xb1, 0x02, 0xff, 0x10, 0x20, 0x30, 0x4c]))
    @Test func asHexWithLeadingZeros() { #expect(k.hex == "0ab102ff1020304c") }
    @Test func neverAppearsInAnyOutput() {
        struct Wrapper { let k: DeviceToken }
        for s in ["\(k)", String(reflecting: k), "\(Wrapper(k: k))", "\(Optional(k) as Any)"] {
            #expect(!s.contains("0ab1") && !s.contains("304c"))
        }
        var everything = ""
        dump(k, to: &everything)
        #expect(!everything.contains("0ab1"))
    }
}
