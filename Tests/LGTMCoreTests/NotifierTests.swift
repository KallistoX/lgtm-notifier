import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import LGTMCore
@testable import LGTMNotifier

private let start = Date(timeIntervalSince1970: 1_798_000_000)
private let redCheck = [#"{"id":1,"context":"ci","status":"failure","description":null}"#]
private let greenCheck = [#"{"id":1,"context":"ci","status":"success","description":null}"#]
private let pendingCheck = [#"{"id":1,"context":"ci","status":"pending","description":null}"#]

/// Everything around the notifier: files, an iPhone, the relay and Gitea. Only the clock is set by hand.
private final class Rig: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    let folder = FileManager.default.temporaryDirectory.appending(path: "lgtm-\(UUID().uuidString)")
    var keys = PushKeys()
    private var _now = start
    var now: Date { get { lock.withLock { _now } } set { lock.withLock { _now = newValue } } }

    // Gitea
    var repos: [String: FakeGitea.Repo] = ["a/b": .init(prs: [])]
    var scopes = ["read:issue", "read:repository"]
    var tokens = ["good": (5, "leo")]
    var giteaDown: (Int, [String: String])?
    var labels: [String: [String]] = [:]

    // Relay
    /// The answer to every request, or to those with this path.
    var refusal: (path: String, code: Int, word: String, wait: Int?)?
    private var settings: Data?, tag = 0
    private(set) var messages: [PushMessage.Content] = [], collapse: [String] = [], states: [SenderState] = []
    private var raw: [String] = []
    private(set) var log: [String] = []

    init() throws {
        for f in ["secrets", "state"] { try FileManager.default.createDirectory(at: folder.appending(path: f), withIntermediateDirectories: true) }
        try write("gitea-token", "good\n")
        try write("setup-code", keys.code(relay: "push.test", gitea: "git.test").text + "\n")
        try choose()
        FakeServer.install { self.answer($0) }
    }
    deinit { try? FileManager.default.removeItem(at: folder) }

    func write(_ name: String, _ text: String?) throws {
        let u = folder.appending(path: "secrets/\(name)")
        if let text { try Data(text.utf8).write(to: u) } else { try FileManager.default.removeItem(at: u) }
    }
    /// What the app does when someone changes something.
    func choose(_ f: (inout NotificationChoice) -> Void = { _ in }, sender: Data? = nil, number: Int? = nil) throws {
        var a = NotificationChoice()
        f(&a)
        keys.sender = sender
        keys.number = number ?? keys.number + 1
        let d = try keys.sealed(SenderChoice(a, RepoLevels(server: "git.test"), AutomaticLabels(server: "git.test", labels: [])), number: keys.number)
        lock.withLock { settings = d; tag += 1 }
    }
    func storedSettings(_ d: Data?) { lock.withLock { settings = d; tag += 1 } }
    var currentSettings: Data? { lock.withLock { settings } }

    var configuration: Settings {
        var s = Settings()
        s.secrets = folder.appending(path: "secrets"); s.state = folder.appending(path: "state")
        return s
    }
    /// `internalURL`: a real Gitea. Then only the relay is fake.
    func notifier(internalURL: String? = nil) -> Notifier {
        var s = configuration
        s.internalURL = internalURL
        let isReal = internalURL != nil
        return Notifier(s, version: "1.2.3", log: Log { t in self.lock.withLock { self.log.append(t) } }, clock: { self.now }, recheckDelay: isReal ? .seconds(2) : .zero) {
            guard isReal else { return fakeNetwork }
            let k = URLSessionConfiguration.ephemeral
            k.protocolClasses = [OnlyTheRelay.self]
            return k
        }
    }
    /// Goes on by a minute each time.
    func rounds(_ n: Notifier, _ count: Int = 1) async { for _ in 0..<count { now += 60; _ = await n.round() } }

    /// Titles of what arrived since the last call, or the kind of notice.
    func arrived() -> [String] {
        lock.withLock {
            defer { messages = [] }
            return messages.map {
                switch $0 {
                case .notice(let n): n
                case .several(let n): "several \(n)"
                case .item(let t, let reason, _, _): "\(reason) \(t.repo)#\(t.number)"
                }
            }
        }
    }
    func requests(_ host: String, _ suffix: String = "") -> Int { FakeServer.requests.count { $0.url!.host() == host && $0.url!.path().hasSuffix(suffix) } }
    var isHealthy: Bool { Program.isHealthy(configuration, at: now) }
    var said: String { lock.withLock { log.joined(separator: "\n") } }

    private func answer(_ r: URLRequest) -> (Int, [String: String], Data) {
        lock.withLock { r.url!.host() == "push.test" ? relay(r) : gitea(r) }
    }
    private func gitea(_ r: URLRequest) -> (Int, [String: String], Data) {
        if let giteaDown { return (giteaDown.0, giteaDown.1, Data()) }
        guard r.httpMethod == "GET", let who = tokens[String((r.value(forHTTPHeaderField: "Authorization") ?? "").dropFirst(6))] else { return (401, [:], Data()) }
        let path = r.url!.path()
        if path.hasSuffix("/api/v1/token") {
            let list = scopes.map { "\"\($0)\"" }.joined(separator: ",")
            return (200, [:], Data(#"{"scopes":[\#(list)],"user":{"id":\#(who.0),"login":"\#(who.1)"}}"#.utf8))
        }
        if path.hasSuffix("/labels") {
            let repo = path.replacingOccurrences(of: "/api/v1/repos/", with: "").replacingOccurrences(of: "/labels", with: "")
            guard let l = labels[repo] else { return (404, [:], Data()) }
            // Everything on the first page.
            return (200, ["X-Total-Count": "\(l.count)"], Data("[\(l.enumerated().map { #"{"id":\#($0 + 1),"name":"\#($1)"}"# }.joined(separator: ","))]".utf8))
        }
        return FakeGitea(repos: repos).answer(r)
    }
    private func relay(_ r: URLRequest) -> (Int, [String: String], Data) {
        // The notifier must never need the secret of the app.
        guard r.value(forHTTPHeaderField: "Authorization") == "Bearer \(keys.secret.address.text)" else { return (400, [:], Data(#"{"error":"bad_credentials"}"#.utf8)) }
        let what = "\(r.httpMethod!) \(r.url!.path())"
        if let f = refusal, what.hasSuffix(f.path) { return (f.code, f.wait.map { ["Retry-After": "\($0)"] } ?? [:], Data(#"{"error":"\#(f.word)"}"#.utf8)) }
        switch what {
        case "GET /v1/slots/settings":
            guard let settings else { return (204, [:], Data()) }
            if r.value(forHTTPHeaderField: "If-None-Match") == "\"\(tag)\"" { return (304, [:], Data()) }
            return (200, ["ETag": "\"\(tag)\""], settings)
        case "PUT /v1/slots/state":
            let d = bodyData(r)
            guard d.count == 16_384, let s = try? keys.state(d) else { return (400, [:], Data(#"{"error":"bad_request"}"#.utf8)) }
            states.append(s)
            return (204, [:], Data())
        case "POST /v1/notification":
            let k = (try? JSONSerialization.jsonObject(with: bodyData(r))) as? [String: Any] ?? [:]
            let id = k["collapse_id"] as? String ?? "", payload = k["payload"] as? String ?? ""
            guard k["ttl"] as? Int == 86_400, !id.isEmpty, id.utf8.count <= 64,
                  let m = keys.receiver(.everything).open(["relay": ["v": 1, "type": "notification", "payload": payload]], at: now) else { return (400, [:], Data(#"{"error":"bad_request"}"#.utf8)) }
            messages.append(m.content); collapse.append(id)
            return (201, [:], Data("{}".utf8))
        default: return (404, [:], Data())
        }
    }
}

private final class OnlyTheRelay: FakeServer, @unchecked Sendable {
    override class func canInit(with r: URLRequest) -> Bool { r.url?.host() == "push.test" }
}

extension NetworkTests { @Suite(.crypto) struct NotifierTests {
    // MARK: What arrives

    @Test func fromTheFirstStartToANotification() async throws {
        let r = try Rig(), n = r.notifier()
        r.repos = ["a/b": .init(prs: [prJSON(1)], checks: greenCheck)]
        await r.rounds(n)
        // Whatever is there already is no news.
        #expect(r.arrived() == ["set-up"])
        r.repos["a/b"]!.prs.append(prJSON(2))
        await r.rounds(n)
        // The checks may not even have started yet.
        #expect(r.arrived() == [])
        await r.rounds(n)
        #expect(r.arrived() == ["ready a/b#2"])
        await r.rounds(n, 3)
        #expect(r.arrived() == [] && r.isHealthy)
    }

    @Test func looksAgainSoonAfterANewCommit() async throws {
        let r = try Rig(), n = r.notifier()
        await r.rounds(n)
        r.repos["a/b"]!.prs = [prJSON(1)]
        r.now += 60
        #expect(await n.round() == r.now + 20)
        r.now += 20; _ = r.arrived()
        #expect(await n.round() == r.now + 60)
        #expect(r.arrived() == ["ready a/b#1"])
    }

    @Test func nothingTwiceAfterARestart() async throws {
        let r = try Rig()
        await r.rounds(r.notifier())
        r.repos["a/b"]!.prs = [prJSON(1)]
        await r.rounds(r.notifier(), 2)
        #expect(r.arrived() == ["set-up", "ready a/b#1"])
        let again = r.notifier()
        await r.rounds(again, 3)
        #expect(r.arrived() == [])
        // It is still the same one for the app.
        #expect(Set(r.states.map(\.id)).count == 1)
    }

    @Test func followsTheChoiceInTheApp() async throws {
        let r = try Rig(), n = r.notifier()
        await r.rounds(n)
        try r.choose { $0["ready", .sample] = ReasonChoice(isOn: false); $0["red", .sample] = ReasonChoice(isOn: true) }
        r.repos["a/b"]!.prs = [prJSON(1)]
        await r.rounds(n, 3)
        #expect(r.arrived() == ["set-up"])
        r.repos["a/b"]!.checks = redCheck
        await r.rounds(n)
        #expect(r.arrived() == ["red a/b#1"])
        #expect(r.states.last?.usedSettings == 2)
    }

    /// The relay sees that value. It must stay the same for a pull request and tell nothing about it.
    @Test func aNewerOneReplacesTheOlderOne() async throws {
        let r = try Rig(), n = r.notifier()
        await r.rounds(n)
        r.repos["a/b"]!.prs = [prJSON(1), prJSON(2)]
        await r.rounds(n, 2)
        r.repos["a/b"]!.prs = [prJSON(1).replacingOccurrences(of: "\"s1\"", with: "\"s9\""), prJSON(2)]
        await r.rounds(n, 2)
        #expect(r.arrived() == ["set-up", "ready a/b#1", "ready a/b#2", "ready a/b#1"])
        let c = r.collapse
        try #require(c.count == 4)
        #expect(c[1] == c[3] && Set(c).count == 3)
        #expect(!c.joined().contains("a/b"))
    }

    #if os(macOS) || os(Linux)
    /// The same with a real Gitea, see tools/gitea-probe.
    @Test(.enabled(if: giteaProgram != nil), .timeLimit(.minutes(2))) func withARealGitea() async throws {
        let g = try await ThrowawayGitea(program: giteaProgram!, prepared: false)
        defer { g.stop() }
        guard try await g.version().compare("1.27", options: .numeric) != .orderedAscending else { return }
        #expect(try await g.createUser("leo") == 201)
        #expect(try await g.api("PUT", "repos/dom/a/collaborators/leo", #"{"permission":"write"}"#).0 == 204)
        #expect(try await g.api("POST", "repos/dom/a/labels", ##"{"name":"urgent","color":"#ff0000"}"##).0 == 201)
        struct Answer: Decodable { let sha1: String }
        let r = try Rig(), n = r.notifier(internalURL: g.base.absoluteString)
        let answer = try await g.api("POST", "users/leo/tokens", #"{"name":"n","scopes":["read:repository","read:issue"]}"#, asUser: "leo").1
        try r.write("gitea-token", JSONDecoder().decode(Answer.self, from: answer).sha1)
        r.now = .now
        await r.rounds(n)
        #expect(r.arrived() == ["set-up"] && r.isHealthy)
        #expect(r.states.last?.account == "leo" && r.states.last?.catalog?.labels == ["urgent"])
        struct Pull: Decodable { struct Head: Decodable { let sha: String }; let head: Head }
        let pull = try await g.api("GET", "repos/dom/a/pulls/1").1
        let sha = try JSONDecoder().decode(Pull.self, from: pull).head.sha
        #expect(try await g.api("POST", "repos/dom/a/statuses/\(sha)", #"{"context":"ci","state":"success"}"#).0 == 201)
        await r.rounds(n)
        #expect(r.arrived() == ["ready dom/a#1"])
        await r.rounds(n)
        #expect(r.arrived() == [])
    }
    #endif

    // MARK: The relay

    @Test func keepsWhatTheRelayDidNotTake() async throws {
        let r = try Rig(), n = r.notifier()
        await r.rounds(n)
        r.refusal = ("/v1/notification", 503, "apns_unavailable", 5)
        r.repos["a/b"]!.prs = [prJSON(1), prJSON(2)]
        await r.rounds(n, 3)
        // After the first refusal it does not try the others.
        #expect(r.requests("push.test", "/v1/notification") == 1 + 2)
        r.refusal = nil
        await r.rounds(n)
        #expect(r.arrived() == ["set-up", "ready a/b#1", "ready a/b#2"])
    }

    @Test func whatIsOverByThenIsNotSent() async throws {
        let r = try Rig(), n = r.notifier()
        await r.rounds(n)
        r.refusal = ("/v1/notification", 503, "apns_unavailable", 5)
        r.repos["a/b"]!.prs = [prJSON(1), prJSON(2)]
        await r.rounds(n, 2)
        r.repos["a/b"]!.prs = [prJSON(2)]; r.refusal = nil
        await r.rounds(n)
        #expect(r.arrived() == ["set-up", "ready a/b#2"])
    }

    @Test func manyAtOnceBecomeOne() async throws {
        let r = try Rig(), n = r.notifier()
        await r.rounds(n)
        r.repos["a/b"]!.prs = (1...6).map { prJSON($0) }
        await r.rounds(n, 4)
        #expect(r.arrived() == ["set-up", "several 6"])
    }

    /// The app says "7 pull requests", so that is what has to be counted. One can be new and ready at the same time.
    @Test func countsPullRequestsAndNotReasons() async throws {
        let r = try Rig(), n = r.notifier()
        try r.choose { $0["new", .sample] = ReasonChoice(isOn: true) }
        await r.rounds(n)
        r.refusal = ("/v1/notification", 503, "apns_unavailable", 5)
        r.repos["a/b"]!.prs = (1...3).map { prJSON($0) }
        await r.rounds(n, 2)
        r.refusal = nil
        await r.rounds(n)
        #expect(r.arrived() == ["set-up", "several 3"])
    }

    @Test func dropsWhatNobodyWantsAnyMore() async throws {
        let r = try Rig(), n = r.notifier()
        await r.rounds(n)
        r.refusal = ("/v1/notification", 409, "device_unregistered", nil)
        r.repos["a/b"]!.prs = [prJSON(1)]
        await r.rounds(n, 2)
        r.refusal = nil
        await r.rounds(n, 2)
        #expect(r.arrived() == ["set-up"])
    }

    @Test func theDayIsFull() async throws {
        let r = try Rig(), n = r.notifier()
        await r.rounds(n)
        r.refusal = ("/v1/notification", 429, "rate_limited", 7200)
        r.repos["a/b"]!.prs = [prJSON(1)]
        await r.rounds(n, 2)
        r.refusal = nil
        let before = r.requests("push.test", "/v1/notification")
        await r.rounds(n, 60)
        #expect(r.requests("push.test", "/v1/notification") == before)
        #expect(r.states.last?.trouble == .limitReached && r.isHealthy)
        await r.rounds(n, 70)
        #expect(r.arrived() == ["set-up", "ready a/b#1"])
        #expect(r.states.last?.trouble == nil)
    }

    @Test func turnedOffAndOnAgain() async throws {
        let r = try Rig(), n = r.notifier()
        await r.rounds(n); _ = r.arrived()
        r.refusal = ("", 410, "unknown_address", nil)
        await r.rounds(n)
        let relayBefore = r.requests("push.test"), giteaBefore = r.requests("git.test"), states = r.states.count
        r.repos["a/b"]!.prs = [prJSON(1)]
        await r.rounds(n, 60)
        // Every five minutes at first, and Gitea has nothing to do with it.
        #expect(r.requests("push.test") - relayBefore == 12 && r.requests("git.test") == giteaBefore)
        #expect(r.isHealthy)
        await r.rounds(n, 24 * 60)
        let later = r.requests("push.test")
        await r.rounds(n, 120)
        #expect(r.requests("push.test") - later == 2)
        r.refusal = nil
        await r.rounds(n, 60)
        // What happened meanwhile stays unsaid, but the app hears from it at once.
        #expect(r.arrived() == [] && r.states.count > states)
        r.repos["a/b"]!.prs.append(prJSON(2))
        await r.rounds(n, 2)
        #expect(r.arrived() == ["ready a/b#2"])
    }

    /// Whoever watches the log would otherwise get an alarm just because someone wants some quiet.
    @Test func aSignOfLifeAlsoWhileTurnedOff() async throws {
        let r = try Rig(), n = r.notifier()
        await r.rounds(n)
        r.refusal = ("", 410, "unknown_address", nil)
        await r.rounds(n, 30)
        let off = r.log.filter { $0 == "Running. Notifications are turned off." }.count
        #expect((5...6).contains(off), "\(off)")
        r.refusal = nil
        await r.rounds(n, 10)
        #expect(r.log.last == "Running. Open pull requests: 0.")
    }

    /// The app waits for it right after someone turns notifications on.
    @Test func reportsAtOnceWhenTurnedOnAgain() async throws {
        let r = try Rig(), n = r.notifier()
        await r.rounds(n)
        r.refusal = ("", 410, "unknown_address", nil)
        await r.rounds(n)
        r.refusal = nil
        await r.rounds(n, 5)
        #expect(r.states.count == 2)
    }

    @Test func blockedMeansOnceADay() async throws {
        let r = try Rig(), n = r.notifier()
        r.refusal = ("", 409, "device_blocked", nil)
        await r.rounds(n, 24 * 60 - 1)
        #expect(r.requests("push.test") == 1 && r.requests("git.test") == 0 && !r.isHealthy)
        r.refusal = nil
        await r.rounds(n, 2)
        #expect(r.arrived() == ["set-up"])
    }

    /// Without the choice nobody knows what is wanted.
    @Test func withoutSettingsNothingIsSent() async throws {
        let r = try Rig(), n = r.notifier()
        let d = r.currentSettings
        r.storedSettings(nil)
        await r.rounds(n, 2)
        #expect(r.requests("git.test") == 0 && r.arrived() == [] && r.said.contains("Open the app"))
        r.storedSettings(Data(repeating: 1, count: 16_384))
        await r.rounds(n)
        #expect(r.requests("git.test") == 0 && r.states.last?.trouble == .settingsUnreadable)
        r.storedSettings(d)
        await r.rounds(n)
        #expect(r.arrived() == ["set-up"] && r.states.last?.trouble == nil)
    }

    @Test func theRelayIsGone() async throws {
        let r = try Rig(), n = r.notifier()
        await r.rounds(n)
        r.refusal = ("", 502, "", nil)
        let before = r.requests("push.test"), gitea = r.requests("git.test")
        await r.rounds(n, 60)
        #expect(r.requests("push.test") - before < 12 && r.requests("git.test") == gitea)
        #expect(!r.isHealthy)
        r.refusal = nil
        await r.rounds(n, 16)
        #expect(r.isHealthy && r.said.contains("Works again."))
    }

    /// Whoever controls the relay could put back an older choice.
    @Test func ignoresReplayedSettings() async throws {
        let r = try Rig(), old = r.currentSettings
        try r.choose { $0["ready", .sample] = ReasonChoice(isOn: false) }
        let n = r.notifier()
        await r.rounds(n)
        r.storedSettings(old)
        r.repos["a/b"]!.prs = [prJSON(1)]
        await r.rounds(n, 3)
        #expect(r.arrived() == ["set-up"] && r.states.last?.usedSettings == 2)
        // Not after a restart either.
        await r.rounds(r.notifier(), 3)
        #expect(r.arrived() == [] && r.states.last?.trouble == .settingsUnreadable)
    }

    // MARK: Two notifiers

    @Test func anotherOneHasToBeAcceptedFirst() async throws {
        let r = try Rig(), other = Data(repeating: 9, count: 32)
        try r.choose(sender: other)
        let n = r.notifier()
        await r.rounds(n)
        #expect(r.arrived() == ["new-sender"] && r.states.count == 1 && !r.isHealthy)
        r.repos["a/b"]!.prs = [prJSON(1)]
        await r.rounds(n, 59)
        // It must not cover up what the other one says.
        #expect(r.arrived() == [] && r.states.count == 1)
        await r.rounds(n, 2)
        #expect(r.states.count == 2)
        try r.choose(sender: r.states[0].id)
        await r.rounds(n)
        // What still applies comes now.
        #expect(r.arrived() == ["set-up", "ready a/b#1"] && r.isHealthy && r.states.count == 3)
        #expect(Set(r.states.map(\.id)).count == 1)
    }

    /// It sends nothing until someone agrees. "Running." would be a lie.
    @Test func doesNotClaimToRunBeforeItWasAccepted() async throws {
        let r = try Rig(), n = r.notifier()
        try r.choose(sender: Data(repeating: 7, count: 32))
        await r.rounds(n, 10)
        #expect(r.said.contains("Another notifier already uses this setup code.") && !r.said.contains("Running."))
    }

    // MARK: The state for the app

    @Test func reportsEveryQuarterOfAnHour() async throws {
        let r = try Rig(), n = r.notifier()
        r.labels = ["a/b": ["bug", "big"]]
        await r.rounds(n)
        let s = try #require(r.states.first)
        #expect(s.account == "leo" && s.version == "1.2.3" && s.trouble == nil && s.usedSettings == 1 && s.seen == r.now)
        #expect(s.catalog?.labels == ["big", "bug"] && s.catalog?.reasons.map(\.key) == ["ready", "red", "new"])
        await r.rounds(n, 14)
        #expect(r.states.count == 1)
        await r.rounds(n)
        #expect(r.states.count == 2)
    }

    @Test func leavesOutLabelsThatDoNotFit() async throws {
        let r = try Rig(), n = r.notifier()
        r.labels = ["a/b": (0..<2000).map { "label-number-\($0)" }]
        await r.rounds(n)
        let c = try #require(r.states.first?.catalog)
        #expect(c.labels.count > 300 && c.labels.count < 2000 && c.reasons.count == 3)
    }

    // MARK: Gitea

    @Test func aTokenThatNoLongerWorks() async throws {
        let r = try Rig(), n = r.notifier()
        await r.rounds(n); _ = r.arrived()
        r.tokens = ["new": (5, "leo")]
        await r.rounds(n)
        #expect(r.arrived() == ["access"] && r.states.last?.trouble == .tokenInvalid && !r.isHealthy)
        let before = r.requests("git.test")
        await r.rounds(n, 60)
        // Only one notification, and hardly any requests: Some servers lock out whoever keeps trying.
        #expect(r.arrived() == [] && r.requests("git.test") - before <= 5)
        r.repos["a/b"]!.prs = [prJSON(1)]
        try r.write("gitea-token", "new")
        await r.rounds(n)
        #expect(r.states.last?.trouble == nil && r.isHealthy)
        await r.rounds(n)
        #expect(r.arrived() == ["ready a/b#1"])
        // The next time it says so again.
        r.tokens = [:]
        await r.rounds(n)
        #expect(r.arrived() == ["access"])
    }

    @Test(arguments: [(["all"], SenderTrouble.tooManyScopes), (["read:issue"], .missingScopes), (["read:issue", "read:repository", "public-only"], .publicOnly)])
    func aTokenThatDoesNotFit(scopes: [String], trouble: SenderTrouble) async throws {
        let r = try Rig(), n = r.notifier()
        r.scopes = scopes
        await r.rounds(n)
        #expect(r.arrived() == ["access"] && r.states.last?.trouble == trouble && !r.isHealthy)
        // Not a single look with it.
        #expect(r.requests("git.test") == r.requests("git.test", "/api/v1/token"))
    }

    @Test func missingAndEmptyFiles() async throws {
        let r = try Rig(), n = r.notifier()
        try r.write("setup-code", nil)
        await r.rounds(n)
        #expect(FakeServer.requests.isEmpty && r.said.contains("secrets/setup-code is missing") && !r.isHealthy)
        try r.write("setup-code", "lgtm-notifier://1/abc")
        await r.rounds(n)
        #expect(FakeServer.requests.isEmpty && r.said.contains("does not hold a complete setup code"))
        try r.write("setup-code", r.keys.code(relay: "push.test", gitea: "git.test").text)
        try r.write("gitea-token", " \n")
        await r.rounds(n)
        #expect(r.requests("git.test") == 0 && r.states.last?.trouble == .tokenInvalid && r.said.contains("secrets/gitea-token is empty"))
        try r.write("gitea-token", "good")
        await r.rounds(n)
        #expect(r.isHealthy && r.arrived() == ["access", "set-up"])
    }

    @Test func givesGiteaABreak() async throws {
        let r = try Rig(), n = r.notifier()
        await r.rounds(n)
        r.giteaDown = (503, [:])
        await r.rounds(n)
        let before = r.requests("git.test", "/repos/search")
        // The look that fails still knows the list from before. From then on each one starts with it again.
        #expect(before == 1 && r.states.last?.trouble == .giteaUnreachable && r.isHealthy)
        await r.rounds(n, 60)
        #expect(r.requests("git.test", "/repos/search") - before == 5 && !r.isHealthy)
        #expect(r.arrived() == ["set-up"])
        r.giteaDown = nil
        await r.rounds(n, 16)
        #expect(r.isHealthy)
    }

    @Test func waitsAsLongAsGiteaWants() async throws {
        let r = try Rig(), n = r.notifier()
        await r.rounds(n)
        r.giteaDown = (429, ["Retry-After": "3600"])
        await r.rounds(n)
        let before = r.requests("git.test")
        r.giteaDown = nil
        await r.rounds(n, 59)
        #expect(r.requests("git.test") == before)
        await r.rounds(n)
        #expect(r.requests("git.test") > before && r.isHealthy)
    }

    /// Someone else sees other pull requests. Those are not new.
    @Test func anotherAccount() async throws {
        let r = try Rig(), n = r.notifier()
        await r.rounds(n); _ = r.arrived()
        r.tokens["mira"] = (6, "mira")
        try r.write("gitea-token", "mira")
        // Only just opened, so its age does not give away that it is not news.
        r.repos["a/c"] = .init(prs: [prJSON(3).replacingOccurrences(of: "2026-12-20T10:00:00+01:00", with: r.now.ISO8601Format())])
        await r.rounds(n, 3)
        #expect(r.arrived() == [] && r.states.last?.account == "mira")
    }

    @Test func anotherSetupCode() async throws {
        let r = try Rig(), n = r.notifier()
        await r.rounds(n)
        let first = r.states[0].id
        r.keys = PushKeys()
        try r.choose()
        try r.write("setup-code", r.keys.code(relay: "push.test", gitea: "git.test").text)
        r.repos["a/b"]!.prs = [prJSON(1)]
        await r.rounds(n, 2)
        // A new beginning, also for the relay: the two codes cannot be linked by a key.
        #expect(r.arrived() == ["set-up", "set-up"] && r.states.last?.id != first)
    }

    // MARK: Files and log

    @Test func aBrokenStateFileIsNoFlood() async throws {
        let r = try Rig()
        await r.rounds(r.notifier()); _ = r.arrived()
        try Data("{".utf8).write(to: r.folder.appending(path: "state/state.json"))
        r.repos["a/b"]!.prs = (1...3).map { prJSON($0) }
        await r.rounds(r.notifier(), 3)
        #expect(r.arrived() == ["set-up"])
    }

    /// The file outlives updates in both directions.
    @Test func readsFilesFromOtherVersions() throws {
        func read(_ s: String) throws -> Memory { try JSONDecoder().decode(Memory.self, from: Data(s.utf8)) }
        let empty = try read("{}")
        #expect(empty.app == nil && empty.account == nil && !empty.accessReported && empty.healthyUntil == nil)
        var m = Memory()
        m.app = AppMemory(code: "c"); m.app?.number = 4; m.account = 7
        var j = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(m)) as? [String: Any])
        j["later"] = ["x": 1]
        var app = try #require(j["app"] as? [String: Any])
        app["welcomed"] = nil; app["later"] = 1; j["app"] = app
        let again = try JSONDecoder().decode(Memory.self, from: JSONSerialization.data(withJSONObject: j))
        #expect(again.app?.key.id == m.app?.key.id && again.app?.number == 4 && again.app?.welcomed == false && again.account == 7)
    }

    /// Otherwise it would send the same again and again after every restart.
    @Test func sendsNothingIfItCannotRemember() async throws {
        let r = try Rig(), n = r.notifier()
        try FileManager.default.removeItem(at: r.folder.appending(path: "state"))
        await r.rounds(n, 2)
        #expect(r.arrived() == [] && r.said.contains("cannot write to its state folder") && !r.isHealthy)
        try FileManager.default.createDirectory(at: r.folder.appending(path: "state"), withIntermediateDirectories: true)
        await r.rounds(n)
        #expect(r.arrived() == ["set-up"] && r.isHealthy)
        let mode = try FileManager.default.attributesOfItem(atPath: r.folder.appending(path: "state/state.json").path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
    }

    @Test func theLogRevealsNothing() async throws {
        let r = try Rig(), n = r.notifier()
        r.repos = ["private/name": .init(prs: [prJSON(1)])]
        await r.rounds(n)
        r.repos["private/name"]!.prs.append(prJSON(2))
        await r.rounds(n, 12)
        r.giteaDown = (-1001, [:]); await r.rounds(n, 3)
        r.giteaDown = nil; r.tokens = [:]; await r.rounds(n, 20)
        r.refusal = ("", 410, "unknown_address", nil); await r.rounds(n, 2)
        #expect(r.arrived().contains("ready private/name#2"))
        let code = r.keys.code(relay: "push.test", gitea: "git.test").text
        for secret in ["good", "private", "name#", "fix: t", "git.test", r.keys.secret.address.text, r.keys.secret.text, code] {
            #expect(!r.said.contains(secret), "the log contains something it must not")
        }
        // Someone reads this in a terminal.
        #expect(r.log.count < 20)
    }
} }

@Suite struct NotifierSettingsTests {
    @Test func defaults() throws {
        let s = try Settings(["PATH": "/bin", "CHECK_EVERY": " ", "GITEA_INTERNAL_URL": ""])
        #expect(s == Settings() && s.interval == 60 && s.secrets.path == "/secrets" && s.state.path == "/state")
    }
    @Test func values() throws {
        let s = try Settings(["CHECK_EVERY": "120", "GITEA_INTERNAL_URL": "http://gitea:3000/git", "CA_FILE": "/ca.pem"])
        #expect(s.interval == 120 && s.internalURL == "http://gitea:3000/git" && s.caFile == "/ca.pem")
    }
    @Test(arguments: [("CHECK_EVERY", "1m"), ("CHECK_EVERY", "7"), ("CHECK_EVERY", "99999"), ("GITEA_INTERNAL_URL", "gitea:3001"), ("GITEA_INTERNAL_URL", "http://a:b@c")])
    func rejects(name: String, value: String) {
        #expect { try Settings([name: value]) } throws: { e in
            // Names the setting, but not its value: there could be a password in it.
            (e as? Problem)?.text.contains(name) == true && (e as? Problem)?.text.contains(value) == false
        }
    }
    /// The README explains every line that needs an explanation.
    @Test func theReadmeKnowsEveryProblem() throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let readme = try String(contentsOf: root.appending(path: "README.md"), encoding: .utf8)
        let access: [AccessError] = [.invalidAddress, .missingToken, .rejected, .tooManyScopes, .missingScopes, .publicOnly, .tooOld("1.26"), .notGitea]
        let all: [Problem] = access.map { .access($0) } + [
            .badSetting("X", "y"), .missingFile("gitea-token"), .emptyFile("setup-code"), .unreadableFile("setup-code"), .badSetupCode, .badToken, .badCertificates("x"),
            .stateFolder, .giteaUnreachable("x"), .giteaCertificate, .relayUnreachable, .relayBlocked, .settingsMissing, .settingsUnreadable, .settingsTooNew,
        ]
        let table = readme.split(separator: "\n").filter { $0.hasPrefix("| `") }.flatMap { $0.split(separator: "`").enumerated().filter { $0.offset % 2 == 1 }.map(\.element) }
        for p in all {
            // "…" stands for the part that differs.
            let known = table.contains { entry in entry.split(separator: "…").allSatisfy { p.text.contains($0.trimmingCharacters(in: .whitespaces)) } }
            #expect(known, "the README does not mention: \(p.text)")
        }
    }
    /// Every message says what to do and fits what the app shows.
    @Test func everyAccessErrorHasAWord() {
        let all: [AccessError] = [.invalidAddress, .missingToken, .rejected, .tooManyScopes, .missingScopes, .publicOnly, .tooOld("1.26"), .notGitea]
        #expect(all.allSatisfy { Problem.access($0).trouble != nil && !Problem.access($0).text.isEmpty })
        #expect(!Problem.access(.tooOld("1.26\n<b>x")).text.contains("\n"))
    }
}

@Suite struct CertificatesTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "lgtm-ca-\(UUID().uuidString)")
    private func file(_ name: String, _ text: String) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let u = folder.appending(path: name)
        try Data(text.utf8).write(to: u)
        return u
    }
    @Test func addsTheOwnOneToTheUsualOnes() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let usual = try file("usual", "-----BEGIN CERTIFICATE-----\nA\n-----END CERTIFICATE-----"), own = try file("own", "-----BEGIN CERTIFICATE-----\nB\n-----END CERTIFICATE-----\n")
        let c = Certificates(usual: usual), target = folder.appending(path: Certificates.fileName)
        try c.prepare(own: own.path, state: folder)
        let text = try String(contentsOf: target, encoding: .utf8)
        #expect(text.contains("\nA\n") && text.contains("\nB\n") && text.contains("-----\n-----BEGIN"))
        // Without the setting it is gone again.
        try c.prepare(own: nil, state: folder)
        #expect(!FileManager.default.fileExists(atPath: target.path))
    }
    @Test func rejectsTheWrongFile() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let key = try file("key", "-----BEGIN CERTIFICATE-----\nB\n-----BEGIN PRIVATE KEY-----\n"), other = try file("other", "x")
        for path in [key.path, other.path, "/does/not/exist"] {
            #expect(throws: Problem.self) { try Certificates().prepare(own: path, state: folder) }
        }
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: Certificates.fileName).path))
    }
}
