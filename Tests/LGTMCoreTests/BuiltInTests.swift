import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import LGTMCore

private let giteaApp = "b757811a-05c8-4c76-8d74-a5ee3d2073f2", helper = "a4792ccc-144e-407e-86c9-5e7d8d9c3269"
private let server = Server(input: "git.test")!

/// The consent window in the tests. `show` gets Gitea's page and returns what the window comes back with.
struct TestWindow: ConsentPage {
    static let port: UInt16 = 50123
    let show: @Sendable (URL) async throws -> URL
    func show(_ a: OAuthApp, overPort: Bool, _ begin: @Sendable (UInt16?) -> SignIn.Attempt) async throws -> (SignIn.Attempt, URL) {
        let v = begin(overPort ? Self.port : nil)
        return (v, try await show(v.url))
    }
}
extension Session {
    /// Like "sign in again" with a login that only knows the client ID for reading. `nil`: automatic.
    func signIn(input: String, clientID: String?, retry: @Sendable () async -> Bool = { false }, window: @escaping @Sendable (URL) async throws -> URL) async throws {
        let method = clientID.map { Login(server: server, clientID: $0, tokens: nil, account: nil).method } ?? .automatic
        try await signIn(input: input, method: method, retry: retry, page: TestWindow(show: window))
    }
    func signIn(_ method: SignInMethod, window: @escaping @Sendable (URL) async throws -> URL) async throws {
        try await signIn(input: "git.test", method: method, page: TestWindow(show: window))
    }
    func merge(_ v: Pull, overriding: Bool = false, window: @escaping @Sendable (URL) async throws -> URL) async throws {
        try await merge(v, overriding: overriding, page: TestWindow(show: window))
    }
    func setUpMerging(window: @escaping @Sendable (URL) async throws -> URL) async throws {
        try await setUpMerging(page: TestWindow(show: window))
    }
}

private final class Key: LoginStore, @unchecked Sendable {
    private let lock = NSLock()
    private var content: Login?
    init(_ z: Login? = nil) { content = z }
    func read() -> Login? { lock.withLock { content } }
    func write(_ z: Login?) { lock.withLock { content = z } }
}
private final class Vault: MergeCredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var content: (Login.ID, MergeCredential)?, count = 0
    var key: String? { lock.withLock { content?.1.clientID } }
    var finger: Int { lock.withLock { count } }
    func exists(for id: Login.ID) -> Bool { lock.withLock { content?.0 == id } }
    func read(for id: Login.ID, purpose: MergePurpose) async throws -> MergeCredential? { lock.withLock { count += 1; return content?.0 == id ? content?.1 : nil } }
    func write(_ z: MergeCredential, for id: Login.ID) { lock.withLock { content = (id, z) } }
    func delete() { lock.withLock { content = nil } }
}

