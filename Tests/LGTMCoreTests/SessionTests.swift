import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import LGTMCore

private final class Key: LoginStore, @unchecked Sendable {
    private let lock = NSLock()
    private var content: Login?
    init(_ z: Login? = nil) { content = z }
    func read() -> Login? { lock.withLock { content } }
    func write(_ z: Login?) { lock.withLock { content = z } }
}
private let server = Server(input: "git.test")!
private func login(expiry: Date = .now.addingTimeInterval(3600)) -> Login {
    Login(server: server, clientID: "abc", tokens: Tokens(access: "old", refresh: "refresh-old", expiry: expiry, verified: true), account: 7)
}
private func session(_ f: Key) -> Session { Session(store: f, configuration: fakeNetwork) }
private let fresh = #"{"id_token":"\#(idToken(#"{"sub":"7"}"#))","access_token":"new","expires_in":3600,"refresh_token":"refresh-new"}"#

/// A Gitea without open pull requests. `valid` are the tokens it accepts; `onToken` runs while it hands one out.
private func install(valid: Set<String> = ["new"], token: (Int, String) = (200, fresh), probe: Int = 403,
                    file: (Int, String) = (200, #"{"client_id":"abc"}"#), onToken: @escaping @Sendable () -> Void = {}) {
    FakeServer.install { r in
        switch r.url!.path() {
        case "/.well-known/lgtm.json": return (file.0, [:], Data(file.1.utf8))
        case "/login/oauth/access_token" where precheckResponse(r) != nil: return precheckResponse(r)!
        case "/login/oauth/access_token": onToken(); return (token.0, [:], Data(token.1.utf8))
        case "/api/v1/notifications/new": return (probe, [:], Data("{}".utf8))
        case "/api/v1/repos/issues/search":
            let t = r.value(forHTTPHeaderField: "Authorization")?.replacingOccurrences(of: "token ", with: "") ?? ""
            return valid.contains(t) ? (200, ["X-Total-Count": "0"], Data("[]".utf8)) : (401, [:], Data())
        case "/api/v1/repos/search":
            let t = r.value(forHTTPHeaderField: "Authorization")?.replacingOccurrences(of: "token ", with: "") ?? ""
            return valid.contains(t) ? (200, ["X-Total-Count": "0"], Data(#"{"ok":true,"data":[]}"#.utf8)) : (401, [:], Data())
        default: return (404, [:], Data())
        }
    }
}
private func paths() -> [String] { FakeServer.requests.map { $0.url!.path() } }
private extension Session {
    /// Both start on the actor, one after the other. So the second asks while the first is still waiting, every time.
    func askTogether(_ z: Login, refused: String) async throws -> [String] {
        let first = Task { try await token(z) }, second = Task { try await token(z, refused: refused) }
        return [try await first.value, try await second.value]
    }
}
private func refreshes() -> Int { paths().count { $0 == "/login/oauth/access_token" } }
private final class Leaving: @unchecked Sendable { var task: Task<Void, any Error>? }
/// The consent window in which someone agrees.
private let consent: @Sendable (URL) async throws -> URL = { u in
    let state = URLComponents(url: u, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == "state" }!.value!
    return URL(string: "de.kallisto-app.lgtm://oauth/callback?code=c&state=\(state)")!
}

extension NetworkTests { @Suite struct SessionTests {
    @Test func signsIn() async throws {
        install()
        let f = Key()
        try await session(f).signIn(input: " https://git.test/ ", clientID: nil) { u in
            #expect(u.absoluteString.hasPrefix("https://git.test/login/oauth/authorize?client_id=abc&"))
            return try await consent(u)
        }
        let z = try #require(f.read())
        #expect(z.server == server && z.clientID == "abc" && z.tokens?.access == "new" && z.tokens?.verified == true && z.account == 7)
        #expect(!String(decoding: try JSONEncoder().encode(z), as: UTF8.self).contains("signature"))
        #expect(try await session(f).load().pulls.isEmpty)
    }

    /// iOS often refuses the first request into the local network while it is still asking whether the app may do that. Nobody should have to tap "Sign
    /// in" again afterwards.
    @Test func triesAgainAfterTheNetworkPrompt() async throws {
        install()
        let real = FakeServer.answer
        FakeServer.install { r in FakeServer.requests.count == 1 ? (-1009, [:], Data()) : real(r) }
        let f = Key()
        try await session(f).signIn(input: "git.test", clientID: nil, retry: { true }, window: consent)
        #expect(f.read()?.tokens?.access == "new")
        #expect(paths().prefix(3) == ["/.well-known/lgtm.json", "/.well-known/lgtm.json", "/login/oauth/access_token"])
    }

    /// Without a prompt from iOS the error comes at once, and there is never more than a second attempt.
    @Test func otherwiseTheNetworkErrorComesAtOnce() async throws {
        for (retry, requests) in [(false, 1), (true, 2)] {
            FakeServer.install { _ in (-1009, [:], Data()) }
            await #expect(throws: URLError.self) {
                try await session(Key()).signIn(input: "git.test", clientID: nil, retry: { retry }, window: consent)
            }
            #expect(FakeServer.requests.count == requests)
        }
        // Here the server has answered, the network is not the problem.
        install(file: (502, ""))
        await #expect(throws: FetchError.http(502)) {
            try await session(Key()).signIn(input: "git.test", clientID: nil, retry: { Issue.record("no network prompt"); return true }, window: consent)
        }
        #expect(FakeServer.requests.count == 1)
    }

    @Test func wrongAddressAsksNobody() async {
        install()
        await #expect(throws: SignInError.invalidAddress) {
            try await session(Key()).signIn(input: "http://git.test", clientID: nil, window: consent)
        }
        #expect(FakeServer.requests.isEmpty)
    }

    /// Canceled, a foreign redirect or too many scopes: What was valid before stays.
    @Test func failedSignInChangesNothing() async {
        let previously = login(), f = Key(previously)
        install()
        await #expect(throws: CancellationError.self) {
            try await session(f).signIn(input: "git.test", clientID: nil) { _ in throw CancellationError() }
        }
        await #expect(throws: SignInError.wrongRedirect) {
            try await session(f).signIn(input: "git.test", clientID: nil) { _ in URL(string: "de.kallisto-app.lgtm://oauth/callback?code=c&state=x")! }
        }
        install(probe: 200)
        await #expect(throws: SignInError.tooManyScopes) {
            try await session(f).signIn(input: "git.test", clientID: nil, window: consent)
        }
        #expect(f.read()?.id == previously.id && f.read()?.tokens?.access == "old")
    }

    /// Without the number of the account the app could only load everything the server gives out.
    @Test(arguments: [nil, #"{"sub":"0"}"#, #"{"sub":"dom"}"#]) func noSignInWithoutAnAccountID(content: String?) async {
        let previously = login(), f = Key(previously)
        let id = content.map { #","id_"# + #"token":"\#(idToken($0))""# } ?? ""
        install(token: (200, #"{"access_"# + #"token":"new","expires_in":3600,"refresh_"# + #"token":"r"\#(id)}"#))
        await #expect(throws: SignInError.accountUnknown) { try await session(f).signIn(input: "git.test", clientID: nil, window: consent) }
        #expect(f.read()?.id == previously.id && f.read()?.tokens?.access == "old" && f.read()?.account == 7)
    }

    /// If another program authorizes the same entry without `openid`, the `id_token` is missing at the next refresh.
    @Test func refreshingWithoutIdTokenWorks() async throws {
        install(token: (200, #"{"access_"# + #"token":"new","expires_in":3600,"refresh_"# + #"token":"r"}"#))
        let f = Key(login(expiry: .distantPast))
        #expect(try await session(f).load().pulls.isEmpty)
        #expect(f.read()?.account == 7 && f.read()?.tokens?.access == "new")
    }

    /// Up to version 198 the number was not stored. The server stays, so that one button is enough.
    @Test func oldLoginWithoutAccountHasToSignInAgain() async throws {
        var old = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(login())) as? [String: Any])
        #expect(old.removeValue(forKey: "konto") != nil)
        let f = Key(try JSONDecoder().decode(Login.self, from: JSONSerialization.data(withJSONObject: old)))
        install()
        await #expect(throws: SignInError.signInAgain) { try await session(f).load() }
        #expect(FakeServer.requests.isEmpty && f.read()?.server == server && f.read()?.tokens == nil)
    }

    /// "Recently merged" refreshes a rejected token like normal loading does, and only signs out if that does not work.
    @Test func historyReportsAnExpiredLogin() async throws {
        install()
        let f = Key(login()), a = RepoLevels(server: "git.test")
        var r = MergeHistory()
        try await session(f).loadMore(&r, a)
        #expect(r.finished && r.list.isEmpty && f.read()?.tokens?.access == "new")
        install(valid: [], token: (400, #"{"error":"invalid_grant"}"#))
        var s = MergeHistory()
        await #expect(throws: SignInError.signInAgain) { try await session(f).loadMore(&s, a) }
        #expect(!s.finished && s.list.isEmpty)
    }

    @Test func noRequestWithoutALogin() async {
        install()
        var z = login(); z.tokens = nil
        for f in [Key(), Key(z)] { await #expect(throws: SignInError.signInAgain) { try await session(f).load() } }
        #expect(FakeServer.requests.isEmpty)
    }

    /// A token can become invalid before its time. Then refresh once, do not sign out right away.
    @Test func rejectedTokenIsRefreshed() async throws {
        install()
        let f = Key(login())
        let m = Transcript()
        _ = try await session(f).load(RepoLevels(server: ""), including: []) { await m.take($0) }
        #expect(await m.short == ["expected "])
        let p = paths(), i = try #require(p.firstIndex(of: "/login/oauth/access_token"))
        #expect(i > 0 && p[..<i].allSatisfy { $0.hasSuffix("/search") } && p[i + 1] == "/api/v1/notifications/new")
        // After that everything once: the user's own repositories and the four searches for what concerns them.
        #expect(p[(i + 2)...].filter { $0 == "/api/v1/repos/issues/search" }.count == 4 && p[(i + 2)...].filter { $0 == "/api/v1/repos/search" }.count == 1)
        #expect(f.read()?.tokens?.access == "new")
    }

    @Test func refreshesAtMostOnce() async {
        install(valid: [])
        let f = Key(login())
        await #expect(throws: FetchError.http(401)) { try await session(f).load() }
        #expect(paths().filter { $0 == "/login/oauth/access_token" }.count == 1)
    }

    /// Back in the app, the list and the board load at the same time. Some servers take each refresh token only once, and a second refresh would sign the user
    /// out.
    @Test(arguments: [true, false]) func refreshesOnceForEveryoneWhoAsks(expired: Bool) async throws {
        install()
        let usual = FakeServer.answer
        FakeServer.install { r in
            guard r.url!.path() == "/login/oauth/access_token" else { return usual(r) }
            // Long enough for everyone to notice that the old one is no good.
            Thread.sleep(forTimeInterval: 0.1)
            return refreshes() == 1 ? usual(r) : (400, [:], Data(#"{"error":"invalid_grant"}"#.utf8))
        }
        let f = Key(expired ? login(expiry: .distantPast) : login()), s = session(f)
        async let a = s.load(), b = s.load(), c = s.load()
        #expect(try await [a, b, c].allSatisfy { $0.pulls.isEmpty && $0.notLoaded.isEmpty })
        #expect(refreshes() == 1 && f.read()?.tokens?.access == "new")
        // The next one is a refresh of its own again.
        _ = try await s.load()
        #expect(refreshes() == 1)
    }

    /// The refusal arrives when someone else has already refreshed. The new token is good, so it is not refreshed once more.
    @Test func lateRefusalTakesTheNewToken() async throws {
        install()
        let f = Key(login()), s = session(f)
        let used = try await s.withGitea { g in
            guard g.token == "old" else { return g.token }
            _ = try await s.load()
            throw FetchError.http(401)
        }
        #expect(used == "new" && refreshes() == 1)
    }

    /// One is just getting the stored token, which still looks good, when another comes back with it refused. Waiting for the same would return the refused one.
    @Test func refusedTokenDoesNotComeBack() async throws {
        install()
        let z = login(), f = Key(z)
        #expect(try await session(f).askTogether(z, refused: "old") == ["old", "new"])
        #expect(refreshes() == 1 && f.read()?.tokens?.access == "new")
    }

    /// Someone leaves the page while the token is on its way. If the answer got lost, the old one might be used up already.
    @Test func leavingDoesNotLoseTheNewToken() async throws {
        let leaving = Leaving()
        install { leaving.task?.cancel() }
        let f = Key(login(expiry: .distantPast)), s = session(f)
        leaving.task = Task { try await Task.sleep(for: .milliseconds(50)); _ = try await s.load() }
        await #expect(throws: (any Error).self) { try await leaving.task!.value }
        #expect(f.read()?.tokens?.access == "new")
        #expect(try await s.load().pulls.isEmpty && refreshes() == 1)
    }

    /// Revoked in Gitea: The tokens are gone, but server and client ID stay, so that one button is enough.
    @Test func revokedMeansSigningInAgain() async {
        install(token: (400, #"{"error":"invalid_grant"}"#))
        let previously = login(), f = Key(previously)
        await #expect(throws: SignInError.signInAgain) { try await session(f).load() }
        #expect(f.read()?.id == previously.id && f.read()?.server == server && f.read()?.tokens == nil)
    }

    @Test func tooManyScopesWhenRefreshingDiscardsIt() async {
        install(probe: 200)
        let f = Key(login(expiry: .distantPast))
        await #expect(throws: SignInError.tooManyScopes) { try await session(f).load() }
        #expect(f.read() != nil && f.read()?.tokens == nil)
    }

    @Test func outageKeepsTheLogin() async {
        install(token: (502, ""))
        let f = Key(login(expiry: .distantPast))
        await #expect(throws: FetchError.http(502)) { try await session(f).load() }
        #expect(f.read()?.tokens?.refresh == "refresh-old")
    }

    /// Signing out while a token is on its way: It must not be in the keychain again afterwards.
    @Test func signingOutWins() async {
        let f = Key(login(expiry: .distantPast))
        install { f.write(nil) }
        await #expect(throws: CancellationError.self) { try await session(f).load() }
        #expect(f.read() == nil)
    }

    @Test func oldRefreshDoesNotOverwriteANewLogin() async {
        let new = login()
        for answer in [(200, fresh), (400, #"{"error":"invalid_grant"}"#)] {
            let f = Key(login(expiry: .distantPast))
            install(token: answer) { f.write(new) }
            _ = try? await session(f).load()
            #expect(f.read()?.id == new.id && f.read()?.tokens?.access == "old")
        }
    }

    @Test func loginSurvivesBeingStored() throws {
        let z = login(), putBack = try JSONDecoder().decode(Login.self, from: JSONEncoder().encode(z))
        #expect(putBack.id == z.id && putBack.server == z.server && putBack.clientID == "abc" && putBack.tokens?.refresh == "refresh-old")
        #expect(!"\(z)".contains("refresh-old"))
        #expect(z.server.display == "git.test" && Server(input: "git.test:8443")?.display == "git.test:8443")
    }
} }
