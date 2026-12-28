import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import LGTMCore

private final class Key: LoginStore, @unchecked Sendable {
    private let lock = NSLock()
    private var content: Login?
    init(_ z: Login?) { content = z }
    func read() -> Login? { lock.withLock { content } }
    func write(_ z: Login?) { lock.withLock { content = z } }
}
private final class Vault: MergeCredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private let id: Login.ID
    private var count = 0
    init(_ id: Login.ID) { self.id = id }
    var reads: Int { lock.withLock { count } }
    func exists(for id: Login.ID) -> Bool { id == self.id }
    func read(for id: Login.ID, purpose _: MergePurpose) async -> MergeCredential? {
        lock.withLock { count += 1 }
        return id == self.id ? MergeCredential(clientID: "merge", refresh: "r-merge") : nil
    }
    func write(_: MergeCredential, for _: Login.ID) {}
    func delete() { Issue.record("The consent to merging has to stay") }
}

private let reading = "read:issue,read:repository", editing = "read:repository,write:issue"
/// Like the overview of Renovate, with Windows line ends in between.
private let overview = "Ä 🧑‍🧑‍🧒 <!-- hidden [ ] -->\r\n\r\n - [ ] <!-- approve=a -->Update a\n - [ ] <!-- approve=b -->Update a\r\n - [x] c\n```\n- [ ] code\n```\n"

/// A Gitea with issue 5 and pull request 1 in a/b, which share the text. It checks scopes and versions like the real one. Everything can be changed while it runs.
private final class FakeIssue: @unchecked Sendable {
    struct State {
        var text = overview, version: Int? = 7
        /// What the entry in Gitea allows, on every device.
        var scopes = reading
        var account = 7
        /// What someone does on Gitea's page. `nil`: agrees to what LGTM asks for.
        var agreesTo: String?
        /// Instead of an answer to the change. The text says whether it was saved anyway.
        var instead: (code: Int, message: String, saved: Bool)?
        /// Someone else is faster by a moment.
        var overtakenBy: String?
        /// From the change on, reading fails with this code.
        var readingFails: Int?
        /// The access tokens that are no good.
        var refused: Set<String> = []
        /// This server takes each refresh token only once, and a new consent makes the old ones useless.
        var goodRefresh = "refresh-old"
        var changed = false
    }
    private let lock = NSLock()
    private var state = State()
    /// Runs while the code is exchanged.
    var onExchange: @Sendable () -> Void = {}
    var now: State { lock.withLock { state } }
    func set(_ change: (inout State) -> Void) { lock.withLock { change(&state) } }

    init(_ change: (inout State) -> Void = { _ in }) {
        change(&state)
        FakeServer.install { [self] in answer($0) }
    }