private func fields(_ u: URL) -> [String: String] {
    Dictionary(uniqueKeysWithValues: (URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
}
private func body(_ r: URLRequest) -> [String: String] { fields(URL(string: "x:?" + String(decoding: bodyData(r), as: UTF8.self))!) }
private func paths() -> [String] { FakeServer.requests.map { $0.url!.path() } }

private func refusal(_ scopes: String) -> Data {
    Data(#"{"message":"token does not have at least one of required scope(s), required=[read:notification], token scope=\#(scopes)","url":"x"}"#.utf8)
}
private let readScopes = "read:issue,read:repository"
private let scheme = "de.kallisto-app.lgtm://oauth/callback", home = "http://127.0.0.1"
/// What Gitea says to the invented code of the precheck.
private let good = "client is not authorized", redirectMissing = "unexpected redirect URI", confidential = "invalid empty client secret"
private func no(_ sentence: String) -> (Int, String) { (400, #"{"error":"unauthorized_client","error_description":"\#(sentence)"}"#) }
/// An own entry that has only these addresses registered.
private func only(_ urls: String...) -> @Sendable (String, String) -> (Int, String) { { _, r in no(urls.contains(r) ? good : redirectMissing) } }
/// The prechecks that reached Gitea: entry and redirect.
private func prechecks() -> [[String]] {
    FakeServer.requests.filter { $0.url!.path() == "/login/oauth/access_token" }.map(body).filter { $0["code"] == "-" }.map { [$0["client_id"] ?? "", $0["redirect_uri"] ?? ""] }
}

/// A Gitea as shipped. `knows` are its applications, `scopes` are in the refusal of the scope check: first those for reading, then those for merging.
private func install(knows: Set<String> = [giteaApp, helper], file: (Int, String) = (404, ""), precheckAnswer: @escaping @Sendable (_ id: String, _ redirect: String) -> (Int, String) = { _, _ in no(good) },
                    reading: String = readScopes, write: String = "write:repository", search: @escaping @Sendable () -> (Int, Data) = { (200, Data("[]".utf8)) },
                    merge: (Int, Data) = (200, Data())) {
    FakeServer.install { r in
        let writes = [helper, "def", "ghi"].contains { r.value(forHTTPHeaderField: "Authorization")?.hasSuffix("z-" + $0) == true }
        switch r.url!.path() {
        case "/.well-known/lgtm.json": return (file.0, [:], Data(file.1.utf8))
        case "/login/oauth/access_token":
            let f = body(r), id = f["client_id"] ?? ""
            guard knows.contains(id) else { return (400, [:], Data(#"{"error":"invalid_client"}"#.utf8)) }
            if f["grant_type"] == "authorization_code", f["code"] != "c" {
                let (c, t) = precheckAnswer(id, f["redirect_uri"] ?? "")
                return (c, [:], Data(t.utf8))
            }
            return (200, [:], try! JSONSerialization.data(withJSONObject: ["access_" + "token": "z-" + id, "refresh_" + "token": "e-" + id, "expires_in": 3600, "id_token": idToken(#"{"sub":"7"}"#)]))
        case "/api/v1/notifications/new": return (403, [:], refusal(writes ? write : reading))
        case "/api/v1/repos/issues/search": let (c, d) = search(); return (c, ["X-Total-Count": "0"], d)
        case "/api/v1/repos/search": let (c, d) = search(); return (c, ["X-Total-Count": "0"], c == 200 ? Data(#"{"ok":true,"data":[]}"#.utf8) : d)
        case "/api/v1/repos/a/b/pulls/1": return (200, [:], Data(pr.utf8))
        case "/api/v1/repos/a/b/branch_protections": return (200, [:], Data("[]".utf8))
        case "/api/v1/repos/a/b/commits/s1/status": return (200, ["X-Total-Count": "1"], Data(#"{"statuses":[{"id":1,"context":"ci","status":"success","description":null}]}"#.utf8))
        case "/api/v1/repos/a/b/pulls/1/merge": return writes ? (merge.0, [:], merge.1) : (403, [:], Data())
        default: return (404, [:], Data())
        }
    }
}
private let pr = #"{"number":1,"title":"x","html_url":"https://git.test/a/b/pulls/1","created_at":"2026-12-20T10:00:00Z","updated_at":"2026-12-20T10:00:00Z","mergeable":true,"user":{"login":"a"},"state":"open","merged":false,"head":{"sha":"s1","ref":"b"},"base":{"ref":"main"}}"#
private func pull() throws -> Pull {
    Pull(repo: "a/b", pr: try giteaDecoder().decode(PullRequest.self, from: Data(pr.utf8)), checks: [Check(context: "ci", status: "success", description: nil)], files: nil, protection: .unprotected)
}
/// Someone taps "Authorize". The window comes back the way the app catches it.
private let consent: @Sendable (URL) async throws -> URL = { u in
    let f = fields(u)
    let start = f["redirect_uri"]!.hasPrefix("http://127.0.0.1") ? "de.kallisto-app.lgtm://oauth/callback" : f["redirect_uri"]!
    return URL(string: "\(start)?code=c&state=\(f["state"]!)")!
}
private let noWindow: @Sendable (URL) async throws -> URL = { _ in Issue.record("no window expected"); throw CancellationError() }
private func session(_ f: Key, _ t: Vault? = nil) -> Session { Session(store: f, mergeStore: t, configuration: fakeNetwork, pause: .zero) }
private func login(_ id: String = giteaApp, merging: String? = nil) -> Login {
    Login(server: server, clientID: id, mergeClientID: merging, tokens: Tokens(access: "a-old", refresh: "r-old", expiry: .now.addingTimeInterval(3600), verified: true), account: 7)
}

@Suite(.crypto) struct OAuthAppTests {
    @Test func recognizesTheBuiltInOnes() {
        #expect(OAuthApp(clientID: giteaApp) == .giteaApp && OAuthApp(clientID: helper.uppercased()) == .gitCredentialOAuth)
        #expect(OAuthApp(clientID: "abc") == .own("abc") && OAuthApp(clientID: "abc").clientID == "abc")
        #expect(OAuthApp.giteaApp.clientID == giteaApp && OAuthApp.gitCredentialOAuth.clientID == helper)
        // The name is exactly like this on Gitea's page.
        #expect(OAuthApp.giteaApp.name == "Gitea App" && OAuthApp.gitCredentialOAuth.name == "git-credential-oauth" && OAuthApp.own("abc").name == nil)
        #expect(OAuthApp.giteaApp.scheme == "com.gitea.app" && OAuthApp.gitCredentialOAuth.scheme == SignIn.scheme && OAuthApp.own("x").scheme == SignIn.scheme)
    }

    @Test func eachReturnsDifferently() throws {
        func redirect(_ id: String, _ port: UInt16? = nil) -> String? { fields(SignIn(server: server, clientID: id).begin(port: port).url)["redirect_uri"] }
        #expect(redirect("abc") == "de.kallisto-app.lgtm://oauth/callback" && redirect("abc", 50123) == "http://127.0.0.1:50123")
        #expect(redirect(giteaApp) == "com.gitea.app://oauth/callback")
        #expect(redirect(helper, 50123) == "http://127.0.0.1:50123")
        // A scheme that belongs to another application does not count.
        for (id, wrong) in [(giteaApp, "de.kallisto-app.lgtm://oauth/callback"), ("abc", "com.gitea.app://oauth/callback"), (helper, "http://127.0.0.1:50123/")] {
            let a = SignIn(server: server, clientID: id), v = a.begin(port: 50123)
            #expect(throws: SignInError.wrongRedirect) { try a.code(from: URL(string: "\(wrong)?code=c&state=\(v.state)")!, attempt: v) }
        }
    }

    /// Gitea 28.0 does not authorize an entry with other scopes than it already has.
    @Test func alreadyAllowedWithOtherScopes() throws {
        let a = SignIn(server: server, clientID: giteaApp), v = a.begin(), r = "com.gitea.app://oauth/callback"
        func code(_ s: String) throws -> String { try a.code(from: URL(string: "\(r)?\(s)&state=\(v.state)")!, attempt: v) }
        #expect(throws: SignInError.otherScopes(.giteaApp)) { try code("error=server_error&error_description=a+grant+exists+with+different+scope") }
        #expect(throws: SignInError.otherScopes(.giteaApp)) { try code("error=server_error&error_description=a%20grant%20exists%20with%20different%20scope") }
        #expect(throws: SignInError.wrongRedirect) { try code("error=server_error&error_description=cannot+create+grant") }
    }
}

/// What the app answers on the port while the window is open.
@Suite(.crypto) struct PortAnswerTests {
    private let v = SignIn(server: server, clientID: helper).begin(port: 50123)
    private func answer(_ s: String) -> PortAnswer? { v.answer(to: Data(s.utf8)) }
    private func line(_ target: String, _ httpMethodName: String = "GET") -> String { "\(httpMethodName) \(target) HTTP/1.1\r\nHost: 127.0.0.1:50123\r\n\r\n" }
    private func text(_ a: PortAnswer?) -> String { String(decoding: a?.data ?? Data(), as: UTF8.self) }

    @Test func redirectsIntoTheApp() throws {
        for q in ["code=x%2By", "error=access_denied", "error=server_error&error_description=a+grant+exists"] {
            let a = try #require(answer(line("/?\(q)&state=\(v.state)")))
            #expect(a.arrived && text(a).hasPrefix("HTTP/1.1 302 "))
            #expect(text(a).contains("\r\nLocation: de.kallisto-app.lgtm://oauth/callback?\(q)&state=\(v.state)\r\n"))
            #expect(text(a).hasSuffix("\r\n\r\n") && text(a).contains("Content-Length: 0\r\n") && text(a).contains("Cache-Control: no-store\r\n"))
        }
    }

    @Test func everythingElseStaysOutside() throws {
        let s = "state=\(v.state)"
        for a in [line("/?code=c&state=wrong"), line("/?code=c"), line("/?code=c&\(s)&\(s)"), line("/?code=c&\(s)&state=wrong"), line("/favicon.ico"), line("/"),
                  line("/other?code=c&\(s)"), line("/?\(s)"), line("/?code=c&\(s)", "POST"), line("/?code=c&\(s)", "HEAD"), line("http://evil.test/?code=c&\(s)"),
                  line("//evil.test/?code=c&\(s)"), "\r\n\r\n", "GET\r\n\r\n", "\u{1}\u{2}\r\n\r\n", String(repeating: "x", count: 20_000)] {
            let r = try #require(answer(a), "\(a.prefix(60))")
            #expect(!r.arrived && text(r).hasPrefix("HTTP/1.1 404 ") && !text(r).contains("Location"), "\(a.prefix(60))")
        }
    }

    /// If the request comes in pieces, the app waits for the rest.
    @Test func waitsForTheRest() {
        let whole = line("/?code=c&state=\(v.state)")
        for n in [0, 1, 20, whole.utf8.count - 1] { #expect(v.answer(to: Data(whole.utf8.prefix(n))) == nil) }
        #expect(answer(whole)?.arrived == true)
    }

    /// Two connections: The wrong one takes nothing away from the right one.
    @Test func everyRequestCountsOnItsOwn() {
        #expect(answer(line("/?code=evil&state=x"))?.arrived == false)
        #expect(answer(line("/?code=c&state=\(v.state)"))?.arrived == true)
    }

    @Test func showsNothing() throws {
        let a = try #require(answer(line("/?code=secret&state=\(v.state)")))
        var d = ""
        dump(a, to: &d)
        for s in ["\(a)", String(reflecting: a), d] { #expect(!s.contains("secret") && !s.contains(v.state)) }
    }
}

extension NetworkTests { @Suite struct BuiltInTests {
    // MARK: Which application

    @Test func withoutAFileThroughTheGiteaApp() async throws {
        install()
        let f = Key()
        try await session(f).signIn(input: "git.test", clientID: nil) { u in
            #expect(fields(u)["client_id"] == giteaApp && fields(u)["scope"] == "read:repository read:issue openid")
            return try await consent(u)
        }
        #expect(f.read()?.clientID == giteaApp && f.read()?.tokens?.verified == true)
        // The same redirect on the page and when exchanging.
        let exchanged = FakeServer.requests.map(body).first { $0["code"] == "c" }
        #expect(exchanged?["redirect_uri"] == "com.gitea.app://oauth/callback" && exchanged?["client_id"] == giteaApp)
    }

    @Test func theFileWins() async throws {
        install(knows: ["abc", giteaApp], file: (200, #"{"client_id":"abc"}"#))
        let f = Key()
        try await session(f).signIn(input: "git.test", clientID: giteaApp, window: consent)
        #expect(f.read()?.clientID == "abc")
        #expect(paths().first == "/.well-known/lgtm.json" && prechecks() == [["abc", scheme]])
        // The file may name a built-in one, too.
        install(file: (200, #"{"client_id":"\#(giteaApp)"}"#))
        try await session(f).signIn(input: "git.test", clientID: nil) { u in
            #expect(fields(u)["redirect_uri"] == "com.gitea.app://oauth/callback")
            return try await consent(u)
        }
        #expect(f.read()?.clientID == giteaApp)
    }

    /// Signing in again passes on the stored client ID. An own one still counts, even if the file is missing.
    @Test func signInAgain() async throws {
        for (saved, redirect) in [("abc", "de.kallisto-app.lgtm://oauth/callback"), (giteaApp, "com.gitea.app://oauth/callback")] {
            install(knows: ["abc", giteaApp])
            let f = Key(login(saved))
            try await session(f).signIn(input: "git.test", clientID: saved) { u in
                #expect(fields(u)["client_id"] == saved && fields(u)["redirect_uri"] == redirect)
                return try await consent(u)
            }
            #expect(f.read()?.clientID == saved)
        }
        // If the file was added later, it counts from the next sign-in on.
        install(knows: ["abc", giteaApp], file: (200, #"{"client_id":"abc"}"#))
        let f = Key(login())
        try await session(f).signIn(input: "git.test", clientID: giteaApp, window: consent)
        #expect(f.read()?.clientID == "abc")
    }

    /// If only the device still names the entry for merging, LGTM does not read through it. Otherwise it would take `git push` away from that program.
    @Test func neverTheHelperForReading() async throws {
        install()
        let f = Key(login(helper))
        try await session(f).signIn(input: "git.test", clientID: helper) { u in
            #expect(fields(u)["client_id"] == giteaApp)
            return try await consent(u)
        }
        #expect(f.read()?.clientID == giteaApp)
    }

    @Test func missingEntryLeavesEverythingAsItWas() async throws {
        install(knows: [])
        let previously = login(), f = Key(previously)
        for id in [nil, giteaApp] {
            await #expect(throws: SignInError.appMissing(.giteaApp)) { try await session(f).signIn(input: "git.test", clientID: id, window: noWindow) }
        }
        #expect(f.read()?.id == previously.id && f.read()?.tokens != nil)
        // It goes on with an own client ID.
        install(knows: ["abc"])
        try await session(f).signIn(input: "git.test", clientID: "abc", window: consent)
        #expect(f.read()?.clientID == "abc")
    }

    /// A typo in the file must not silently lead to a foreign name.
    @Test func brokenFile() async throws {
        for text in ["{", #"{"client_id":"#, "{}", #"{"client_id":""}"#, " \n[1]", #"{"client_id":5}"#] {
            install(file: (200, text))
            await #expect(throws: SignInError.fileBroken, "\(text)") { try await session(Key()).signIn(input: "git.test", clientID: "abc", window: noWindow) }
        }
        for (code, text) in [(404, "{}"), (200, "<html>"), (200, ""), (403, ""), (303, "")] {
            install(file: (code, text))
            let f = Key()
            try await session(f).signIn(input: "git.test", clientID: nil, window: consent)
            #expect(f.read()?.clientID == giteaApp, "\(code) \(text)")
        }
    }

    // MARK: Precheck

    /// Every answer that Gitea gives to the invented code.
    @Test func precheck() async throws {
        let a = SignIn(server: server, clientID: giteaApp, configuration: fakeNetwork)
        install()
        #expect(try await a.ask(scheme) == .good)
        let r = try #require(FakeServer.requests.first)
        #expect(FakeServer.requests.count == 1 && r.httpMethod == "POST" && r.url?.absoluteString == "https://git.test/login/oauth/access_token")
        #expect(r.value(forHTTPHeaderField: "Authorization") == nil && body(r)["redirect_uri"] == scheme)
        for (sentence, state) in [(redirectMissing, SignIn.Entry.redirectMissing), (confidential, .confidential), ("Client is not authorized", .unclear), ("something new", .unclear), ("", .unclear)] {
            install(precheckAnswer: { _, _ in no(sentence) })
            #expect(try await a.ask(scheme) == state, "\(sentence)")
        }
        install(precheckAnswer: { _, _ in (400, #"{"error":"unauthorized_client"}"#) })
        #expect(try await a.ask(scheme) == .unclear)
        install(knows: [])
        #expect(try await a.ask(scheme) == .missing)
        install(precheckAnswer: { _, _ in (403, "") })
        await #expect(throws: SignInError.oauthOff) { try await a.ask(scheme) }
        // Everything else is an error and not a no.
        for (code, text) in [(500, #"{"error":"invalid_client"}"#), (502, ""), (404, ""), (400, "broken"), (400, #"{"error":"invalid_request"}"#), (429, ""), (307, ""), (200, "{}")] {
            install(precheckAnswer: { _, _ in (code, text) })
            await #expect(throws: FetchError.http(code)) { try await a.ask(scheme) }
        }
        FakeServer.install { _ in (-1009, [:], Data()) }
        await #expect(throws: URLError.self) { try await a.ask(scheme) }
    }

    @Test func precheckFollowsNoRedirect() async throws {
        FakeServer.install { r in r.url!.host() == "git.test" ? (307, ["Location": "https://evil.test/"], Data()) : (400, [:], Data(#"{"error":"unauthorized_client"}"#.utf8)) }
        await #expect(throws: FetchError.http(307)) { try await SignIn(server: server, clientID: giteaApp, configuration: fakeNetwork).ask(scheme) }
        #expect(FakeServer.requests.allSatisfy { $0.url?.host() == "git.test" })
    }

    /// Own entries: first our scheme, as on every server that is already set up. Otherwise the port.
    @Test func redirectOfOwnEntries() async throws {
        for (urls, page, asked) in [([scheme], scheme, [scheme]), ([scheme, home], scheme, [scheme]), ([home], home + ":50123", [scheme, home])] {
            for file in [(200, #"{"client_id":"abc"}"#), (404, "")] {
                install(knows: ["abc"], file: file, precheckAnswer: { _, r in no(urls.contains(r) ? good : redirectMissing) })
                let f = Key()
                try await session(f).signIn(input: "git.test", clientID: "abc") { u in
                    #expect(fields(u)["redirect_uri"] == page && fields(u)["client_id"] == "abc")
                    return try await consent(u)
                }
                #expect(f.read()?.clientID == "abc" && prechecks() == asked.map { ["abc", $0] })
                // The same address when exchanging as on the page.
                #expect(FakeServer.requests.map(body).first { $0["code"] == "c" }?["redirect_uri"] == page)
            }
        }
    }

    /// The built-in ones have exactly one redirect, and that is what LGTM asks for.
    @Test func redirectOfTheBuiltInOnes() async throws {
        install(precheckAnswer: { id, r in no(r == (id == helper ? home : "com.gitea.app://oauth/callback") ? good : redirectMissing) })
        let f = Key(), s = session(f, Vault())
        try await s.signIn(input: "git.test", clientID: nil, window: consent)
        try await s.setUpMerging(window: consent)
        #expect(prechecks() == [[giteaApp, "com.gitea.app://oauth/callback"], [helper, home]])
        // If it does not fit, there is no second attempt with another one.
        install(precheckAnswer: only("x:"))
        await #expect(throws: SignInError.redirectMissing(.giteaApp)) { try await s.signIn(input: "git.test", clientID: nil, window: noWindow) }
        #expect(prechecks().count == 1)
    }

    /// If it was typed by hand, the app names the reason, and the old login stays.
    @Test func entrySetUpWrong() async throws {
        let previously = login(), f = Key(previously)
        for (knows, sentence, error) in [(false, good, SignInError.appMissing(.own("abc"))), (true, confidential, .confidential(.own("abc"))), (true, redirectMissing, .redirectMissing(.own("abc")))] {
            install(knows: knows ? ["abc"] : [], precheckAnswer: { _, _ in no(sentence) })
            await #expect(throws: error) { try await session(f).signIn(input: "git.test", clientID: "abc", window: noWindow) }
        }
        #expect(f.read()?.id == previously.id && f.read()?.tokens != nil)
    }

    /// If it is in the file, only the operator can do something. LGTM does not fall back to the Gitea App.
    @Test func wrongEntryInTheFile() async throws {
        for (id, knows, sentence) in [("abc", false, good), ("abc", true, confidential), ("abc", true, redirectMissing), (giteaApp, false, good)] {
            install(knows: knows ? [id] : [], file: (200, #"{"client_id":"\#(id)"}"#), precheckAnswer: { _, _ in no(sentence) })
            await #expect(throws: SignInError.fileBroken, "\(sentence)") { try await session(Key()).signIn(input: "git.test", clientID: nil, window: noWindow) }
        }
        // If only the one for merging is wrong, reading works anyway. The error comes with the first merge, before the window.
        install(knows: ["abc"], file: (200, #"{"client_id":"abc","merge_client_id":"def"}"#))
        let f = Key(), s = session(f, Vault())
        try await s.signIn(input: "git.test", clientID: nil, window: consent)
        #expect(!prechecks().contains { $0[0] == "def" })
        await #expect(throws: MergeError.consent(.fileBroken)) { try await s.merge(try pull(), window: noWindow) }
        #expect(f.read()?.tokens != nil)
    }

    /// The own entry for merging also returns over the port if our scheme is missing there.
    @Test func mergingWithAnOwnEntryOverThePort() async throws {
        install(knows: ["abc", "def"], file: (200, #"{"client_id":"abc","merge_client_id":"def"}"#), precheckAnswer: only(home))
        let t = Vault()
        try await session(Key(login("abc")), t).merge(try pull()) { u in
            #expect(fields(u)["client_id"] == "def" && fields(u)["redirect_uri"] == "http://127.0.0.1:50123" && fields(u)["scope"] == "write:repository")
            return try await consent(u)
        }
        #expect(t.key == "def" && prechecks() == [["def", scheme], ["def", home]])
    }

    /// If Gitea changes its sentences, the window opens anyway: from the file with our scheme, typed by hand with the port.
    @Test func newWordingLocksNobodyOut() async throws {
        for (id, file, page) in [("abc", (200, #"{"client_id":"abc"}"#), scheme), ("abc", (404, ""), home + ":50123"), (giteaApp, (404, ""), "com.gitea.app://oauth/callback")] {
            install(knows: [id], file: file, precheckAnswer: { _, _ in no("something new") })
            let f = Key()
            try await session(f).signIn(input: "git.test", clientID: id) { u in
                #expect(fields(u)["redirect_uri"] == page)
                return try await consent(u)
            }
            #expect(f.read()?.clientID == id && prechecks().count == 1)
        }
        // First certainly without our scheme, then unclear: The port is the only thing that can still work.
        install(knows: ["abc"], precheckAnswer: { _, r in no(r == scheme ? redirectMissing : "something new") })
        try await session(Key()).signIn(input: "git.test", clientID: "abc") { u in
            #expect(fields(u)["redirect_uri"] == "http://127.0.0.1:50123")
            return try await consent(u)
        }
    }

    // MARK: Checking and choosing

    /// One GET without a token, nothing else.
    @Test func refresh() async throws {
        for (file, present) in [((200, #"{"client_id":"abc"}"#), true), ((404, ""), false), ((200, "<html>"), false), ((303, ""), false)] {
            install(file: file)
            #expect(try await session(Key(login())).configured(input: " https://git.test/ ") == present)
            let r = try #require(FakeServer.requests.first)
            #expect(FakeServer.requests.count == 1 && (r.httpMethod ?? "GET") == "GET" && r.url?.absoluteString == "https://git.test/.well-known/lgtm.json")
            #expect(r.value(forHTTPHeaderField: "Authorization") == nil)
        }
        install(file: (200, "{}"))
        await #expect(throws: SignInError.fileBroken) { try await session(Key()).configured(input: "git.test") }
        install(file: (502, ""))
        await #expect(throws: FetchError.http(502)) { try await session(Key()).configured(input: "git.test") }
        await #expect(throws: SignInError.invalidAddress) { try await session(Key()).configured(input: "http://git.test") }
        // If iOS is just asking about the local network, the app waits for the answer, exactly once.
        for (retry, requests) in [(false, 1), (true, 2)] {
            FakeServer.install { _ in (-1009, [:], Data()) }
            await #expect(throws: URLError.self) { try await session(Key()).configured(input: "git.test", retry: { retry }) }
            #expect(FakeServer.requests.count == requests)
        }
        FakeServer.install { r in r.url!.host() == "git.test" ? (302, ["Location": "https://evil.test/"], Data()) : (200, [:], Data(#"{"client_id":"x"}"#.utf8)) }
        #expect(try await !session(Key()).configured(input: "git.test") && FakeServer.requests.allSatisfy { $0.url?.host() == "git.test" })
    }

    /// Both typed ones are checked before a window opens. Signing in only uses the one for reading.
    @Test func ownClientIDs() async throws {
        install(knows: ["abc", "def"], precheckAnswer: only(home))
        let f = Key()
        try await session(f).signIn(.own(reading: " ABC\n", merging: "Def ")) { u in
            #expect(fields(u)["client_id"] == "abc" && fields(u)["scope"] == "read:repository read:issue openid")
            return try await consent(u)
        }
        #expect(f.read()?.clientID == "abc" && f.read()?.mergeClientID == "def")
        #expect(prechecks() == [["abc", scheme], ["abc", home], ["def", scheme], ["def", home]])

        for (knows, wrong) in [(["def"], "abc"), (["abc"], "def"), ([], "abc")] {
            install(knows: Set(knows))
            let g = Key()
            await #expect(throws: SignInError.appMissing(.own(wrong))) { try await session(g).signIn(.own(reading: "abc", merging: "def"), window: noWindow) }
            #expect(g.read() == nil)
        }
    }

    @Test func itTakesTwoOwnOnes() async throws {
        let builtIn = [giteaApp, helper, "e90ee53c-94e2-48ac-9358-a874fb9e0662", "d57cb8c4-630c-4168-8324-ec79935e18d4", "75a9ec3e-42b5-40cb-9144-9ea96ecd56a6"]
        #expect(OAuthApp.builtIn == Set(builtIn))
        for (l, m) in [("abc", "abc"), ("abc", "ABC ")] + builtIn.flatMap({ [($0, "abc"), ("abc", $0.uppercased())] }) {
            install(knows: ["abc"])
            await #expect(throws: SignInError.notYourOwn, "\(l) \(m)") { try await session(Key()).signIn(.own(reading: l, merging: m), window: noWindow) }
            #expect(prechecks().isEmpty)
        }
    }

    /// The file also counts if it only arrived after checking. If it is suddenly missing, LGTM does not silently take the Gitea App.
    @Test func theFileAlwaysCounts() async throws {
        for method in [SignInMethod.configured, .automatic, .own(reading: "uvw", merging: "xyz")] {
            install(knows: ["abc", giteaApp], file: (200, #"{"client_id":"abc"}"#))
            let f = Key()
            try await session(f).signIn(method, window: consent)
            #expect(f.read()?.clientID == "abc" && f.read()?.mergeClientID == nil && prechecks() == [["abc", scheme]])
        }
        install()
        await #expect(throws: SignInError.noLongerConfigured) { try await session(Key()).signIn(.configured, window: noWindow) }
        #expect(prechecks().isEmpty)
    }

    /// Merging goes through the typed one. The file only comes first if it belongs to the login and names one itself.
    @Test func mergingWithTheTypedOne() async throws {
        for (file, expected) in [((404, ""), "def"), ((200, #"{"client_id":"abc"}"#), "def"), ((200, #"{"client_id":"ABC","merge_client_id":"ghi"}"#), "ghi"),
                                  ((200, #"{"client_id":"xyz","merge_client_id":"ghi"}"#), "def")] {
            install(knows: ["abc", "def", "ghi", helper], file: file)
            let t = Vault()
            try await session(Key(login("abc", merging: "def")), t).setUpMerging { u in
                #expect(fields(u)["client_id"] == expected && fields(u)["scope"] == "write:repository")
                return try await consent(u)
            }
            #expect(t.key == expected)
        }
        install(knows: ["abc", helper])
        await #expect(throws: MergeError.consent(.appMissing(.own("def")))) { try await session(Key(login("abc", merging: "def")), Vault()).setUpMerging(window: noWindow) }
    }

    /// Earlier logins only know the one for reading.
    @Test func oldLoginsStay() throws {
        var j = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(login("abc", merging: "def"))) as? [String: Any])
        #expect(try JSONDecoder().decode(Login.self, from: JSONSerialization.data(withJSONObject: j)).method == .own(reading: "abc", merging: "def"))
        #expect(j.removeValue(forKey: "mergeClientID") != nil)
        let old = try JSONDecoder().decode(Login.self, from: JSONSerialization.data(withJSONObject: j))
        #expect(old.method == .own(reading: "abc", merging: nil) && old.mergeClientID == nil && old.tokens != nil)
        #expect(login().method == .automatic && login(helper).method == .automatic)
    }

    // MARK: Scope check

    /// Demands exactly the requested scopes, in any order. Only one more is fine: `write:issue`, because someone may have allowed it on another device, and in
    /// Gitea that counts for every device.
    @Test(arguments: [("read:issue,read:repository", nil), ("read:repository,read:issue", nil), ("read:issue,write:repository", .tooManyScopes), ("all", .tooManyScopes),
                      ("read:issue,read:repository,read:user", .tooManyScopes), ("read:issue", .missingScopes), ("", .missingScopes),
                      ("read:repository,write:issue", nil), ("read:issue,read:repository,write:issue", nil), ("write:issue", .missingScopes),
                      ("write:issue,write:repository", .tooManyScopes), ("read:repository,read:user,write:issue", .tooManyScopes), ("public-only,read:repository,write:issue", .missingScopes),
                      ("public-only,read:issue,read:repository", .missingScopes)] as [(String, SignInError?)])
    func scopesProbe(_ scopes: String, _ error: SignInError?) async throws {
        install(reading: scopes)
        let f = Key()
        do {
            try await session(f).signIn(input: "git.test", clientID: nil, window: consent)
            #expect(error == nil && f.read()?.tokens?.verified == true)
        } catch let e as SignInError { #expect(e == error && f.read()?.tokens?.verified != true) }
    }

    /// For merging it stays with the one scope.
    @Test(arguments: ["write:issue,write:repository", "read:issue,write:repository"]) func mergingTakesNothingElse(_ scopes: String) async throws {
        install(write: scopes)
        let t = Vault()
        await #expect(throws: MergeError.consent(.tooManyScopes)) { try await session(Key(login()), t).setUpMerging(window: consent) }
        #expect(t.key == nil)
    }

    /// If Gitea does not name the scopes, only the no counts.
    @Test func withoutAWordTheStatusCounts() async throws {
        for text in ["", "{}", #"{"message":"forbidden"}"#, "<html>"] {
            FakeServer.install { _ in (403, [:], Data(text.utf8)) }
            let t = Tokens(access: "a", refresh: "b", expiry: .now.addingTimeInterval(3600))
            #expect(try await SignIn(server: server, clientID: "abc", configuration: fakeNetwork).ready(t) { _ in } == "a")
        }
    }

    /// Another program has changed the scopes of the entry. LGTM notices at once, not only at the next refresh.
    @Test func missingScopeWhileLoadingVerifiesAtOnce() async throws {
        install(reading: "read:repository", search: { (403, refusal("read:repository")) })
        let f = Key(login())
        await #expect(throws: SignInError.missingScopes) { try await session(f).load() }
        #expect(f.read() != nil && f.read()?.tokens == nil)
        #expect(paths().last == "/api/v1/notifications/new" && paths().dropLast().allSatisfy { $0.hasPrefix("/api/v1/repos/") })
        // If the scopes are right, the user stays signed in and sees the actual error. The same goes for any other 403.
        for (cause, probes) in [(refusal(readScopes), 1), (Data(#"{"message":"user should have admin rights"}"#.utf8), 0)] {
            install(search: { (403, cause) })
            let g = Key(login())
            await #expect(throws: FetchError.http(403)) { try await session(g).load() }
            #expect(g.read()?.tokens != nil && paths().filter { $0.hasSuffix("/notifications/new") }.count == probes)
        }
    }

    // MARK: Merging

    @Test func mergingThroughTheHelper() async throws {
        // Even if there is a file by now: Merging follows the login.
        for file in [(404, ""), (200, #"{"client_id":"abc","merge_client_id":"def"}"#)] {
            install(file: file)
            let t = Vault(), s = session(Key(login()), t)
            try await s.merge(try pull()) { u in
                #expect(fields(u)["client_id"] == helper && fields(u)["scope"] == "write:repository" && fields(u)["redirect_uri"] == "http://127.0.0.1:50123")
                return try await consent(u)
            }
            #expect(t.key == helper && t.finger == 1)
            #expect(FakeServer.requests.map(body).first { $0["code"] == "c" }?["redirect_uri"] == "http://127.0.0.1:50123")
            #expect(paths().filter { $0.hasSuffix("/merge") }.count == 1)
            // After that the finger is enough.
            try await s.merge(try pull(), window: noWindow)
            #expect(t.finger == 2)
        }
    }

    /// LGTM never silently takes someone else's entry. The operator has reading go through the Gitea App, but has an own one for merging. Then that one counts.
    @Test func theFileNamesTheGiteaAppAndAnOwnOneForMerging() async throws {
        let z = login()
        for id in [giteaApp, giteaApp.uppercased()] {
            let t = Vault()
            install(knows: [giteaApp, "def", helper], file: (200, #"{"client_id":"\#(id)","merge_client_id":"def"}"#))
            try await session(Key(z), t).setUpMerging { u in
                #expect(fields(u)["client_id"] == "def" && fields(u)["scope"] == "write:repository")
                return try await consent(u)
            }
            #expect(t.key == "def")
        }
        // If the operator names none, it stays with the helper. LGTM never uses the same one for both.
        let t = Vault()
        install(file: (200, #"{"client_id":"\#(giteaApp)"}"#))
        try await session(Key(z), t).setUpMerging(window: consent)
        #expect(t.key == helper)
        install(file: (200, #"{"client_id":"\#(giteaApp)","merge_client_id":"\#(giteaApp)"}"#))
        await #expect(throws: MergeError.notSetUp) { try await session(Key(z), Vault()).setUpMerging(window: noWindow) }
    }

    @Test func ownAppNeverMergesThroughTheHelper() async throws {
        for file in [(404, ""), (200, #"{"client_id":"abc"}"#)] {
            install(file: file)
            await #expect(throws: MergeError.notSetUp) { try await session(Key(login("abc")), Vault()).merge(try pull(), window: noWindow) }
        }
        install(file: (200, "{"))
        await #expect(throws: MergeError.consent(.fileBroken)) { try await session(Key(login("abc")), Vault()).merge(try pull(), window: noWindow) }
        // If the operator names it, it counts.
        install(file: (200, #"{"client_id":"abc","merge_client_id":"\#(helper)"}"#))
        let t = Vault()
        try await session(Key(login("abc")), t).merge(try pull(), window: consent)
        #expect(t.key == helper)
    }

    @Test func onlyTheHelperIsMissing() async throws {
        install(knows: [giteaApp])
        let f = Key(login()), s = session(f, Vault())
        await #expect(throws: MergeError.consent(.appMissing(.gitCredentialOAuth))) { try await s.merge(try pull(), window: noWindow) }
        await #expect(throws: MergeError.consent(.appMissing(.gitCredentialOAuth))) { try await s.setUpMerging(window: noWindow) }
        #expect(f.read()?.tokens != nil)
    }

    @Test func tooMuchOrTooLittleForMerging() async throws {
        for (scopes, error) in [("all", SignInError.tooManyScopes), ("read:repository", .missingScopes)] {
            install(write: scopes)
            let t = Vault()
            await #expect(throws: MergeError.consent(error)) { try await session(Key(login()), t).merge(try pull(), window: consent) }
            #expect(t.key == nil && !paths().contains { $0.hasSuffix("/merge") })
        }
    }

    /// If another program has taken scopes away from the merge credential, LGTM asks for consent again right away.
    @Test func tooLittleWhenMergingAsksAgain() async throws {
        let z = login(), t = Vault(), s = session(Key(z), t), asked = Counter()
        t.write(MergeCredential(clientID: helper, refresh: "e"), for: z.id)
        install()
        let real = FakeServer.answer
        FakeServer.install { r in
            r.url!.path() == "/api/v1/notifications/new" && asked.state == 0 ? (403, [:], refusal("read:repository")) : real(r)
        }
        try await s.merge(try pull()) { u in asked.increment(); return try await consent(u) }
        #expect(asked.state == 1 && paths().filter { $0.hasSuffix("/merge") }.count == 1)
        // If only Gitea notices during the merge, the credential is gone and nothing is merged.
        install(merge: (403, refusal("read:repository")))
        await #expect(throws: MergeError.consent(.missingScopes)) { try await s.merge(try pull(), window: noWindow) }
        #expect(t.key == nil && paths().filter { $0.hasSuffix("/merge") }.count == 1)
    }

    /// If the read token loses its scope while the override is running, the consent for merging is still good.
    @Test func missingReadScopeKeepsTheConsent() async throws {
        let z = login(), t = Vault(), f = Key(z)
        t.write(MergeCredential(clientID: helper, refresh: "e"), for: z.id)
        install(reading: "read:issue", merge: (405, Data(#"{"message":"Changed protected files"}"#.utf8)))
        let real = FakeServer.answer
        FakeServer.install { r in
            let merged = FakeServer.requests.contains { $0.url!.path().hasSuffix("/merge") }
            return merged && r.httpMethod != "POST" && r.url!.path().hasSuffix("/pulls/1") ? (403, [:], refusal("read:issue")) : real(r)
        }
        await #expect(throws: SignInError.missingScopes) { try await session(f, t).merge(try pull(), overriding: true, window: noWindow) }
        #expect(t.key == helper && f.read()?.tokens == nil && paths().filter { $0.hasSuffix("/merge") }.count == 1)
    }

    /// Neither code nor `state` nor token, whatever makes it fail.
    @Test func messagesRevealNothing() async throws {
        let seen = Recorder()
        func fails(_ answer: @escaping @Sendable (String) -> String) async {
            do {
                try await session(Key()).signIn(input: "git.test", clientID: nil) { u in
                    seen.state = fields(u)["state"]!
                    return URL(string: "com.gitea.app://oauth/callback?" + answer(seen.state))!
                }
                Issue.record("should have failed")
            } catch {
                var d = "\(error) \(String(reflecting: error))"
                dump(error, to: &d)
                for s in ["secretcode", seen.state, "z-" + giteaApp, "e-" + giteaApp] { #expect(!d.contains(s)) }
            }
        }
        install()
        await fails { "code=secretcode&state=\($0)x" }
        await fails { "error=server_error&error_description=secretcode&state=\($0)" }
        await fails { "error=server_error&error_description=a+grant+exists+with+different+scope&code=secretcode&state=\($0)" }
        // The fake does not accept the code, so the exchange fails.
        await fails { "code=secretcode&state=\($0)" }
        install(reading: "all")
        await fails { "code=c&state=\($0)" }
        install(reading: "read:issue")
        await fails { "code=c&state=\($0)" }
    }
} }

private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var s = ""
    var state: String { get { lock.withLock { s } } set { lock.withLock { s = newValue } } }
}
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var state: Int { lock.withLock { n } }
    func increment() { lock.withLock { n += 1 } }
}
