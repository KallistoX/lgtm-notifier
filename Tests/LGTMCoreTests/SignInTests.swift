import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import LGTMCore

private let read = "read:repository read:issue openid"
/// As Gitea sends it: three parts, the middle one is JSON. LGTM does not check the signature.
func idToken(_ content: String) -> String {
    let middle = Data(content.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    return "header.\(middle).signature"
}
private func signIn() -> SignIn {
    SignIn(server: Server(input: "git.test")!, clientID: "abc", configuration: fakeNetwork)
}
private func tokens(expiry: Date = .now.addingTimeInterval(3600), verified: Bool = true) -> Tokens {
    Tokens(access: "access-old", refresh: "refresh-old", expiry: expiry, verified: verified)
}
private let tokenResponse = Data(#"{"access_token":"access-new","token_type":"bearer","expires_in":3600,"refresh_token":"refresh-new"}"#.utf8)

/// A Gitea that hands out tokens and answers the scope check with `probe`.
private func install(token: (Int, Data) = (200, tokenResponse), probe: Int = 403) {
    FakeServer.install { r in
        switch r.url!.path() {
        case "/login/oauth/access_token": (token.0, [:], token.1)
        case "/api/v1/notifications/new": (probe, [:], Data("{}".utf8))
        default: (404, [:], Data())
        }
    }
}
private func fields(_ u: URL) -> [String: String] {
    Dictionary(uniqueKeysWithValues: (URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
}
private func body(_ r: URLRequest) -> [String: String] {
    fields(URL(string: "x:?" + String(decoding: bodyData(r), as: UTF8.self))!)
}

@Suite struct ServerTests {
    @Test(arguments: ["git.test", " https://git.test/ ", "https://GIT.test", "HTTPS://git.test"])
    func takesAddress(_ s: String) { #expect(Server(input: s)?.base.absoluteString == "https://git.test") }

    @Test func keepsThePort() { #expect(Server(input: "git.test:8443")?.base.absoluteString == "https://git.test:8443") }

    @Test(arguments: ["", "   ", "http://git.test", "ftp://git.test", "https://", "https://me@git.test", "me:pw@git.test",
                      "git.test/path", "https://git.test/?a=b", "https://git.test/#x", "git test"])
    func refuses(_ s: String) { #expect(Server(input: s) == nil) }
}

@Suite(.crypto) struct SignInValuesTests {
    /// Example from RFC 7636, appendix B.
    @Test func pkce() {
        #expect(SignIn.checksum("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk") == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    @Test func everySignInIsNew() {
        let a = signIn().begin(), b = signIn().begin()
        #expect(a.state != b.state && a.verifier != b.verifier)
        #expect(a.verifier.count >= 43 && a.state.count >= 43)
    }

    /// One unknown word in the scopes gives full access in Gitea. That is why the exact wording is here.
    @Test func requestsExactlyReadScopes() {
        let v = signIn().begin(), f = fields(v.url)
        #expect(v.url.absoluteString.hasPrefix("https://git.test/login/oauth/authorize?"))
        #expect(f == ["client_id": "abc", "redirect_uri": "de.kallisto-app.lgtm://oauth/callback", "response_type": "code",
                      "scope": read, "state": v.state, "code_challenge": SignIn.checksum(v.verifier),
                      "code_challenge_method": "S256"])
        #expect(!v.url.absoluteString.contains(v.verifier))
    }

    @Test func redirect() throws {
        let a = signIn(), v = a.begin(), r = "de.kallisto-app.lgtm://oauth/callback"
        func code(_ s: String) throws -> String { try a.code(from: URL(string: s)!, attempt: v) }
        #expect(try code("\(r)?code=xyz&state=\(v.state)") == "xyz")
        #expect(throws: SignInError.canceled) { try code("\(r)?error=access_denied&state=\(v.state)") }
        for wrong in ["\(r)?code=xyz&state=wrong", "\(r)?code=xyz", "\(r)?state=\(v.state)", "\(r)?code=&state=\(v.state)",
                       "\(r)?code=a&code=b&state=\(v.state)", "\(r)?error=server_error&state=\(v.state)",
                       "de.kallisto-app.lgtm://other/callback?code=xyz&state=\(v.state)", "https://evil.test/?code=xyz&state=\(v.state)"] {
            #expect(throws: SignInError.wrongRedirect, "\(wrong)") { try code(wrong) }
        }
    }

    /// Messages and logs must never show a token.
    @Test func tokensDoNotShowThemselves() {
        let t = tokens()
        var dump = ""
        Swift.dump(t, to: &dump)
        for s in ["\(t)", String(reflecting: t), dump, "\(signIn().begin())"] {
            #expect(!s.contains("old") && !s.contains("secret:"), "\(s)")
        }
    }
}

extension NetworkTests { @Suite struct SignInTests {
    @Test func setupFromTheFile() async throws {
        FakeServer.install { _ in (200, [:], Data(#"{"client_id":"abc","merge_client_id":"def"}"#.utf8)) }
        let s = Server(input: "git.test")!
        #expect(try await s.setup(configuration: fakeNetwork) == ServerSetup(clientId: "abc", mergeClientId: "def"))
        #expect(FakeServer.requests.map { $0.url?.absoluteString } == ["https://git.test/.well-known/lgtm.json"])
        FakeServer.install { _ in (200, [:], Data(#"{"client_id":"abc"}"#.utf8)) }
        #expect(try await s.setup(configuration: fakeNetwork)?.mergeClientId == nil)
    }

    /// Then the app takes an entry that Gitea ships with. An outage is something else.
    @Test func noSetupWithoutAFile() async throws {
        let s = Server(input: "git.test")!
        for (code, text) in [(404, ""), (200, "<html>"), (303, "")] {
            FakeServer.install { r in
                r.url!.host() == "git.test" ? (code, ["Location": "https://evil.test/"], Data(text.utf8))
                    : (200, [:], Data(#"{"client_id":"evil"}"#.utf8))
            }
            #expect(try await s.setup(configuration: fakeNetwork) == nil)
        }
        FakeServer.install { _ in (502, [:], Data()) }
        await #expect(throws: FetchError.http(502)) { try await s.setup(configuration: fakeNetwork) }
    }

    @Test func exchangesTheCode() async throws {
        install()
        let a = signIn(), v = a.begin()
        let (t, account) = try await a.exchange(code: "x+y&z", attempt: v)
        #expect(account == nil)
        #expect(t.access == "access-new" && t.refresh == "refresh-new" && !t.verified)
        #expect(abs(t.expiry.timeIntervalSinceNow - 3600) < 30)
        let r = try #require(FakeServer.requests.first)
        #expect(FakeServer.requests.count == 1 && r.httpMethod == "POST")
        #expect(r.url?.absoluteString == "https://git.test/login/oauth/access_token")
        #expect(body(r) == ["client_id": "abc", "grant_type": "authorization_code", "code": "x+y&z",
                               "redirect_uri": "de.kallisto-app.lgtm://oauth/callback", "code_verifier": v.verifier])
    }

    /// Only a whole number above zero: With anything else Gitea would later return the repositories of the whole server.
    @Test(arguments: [(#"{"sub":"42"}"#, 42), (#"{"iss":"x","sub":"7","email":"a@b.test","name":"Ä?>"}"#, 7), (#"{"sub":"0"}"#, nil), (#"{"sub":"-3"}"#, nil),
                      (#"{"sub":"+5"}"#, nil), (#"{"sub":" 5"}"#, nil), (#"{"sub":"dom"}"#, nil), (#"{"sub":""}"#, nil), (#"{"sub":5}"#, nil), ("{}", nil), ("broken", nil)] as [(String, Int?)])
    func accountFromTheIdToken(_ content: String, _ wanted: Int?) { #expect(SignIn.account(from: idToken(content)) == wanted) }

    @Test(arguments: ["", "a", "a.b", "a.%%.c", "a.b.c.d", ".."])
    func unreadableIdToken(_ s: String) { #expect(SignIn.account(from: s) == nil) }

    @Test func validTokenStays() async throws {
        install()
        #expect(try await signIn().ready(tokens()) { _ in Issue.record("nothing to save") } == "access-old")
        #expect(FakeServer.requests.isEmpty)
    }

    /// Verified again after every refresh, because Gitea evaluates the scopes anew each time.
    @Test func refreshesAndVerifies() async throws {
        install()
        let store = MemoryStore()
        #expect(try await signIn().ready(tokens(expiry: .now.addingTimeInterval(60))) { await store.save($0) } == "access-new")
        let requests = FakeServer.requests
        try #require(requests.map { $0.url!.path() } == ["/login/oauth/access_token", "/api/v1/notifications/new"])
        #expect(body(requests[0]) == ["client_id": "abc", "grant_type": "refresh_token", "refresh_token": "refresh-old"])
        #expect(requests[1].httpMethod == "GET")
        #expect(requests[1].value(forHTTPHeaderField: "Authorization") == "token access-new")
        #expect(await store.state.map(\.verified) == [false, true])
        #expect(await store.state.allSatisfy { $0.refresh == "refresh-new" })
    }

    @Test func tooManyScopesAreAnError() async throws {
        for code in [200, 204] {
            install(probe: code)
            await #expect(throws: SignInError.tooManyScopes) { try await signIn().ready(tokens(verified: false)) { _ in } }
        }
    }

    /// If the check gets no answer at all, the token is neither good nor bad: do not use it, do not discard it.
    @Test func unclearVerificationIsNoFreePass() async throws {
        for code in [302, 404, 500, 502] {
            install(probe: code)
            await #expect(throws: FetchError.http(code)) {
                try await signIn().ready(tokens(verified: false)) { _ in Issue.record("do not save as verified") }
            }
        }
        install(probe: 401)
        await #expect(throws: SignInError.signInAgain) { try await signIn().ready(tokens(verified: false)) { _ in } }
    }

    /// Gitea has three ways of saying that a login has ended.
    @Test(arguments: ["unauthorized_client", "invalid_grant", "invalid_client"])
    func endedSignIn(_ cause: String) async throws {
        install(token: (400, Data(#"{"error":"\#(cause)","error_description":"x"}"#.utf8)))
        await #expect(throws: SignInError.signInAgain) { try await signIn().ready(tokens(expiry: .distantPast)) { _ in } }
    }

    @Test func outageNeverSignsOut() async throws {
        for (code, text) in [(500, #"{"error":"invalid_grant"}"#), (502, ""), (400, "broken"), (400, #"{"error":"invalid_request"}"#), (429, "")] {
            install(token: (code, Data(text.utf8)))
            await #expect(throws: FetchError.http(code)) { try await signIn().ready(tokens(expiry: .distantPast)) { _ in } }
        }
    }

    @Test func tokenFollowsNoRedirect() async throws {
        FakeServer.install { r in
            r.url!.host() == "git.test" ? (307, ["Location": "https://evil.test/"], Data()) : (200, [:], tokenResponse)
        }
        await #expect(throws: FetchError.http(307)) { try await signIn().ready(tokens(expiry: .distantPast)) { _ in } }
        #expect(FakeServer.requests.allSatisfy { $0.url?.host() == "git.test" })
    }

    @Test func messagesRevealNothing() async throws {
        install(token: (400, Data(#"{"error":"refresh-old","error_description":"access-old"}"#.utf8)))
        do {
            _ = try await signIn().ready(tokens(expiry: .distantPast)) { _ in }
            Issue.record("should have failed")
        } catch { #expect(!"\(error) \(error.localizedDescription)".contains("-old")) }
    }
} }

private actor MemoryStore {
    private(set) var state: [Tokens] = []
    func save(_ t: Tokens) { state.append(t) }
}