    private static func json(_ x: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: x) }
    private func issue(_ s: State, _ n: Int) -> Data {
        var x: [String: Any] = ["id": 1000 + n, "number": n, "title": "t", "body": s.text, "state": "open"]
        if n == 1 { x["pull_request"] = ["merged": false] }
        x["content_version"] = s.version
        return Self.json(x)
    }
    private func answer(_ r: URLRequest) -> (Int, [String: String], Data) {
        let path = r.url!.path(), token = r.value(forHTTPHeaderField: "Authorization")?.replacingOccurrences(of: "token ", with: "") ?? "", s = now
        let gap = Self.json(["message": "token does not have at least one of required scope(s), required=[write:issue], token scope=\(s.scopes)"])
        if path.hasPrefix("/api/"), s.refused.contains(token) { return (401, [:], Data()) }
        switch (r.httpMethod ?? "GET", path) {
        case ("GET", "/.well-known/lgtm.json"): return (200, [:], Data(#"{"client_id":"abc","merge_client_id":"merge"}"#.utf8))
        case ("GET", "/api/v1/notifications/new"):
            return (403, [:], token == "merging" ? Self.json(["message": "token does not have at least one of required scope(s), required=[read:notification], token scope=write:repository"]) : gap)
        case ("POST", "/login/oauth/access_token"):
            if let v = precheckResponse(r) { return v }
            let form = String(decoding: bodyData(r), as: UTF8.self)
            func tokens(_ access: String, _ refresh: String) -> Data {
                Self.json(["access_token": access, "refresh_token": refresh, "expires_in": 3600, "id_token": idToken(#"{"sub":"\#(now.account)"}"#)])
            }
            if form.contains("client_id=merge") { return (200, [:], tokens("merging", "r-merge")) }
            if form.contains("grant_type=authorization_code") {
                set { $0.goodRefresh = "refresh-new" }
                onExchange()
                return (200, [:], tokens("access-new", "refresh-new"))
            }
            guard form.contains("refresh_token=\(s.goodRefresh)") else { return (400, [:], Self.json(["error": "invalid_grant"])) }
            set { $0.goodRefresh = "refresh-again" }
            return (200, [:], tokens("access-again", "refresh-again"))
        case ("GET", "/api/v1/repos/a/b/issues/5"), ("GET", "/api/v1/repos/a/b/issues/1"):
            if s.changed, let code = s.readingFails { return (code, [:], Data()) }
            return (200, [:], issue(s, path.hasSuffix("5") ? 5 : 1))
        case ("PATCH", "/api/v1/repos/a/b/issues/5"), ("PATCH", "/api/v1/repos/a/b/issues/1"):
            guard s.scopes.contains("write:issue") else { return (403, [:], gap) }
            set { $0.changed = true; if let o = $0.overtakenBy { $0.text = o; $0.version? += 1 } }
            let wanted = try! JSONSerialization.jsonObject(with: bodyData(r)) as! [String: Any]
            func save() { set { $0.text = wanted["body"] as! String; $0.version? += 1 } }
            if let i = s.instead {
                if i.saved { save() }
                return (i.code, i.code == 301 ? ["Location": "https://git.test/api/v1/repos/c/d/issues/5"] : [:], Self.json(["message": i.message]))
            }
            guard wanted["content_version"] as? Int == now.version else { return (409, [:], Self.json(["message": "changed meanwhile"])) }
            save()
            return (201, [:], issue(now, path.hasSuffix("5") ? 5 : 1))
        case ("GET", "/api/v1/repos/a/b/pulls/1"):
            if s.changed, let code = s.readingFails { return (code, [:], Data()) }
            return (200, [:], pullJSON(s.text))
        case ("GET", "/api/v1/repos/a/b/commits/s1/status"):
            return (200, ["X-Total-Count": "1"], Data(#"{"statuses":[{"id":1,"context":"ci","status":"success","description":null}]}"#.utf8))
        case ("GET", "/api/v1/repos/a/b/branch_protections"): return (200, [:], Data("[]".utf8))
        case ("POST", "/api/v1/repos/a/b/pulls/1/merge"): return (token == "merging" ? 200 : 403, [:], Data())
        case ("GET", "/api/v1/repos/issues/search"): return (200, ["X-Total-Count": "0"], Data("[]".utf8))
        case ("GET", "/api/v1/repos/search"): return (200, ["X-Total-Count": "0"], Data(#"{"data":[]}"#.utf8))
        default: return (404, [:], Data())
        }
    }

    // MARK: Gitea's page

    /// Which scopes LGTM asked for, one entry for each time the page came up.
    private var asked: [String] = []
    var pages: [String] { lock.withLock { asked } }
    private func show(_ u: URL, _ refusal: String?) -> URL {
        let q = URLComponents(url: u, resolvingAgainstBaseURL: false)!.queryItems!
        func value(_ n: String) -> String { q.first { $0.name == n }!.value! }
        #expect(value("client_id") == "abc" && u.host() == "git.test")
        lock.withLock {
            asked.append(value("scope"))
            if refusal == nil { state.scopes = state.agreesTo ?? value("scope").split(separator: " ").filter { $0 != "openid" }.joined(separator: ",") }
        }
        return URL(string: "de.kallisto-app.lgtm://oauth/callback?\(refusal ?? "code=c")&state=\(value("state"))")!
    }
    /// `refusal`: what Gitea writes into the address instead of a code.
    func page(refusal: String? = nil) -> TestWindow { TestWindow { [self] in show($0, refusal) } }
    let noPage = TestWindow { _ in Issue.record("no page expected"); throw CancellationError() }
}

private func pullJSON(_ text: String) -> Data {
    try! JSONSerialization.data(withJSONObject: [
        "number": 1, "title": "t", "body": text, "html_url": "https://git.test/a/b/pulls/1", "created_at": "2026-12-20T10:00:00Z", "updated_at": "2026-12-20T10:00:00Z",
        "user": ["login": "a"], "state": "open", "mergeable": true, "head": ["sha": "s1", "ref": "b"], "base": ["ref": "main"],
    ])
}
private func pull(_ text: String = overview) throws -> Pull {
    Pull(repo: "a/b", pr: try giteaDecoder().decode(PullRequest.self, from: pullJSON(text)), checks: [Check(context: "ci", status: "success", description: nil)], files: nil, protection: .unprotected)
}
private func card(_ text: String = overview, version: Int? = 7) throws -> Card {
    var x: [String: Any] = ["id": 1005, "number": 5, "title": "t", "body": text]
    x["content_version"] = version
    return Card(try giteaDecoder().decode(IssueAnswer.self, from: JSONSerialization.data(withJSONObject: x)))
}
private func boxes(_ text: String = overview) -> [Checkbox] { Block.parse(text, .init(more: "", image: "")).checkboxes }
private func login(expiry: Date = .now.addingTimeInterval(3600)) -> Login {
    Login(server: Server(input: "git.test")!, clientID: "abc", tokens: Tokens(access: "access-old", refresh: "refresh-old", expiry: expiry, verified: true), account: 7)
}
private func session(_ f: Key = Key(login()), _ v: Vault? = nil) -> Session { Session(store: f, mergeStore: v, configuration: fakeNetwork, pause: .zero) }
private func changes() -> [URLRequest] { FakeServer.requests.filter { $0.httpMethod == "PATCH" } }
private func same(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }

extension NetworkTests { @Suite struct BoardWriterTests {
    private let ticked = overview.replacingOccurrences(of: "[ ] <!-- approve=b", with: "[x] <!-- approve=b")

    // MARK: One checkbox

    /// Two requests, and the change holds nothing but the text and its version.
    @Test func ticksOneCheckbox() async throws {
        let g = FakeIssue { $0.scopes = editing }
        let c = try await session().tick(boxes()[1], in: card(), of: "a/b", page: g.noPage)
        #expect(same(c.text, ticked) && same(g.now.text, ticked) && c.contentVersion == 8 && c.checklist == Checklist(done: 2, total: 3) && c.id == 1005)
        #expect(FakeServer.requests.map { "\($0.httpMethod!) \($0.url!.host()!)\($0.url!.path())" } == ["GET", "PATCH"].map { "\($0) git.test/api/v1/repos/a/b/issues/5" })
        let r = try #require(changes().first), sent = try #require(try JSONSerialization.jsonObject(with: bodyData(r)) as? [String: Any])
        #expect(Set(sent.keys) == ["body", "content_version"] && sent["content_version"] as? Int == 7 && same(sent["body"] as? String ?? "", ticked))
        #expect(r.value(forHTTPHeaderField: "Authorization") == "token access-old" && r.value(forHTTPHeaderField: "Content-Type") == "application/json")
        // And back.
        let again = try await session().tick(boxes(c.text)[1], in: c, of: "a/b", page: g.noPage)
        #expect(same(again.text, overview) && again.contentVersion == 9)
    }

    /// The version in Gitea counts, not the one the app has seen. Someone may have changed only the title, or changed the text and taken it back.
    @Test func takesTheVersionFromGitea() async throws {
        let g = FakeIssue { $0.scopes = editing; $0.version = 0 }
        #expect(try await session().tick(boxes()[0], in: card(version: 3), of: "a/b", page: g.noPage).contentVersion == 1)
    }

    @Test func pullRequest() async throws {
        let g = FakeIssue { $0.scopes = editing }
        let v = try await session().tick(boxes()[1], in: pull(), page: g.noPage)
        #expect(same(v.pr.body ?? "", ticked) && v.id == "a/b#1" && v.obstacle == nil && v.checks.count == 1)
        #expect(changes().map { $0.url!.path() } == ["/api/v1/repos/a/b/issues/1"])
    }
    /// It is saved, but the app cannot show it.
    @Test func pullRequestCannotBeReadAgain() async throws {
        let g = FakeIssue { $0.scopes = editing; $0.readingFails = 500 }
        await #expect(throws: EditError.unclear) { try await session().tick(boxes()[1], in: pull(), page: g.noPage) }
        #expect(changes().count == 1)
    }

    // MARK: Nothing gets overwritten

    /// Also if it only looks the same: The two é are equal for Swift, but not byte by byte.
    @Test(arguments: [("- [ ] a", "- [ ] b"), ("- [ ] a", "- [x] a"), ("- [ ] é", "- [ ] e\u{301}"), ("- [ ] a", ""), ("- [ ] a\n", "- [ ] a\r\n")])
    func textIsAnotherByNow(_ shown: String, _ now: String) async throws {
        let g = FakeIssue { $0.scopes = editing; $0.text = now }
        await #expect(throws: EditError.textChanged(try card(now))) { try await session().tick(boxes(shown)[0], in: card(shown), of: "a/b", page: g.noPage) }
        #expect(changes().isEmpty)
        do { _ = try await session().tick(boxes(shown)[0], in: pull(shown), page: g.noPage); Issue.record("should have failed") } catch EditError.textChanged(let c) { #expect(c.isPull && same(c.text, now)) }
        #expect(changes().isEmpty)
    }

    /// Between reading and writing. Which code Gitea uses for that does not matter, the text decides.
    @Test(arguments: [nil, 400, 409, 412, 422]) func someoneIsFaster(_ code: Int?) async throws {
        let g = FakeIssue { $0.scopes = editing; $0.overtakenBy = "new"; $0.instead = code.map { ($0, "", false) } }
        await #expect(throws: EditError.textChanged(try card("new", version: 8))) { try await session().tick(boxes()[0], in: card(), of: "a/b", page: g.noPage) }
        #expect(changes().count == 1 && g.now.text == "new")
    }

    /// From an older look at the text.
    @Test func checkboxIsNotThere() async throws {
        let g = FakeIssue { $0.scopes = editing }
        await #expect(throws: EditError.textChanged(try card())) { try await session().tick(Checkbox(done: true, place: boxes()[0].place), in: card(), of: "a/b", page: g.noPage) }
        #expect(changes().isEmpty)
    }

    /// Without a version, Gitea could not tell that someone else was faster.
    @Test func withoutAVersion() async throws {
        let g = FakeIssue { $0.scopes = editing; $0.version = nil }
        #expect(try !card(version: nil).canTick && card(version: 0).canTick)
        await #expect(throws: EditError.notSupported) { try await session().tick(boxes()[0], in: card(), of: "a/b", page: g.noPage) }
        #expect(changes().isEmpty)
    }

    // MARK: Gitea says no

    @Test(arguments: [(403, "", EditError.notAllowed), (403, "user should have a permission", .notAllowed), (423, "", .archived), (422, "bad", .refused("bad")), (400, "", .refused("HTTP 400"))])
    func refused(_ code: Int, _ message: String, _ wanted: EditError) async throws {
        let g = FakeIssue { $0.scopes = editing; $0.instead = (code, message, false) }
        await #expect(throws: wanted) { try await session().tick(boxes()[0], in: card(), of: "a/b", page: g.noPage) }
        #expect(changes().count == 1)
    }
    @Test(arguments: [301, 307, 404]) func notThereAnyMore(_ code: Int) async throws {
        let g = FakeIssue { $0.scopes = editing; $0.instead = (code, "", false) }
        await #expect(throws: FetchError.http(code)) { try await session().tick(boxes()[0], in: card(), of: "a/b", page: g.noPage) }
        #expect(changes().count == 1 && FakeServer.requests.allSatisfy { $0.url!.path() == "/api/v1/repos/a/b/issues/5" })
    }

    /// Expired ahead of time. That is a clear no as well, so it goes out again with the new token.
    @Test func refusedTokenIsRefreshed() async throws {
        let g = FakeIssue { $0.scopes = editing; $0.refused = ["access-old"] }
        #expect(same(try await session().tick(boxes()[1], in: card(), of: "a/b", page: g.noPage).text, ticked))
        #expect(changes().map { $0.value(forHTTPHeaderField: "Authorization") } == ["token access-again"])
    }

    @Test(arguments: ["", "a", "a/b/c", "../b", "a/..", "a/b?x", "a/b#1", "a/ b", "/b"]) func onlyRealNames(_ repo: String) async throws {
        let g = FakeIssue { $0.scopes = editing }
        await #expect(throws: FetchError.unreadable) { try await session().tick(boxes()[0], in: card(), of: repo, page: g.noPage) }
        #expect(FakeServer.requests.isEmpty)
    }

    // MARK: Nobody knows whether it arrived

    /// Never twice: The app looks at the text instead.
    @Test(arguments: [500, 502, 504, -1001, -1005]) func unclearButSaved(_ code: Int) async throws {
        let g = FakeIssue { $0.scopes = editing; $0.instead = (code, "", true) }
        let c = try await session().tick(boxes()[1], in: card(), of: "a/b", page: g.noPage)
        #expect(same(c.text, ticked) && c.contentVersion == 8 && changes().count == 1)
    }
    @Test(arguments: [502, -1005, 200, 201]) func unclearAndNotSaved(_ code: Int) async throws {
        let g = FakeIssue { $0.scopes = editing; $0.instead = (code, "", false) }
        await #expect(throws: EditError.notSaved) { try await session().tick(boxes()[1], in: card(), of: "a/b", page: g.noPage) }
        #expect(changes().count == 1)
        g.set { $0.overtakenBy = "new" }
        await #expect(throws: EditError.textChanged(try card("new", version: 8))) { try await session().tick(boxes()[1], in: card(), of: "a/b", page: g.noPage) }
        #expect(changes().count == 2)
    }
    @Test func unclearAndNotReadable() async throws {
        let g = FakeIssue { $0.scopes = editing; $0.instead = (-1005, "", true); $0.readingFails = 502 }
        await #expect(throws: EditError.unclear) { try await session().tick(boxes()[1], in: card(), of: "a/b", page: g.noPage) }
        #expect(changes().count == 1)
    }
    /// Without a connection nothing was sent.
    @Test func neverArrived() async throws {
        let g = FakeIssue { $0.scopes = editing; $0.instead = (-1009, "", false) }
        await #expect(throws: URLError.self) { try await session().tick(boxes()[1], in: card(), of: "a/b", page: g.noPage) }
        #expect(changes().count == 1 && FakeServer.requests.last?.httpMethod == "PATCH")
    }

    // MARK: Consent

    /// The first time Gitea's page comes up, for the same entry. After that never again, and it is still the same login.
    @Test func firstTimeAsksForConsent() async throws {
        let g = FakeIssue(), z = login(), f = Key(z), vault = Vault(z.id), s = session(f, vault)
        let c = try await s.tick(boxes()[1], in: card(), of: "a/b", page: g.page())
        #expect(same(c.text, ticked) && g.pages == ["read:repository write:issue openid"])
        let now = try #require(f.read())
        #expect(now.id == z.id && now.account == 7 && now.clientID == "abc" && now.tokens?.access == "access-new" && now.tokens?.refresh == "refresh-new" && now.tokens?.verified == true)
        _ = try await s.tick(boxes(c.text)[0], in: c, of: "a/b", page: g.noPage)
        // The refused one did nothing, and nothing was sent twice.
        #expect(changes().map { $0.value(forHTTPHeaderField: "Authorization") } == ["token access-old", "token access-new", "token access-new"] && g.now.version == 9)
        // Merging needs the finger as before, and takes its own token.
        try await s.merge(pull(g.now.text), page: g.noPage)
        #expect(vault.reads == 1 && FakeServer.requests.last { $0.httpMethod == "POST" }?.value(forHTTPHeaderField: "Authorization") == "token merging")
    }

    /// Reading alone never brings up the page.
    @Test func readingDoesNotAsk() async throws {
        let g = FakeIssue(), s = session()
        _ = try await s.load()
        #expect(g.pages.isEmpty && changes().isEmpty)
        // Not even if the text is another one by now.
        await #expect(throws: EditError.self) { try await s.tick(boxes()[0], in: card("- [ ] x"), of: "a/b", page: g.noPage) }
    }

    /// Whoever cancels stays signed in, and nothing has changed.
    @Test func cancelingChangesNothing() async throws {
        let g = FakeIssue(), z = login(), f = Key(z), s = session(f)
        await #expect(throws: CancellationError.self) { try await s.tick(boxes()[1], in: card(), of: "a/b", page: TestWindow { _ in throw CancellationError() }) }
        await #expect(throws: SignInError.canceled) { try await s.tick(boxes()[1], in: card(), of: "a/b", page: g.page(refusal: "error=access_denied")) }
        #expect(f.read()?.tokens?.access == "access-old" && f.read()?.tokens?.refresh == "refresh-old" && same(g.now.text, overview))
        #expect(try await s.load().pulls.isEmpty)
    }

    /// The old login stays unless everything about the new one is right.
    @Test func consentThatDoesNotFit() async throws {
        func attempt(_ wanted: SignInError, refusal: String? = nil, _ change: (inout FakeIssue.State) -> Void) async throws {
            let g = FakeIssue(change), z = login(), f = Key(z), s = session(f)
            await #expect(throws: EditError.consent(wanted), "\(wanted)") { try await s.tick(boxes()[1], in: card(), of: "a/b", page: g.page(refusal: refusal)) }
            #expect(f.read()?.id == z.id && f.read()?.tokens?.access == "access-old" && g.pages.count == 1 && same(g.now.text, overview), "\(wanted)")
        }
        try await attempt(.otherAccount) { $0.account = 8 }
        try await attempt(.accountUnknown) { $0.account = 0 }
        try await attempt(.missingScopes) { $0.agreesTo = reading }
        try await attempt(.missingScopes) { $0.agreesTo = "write:issue" }
        try await attempt(.tooManyScopes) { $0.agreesTo = "write:issue,write:repository" }
        try await attempt(.tooManyScopes) { $0.agreesTo = "all" }
        // Gitea 28.0 does not extend an entry that was already allowed.
        try await attempt(.otherScopes(.own("abc")), refusal: "error=server_error&error_description=a+grant+exists+with+different+scope") { _ in }
    }

    /// Whoever may write may also read, so Gitea may name both.
    @Test func bothScopesAreFine() async throws {
        let g = FakeIssue { $0.agreesTo = "read:issue,read:repository,write:issue" }
        #expect(same(try await session().tick(boxes()[1], in: card(), of: "a/b", page: g.page()).text, ticked))
    }

    /// Another device signed in anew, just for reading. Then the page comes up again, and nobody gets signed out.
    @Test func anotherDeviceTookItBack() async throws {
        let g = FakeIssue(), s = session()
        let c = try await s.tick(boxes()[0], in: card(), of: "a/b", page: g.page())
        g.set { $0.scopes = reading }
        #expect(try await s.load().notLoaded.isEmpty)
        _ = try await s.tick(boxes(c.text)[1], in: c, of: "a/b", page: g.page())
        #expect(g.pages.count == 2 && changes().count == 4)
    }
    /// And if another one has allowed it, this one may at once.
    @Test func anotherDeviceAllowedIt() async throws {
        let g = FakeIssue { $0.scopes = editing }
        try await session().setUpEditing(page: g.noPage)
        _ = try await session().tick(boxes()[0], in: card(), of: "a/b", page: g.noPage)
    }

    @Test func signingOutWhileThePageIsOpen() async throws {
        let g = FakeIssue(), f = Key(login()), page = g.page()
        await #expect(throws: CancellationError.self) { try await session(f).tick(boxes()[0], in: card(), of: "a/b", page: TestWindow { f.write(nil); return try await page.show($0) }) }
        #expect(f.read() == nil && same(g.now.text, overview))
        await #expect(throws: SignInError.signInAgain) { try await session(f).tick(boxes()[0], in: card(), of: "a/b", page: g.noPage) }
    }

    /// On a server that takes each refresh token only once, the consent makes the old one useless. If the list refreshed with it at that moment, everyone would be signed out.
    @Test func nobodyRefreshesDuringTheConsent() async throws {
        let g = FakeIssue(), f = Key(login()), s = session(f), page = g.page(), other = Other()
        g.onExchange = {
            other.task = Task { try await s.load().pulls.count }
            Thread.sleep(forTimeInterval: 0.1)
        }
        // By then the hour is over.
        let window = TestWindow { u in
            var z = f.read()!
            z.tokens = Tokens(access: "access-old", refresh: "refresh-old", expiry: .distantPast, verified: true)
            f.write(z)
            return try await page.show(u)
        }
        _ = try await s.tick(boxes()[0], in: card(), of: "a/b", page: window)
        #expect(try await other.task?.value == 0 && f.read()?.tokens?.access == "access-new")
    }
    private final class Other: @unchecked Sendable { var task: Task<Int, any Error>? }

    // MARK: The switch

    @Test func turningItOnAsksAtOnce() async throws {
        let g = FakeIssue(), f = Key(login())
        try await session(f).setUpEditing(page: g.page())
        #expect(g.pages == ["read:repository write:issue openid"] && f.read()?.tokens?.access == "access-new" && changes().isEmpty)
        try await session(f).setUpEditing(page: g.noPage)
    }

    /// Off means that the login can only read again, on every device.
    @Test func turningItOffTakesTheScopeBack() async throws {
        let g = FakeIssue { $0.scopes = editing }, z = login(), f = Key(z)
        try await session(f).forgetEditing(page: g.page())
        #expect(g.pages == ["read:repository read:issue openid"] && g.now.scopes == "read:repository,read:issue" && f.read()?.id == z.id && f.read()?.tokens?.access == "access-new")
        // Who never allowed it does not see the page.
        try await session(f).forgetEditing(page: g.noPage)
    }

    /// Otherwise the switch would be off, and the login could still write.
    @Test func turningItOffFails() async throws {
        let g = FakeIssue { $0.scopes = editing; $0.agreesTo = editing }, f = Key(login())
        await #expect(throws: CancellationError.self) { try await session(f).forgetEditing(page: TestWindow { _ in throw CancellationError() }) }
        await #expect(throws: EditError.consent(.tooManyScopes)) { try await session(f).forgetEditing(page: g.page()) }
        g.set { $0.account = 8; $0.agreesTo = nil }
        await #expect(throws: EditError.consent(.otherAccount)) { try await session(f).forgetEditing(page: g.page()) }
        #expect(f.read()?.tokens?.access == "access-old")
    }

    /// An expired token says nothing about the scopes.
    @Test func switchWithAnExpiredToken() async throws {
        let g = FakeIssue { $0.refused = ["access-old"] }, f = Key(login())
        try await session(f).forgetEditing(page: g.noPage)
        #expect(f.read()?.tokens?.access == "access-again")
    }
} }
