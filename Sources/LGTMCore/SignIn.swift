import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum SignInError: CoreError {
    case canceled, wrongRedirect, signInAgain, tooManyScopes, missingScopes, invalidAddress
    /// `lgtm.json` is there but cannot be read. `oauthOff`: The operator does not allow apps to sign in at all.
    case fileBroken, oauthOff
    /// `lgtm.json` was still there during the check. `notYourOwn`: The same client ID was typed twice, or one that Gitea brings along.
    case noLongerConfigured, notYourOwn
    /// Gitea does not know the entry. If it is a built-in one: too old, or turned off.
    case appMissing(OAuthApp)
    /// The entry was set up wrong: "Confidential Client" is on, or no redirect matches.
    case confidential(OAuthApp), redirectMissing(OAuthApp)
    /// Gitea 28.0: The entry was already allowed with other scopes and has to be revoked first.
    case otherScopes(OAuthApp)
    /// The app could not keep the port for the redirect open.
    case portUnavailable
    /// Gitea did not say who signed in. `otherAccount`: Someone else consented than the one who is signed in here.
    case accountUnknown, otherAccount
    public var kind: ErrorKind { .signIn(self) }

    /// What helps when signing in again. On the start screen one can switch to one's own client IDs or type different ones.
    public enum Remedy: Sendable { case signInAgain, alsoStart, onlyStart }
    public var remedy: Remedy {
        switch self {
        case .appMissing, .notYourOwn, .noLongerConfigured: .onlyStart
        // Someone may have corrected the entry by now, and signing in once more often fixes missing scopes.
        case .confidential, .redirectMissing, .tooManyScopes, .missingScopes, .otherScopes: .alsoStart
        case .canceled, .wrongRedirect, .signInAgain, .invalidAddress, .fileBroken, .oauthOff, .portUnavailable, .accountUnknown, .otherAccount: .signInAgain
        }
    }
}

public struct Tokens: Codable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let access: String
    let refresh: String
    let expiry: Date
    /// Whether it has passed the scope check.
    var verified = false
    /// Stored under these names on devices. With other names nobody could read it there any more.
    private enum CodingKeys: String, CodingKey { case access = "zugriff", refresh = "erneuerung", expiry = "ablauf", verified = "geprueft" }

    // So that no token ends up in a message or a log.
    public var description: String { "Tokens" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

/// OAuth 2 with PKCE against Gitea. Sends POST only to the token endpoint of its own server.
public struct SignIn: Sendable {
    /// An unknown word in here means full access in Gitea. `verify` catches that.
    static let readScopes = "read:repository read:issue openid"
    /// The same entry, also to edit issues and boards. In Gitea that includes the text of pull requests, but never merging.
    static let editScopes = "read:repository write:issue openid"
    /// Makes Gitea name the account. It is not a scope and never shows up in a refusal.
    private static let accountOnly = "openid"
    private static let readIssues = "read:issue", writeIssues = "write:issue"
    public static let scheme = "de.kallisto-app.lgtm"

    /// A sign-in that has begun. Good for one time only.
    public struct Attempt: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        public let url: URL
        let state: String
        let verifier: String
        /// Part of the page's address, and has to be the same during the exchange.
        let redirect: String
        public var description: String { "Attempt" }
        public var debugDescription: String { description }
        public var customMirror: Mirror { Mirror(self, children: []) }
    }

    let server: Server, app: OAuthApp, scopes: String
    private let network: HTTPClient

    init(server: Server, clientID: String, scopes: String = readScopes, configuration: URLSessionConfiguration = .ephemeral) {
        self.server = server; app = OAuthApp(clientID: clientID); self.scopes = scopes
        network = HTTPClient(configuration)
    }

    /// `port`: where the app waits for the redirect. `nil`: It comes in through the URL scheme.
    public func begin(port: UInt16? = nil) -> Attempt {
        let state = Self.random(), verifier = Self.random()
        let redirect = port.map { "\(OAuthApp.loopback):\($0)" } ?? app.redirect
        let url = server.base.appending(path: "login/oauth/authorize").appending(queryItems: [
            .init(name: "client_id", value: app.clientID), .init(name: "redirect_uri", value: redirect),
            .init(name: "response_type", value: "code"), .init(name: "scope", value: scopes),
            .init(name: "state", value: state), .init(name: "code_challenge", value: Self.checksum(verifier)),
            .init(name: "code_challenge_method", value: "S256"),
        ])
        return Attempt(url: url, state: state, verifier: verifier, redirect: redirect)
    }

    /// From the "Authorize" page to new tokens. The scope check follows in `ready`. `overPort` comes from `precheck`.
    func complete(_ page: any ConsentPage, overPort: Bool) async throws -> (Tokens, account: Int?) {
        let (attempt, code) = try await consent(page, overPort: overPort)
        return try await exchange(code: code, attempt: attempt)
    }
    /// Only the page. Nothing has changed for the tokens yet.
    func consent(_ page: any ConsentPage, overPort: Bool) async throws -> (Attempt, code: String) {
        let (attempt, url) = try await page.show(app, overPort: overPort) { begin(port: $0) }
        return (attempt, try code(from: url, attempt: attempt))
    }

    /// The code from the address with which the sign-in window returns.
    public func code(from url: URL, attempt: Attempt) throws -> String {
        guard let u = URLComponents(url: url, resolvingAgainstBaseURL: false), url.absoluteString.hasPrefix(app.redirect + "?")
        else { throw SignInError.wrongRedirect }
        guard u.single("state") == attempt.state else { throw SignInError.wrongRedirect }
        if u.single("error") == ForeignText.SignIn.denied { throw SignInError.canceled }
        if u.single("error_description") == ForeignText.SignIn.otherScopes { throw SignInError.otherScopes(app) }
        guard let c = u.single("code"), !c.isEmpty else { throw SignInError.wrongRedirect }
        return c
    }

    /// `account`: the id of whoever consented. Gitea only gives it with `openid`.
    public func exchange(code: String, attempt: Attempt) async throws -> (Tokens, account: Int?) {
        try await tokens(["grant_type": "authorization_code", "code": code, "redirect_uri": attempt.redirect,
                          "code_verifier": attempt.verifier])
    }

    /// The only way from stored tokens to a usable one: refreshes what is about to expire and hands out nothing that has not passed the scope check.
    /// `save` receives every new state.
    public func ready(_ old: Tokens, save: @Sendable (Tokens) async throws -> Void) async throws -> String {
        var t = old
        if t.expiry.timeIntervalSinceNow < 300 {
            // The account does not matter here: If another program changes the entry, Gitea no longer names it.
            t = try await tokens(["grant_type": "refresh_token", "refresh_token": t.refresh]).0
            try await save(t)
        }
        if !t.verified {
            try await verify(t)
            t.verified = true
            try await save(t)
        }
        return t.access
    }

    /// What Gitea reveals about an entry. `unclear`: It exists, but Gitea says the rest in words that LGTM does not know.
    enum Entry { case good, missing, confidential, redirectMissing, unclear }

    /// Whether the redirect goes over the port. Throws if the window could only end on an error page. This explains things, it protects nothing: With
    /// `unclear` the window opens anyway, otherwise new wording in Gitea would lock everyone out. `fromFile`: The operator named the entry in
    /// `lgtm.json`.
    func precheck(fromFile: Bool) async throws -> Bool {
        // Our URL scheme first, so that nothing changes on servers that are set up already. The built-in ones have only one redirect.
        let ways = switch app {
        case .own: [false, true]
        case .giteaApp: [false]
        case .gitCredentialOAuth: [true]
        }
        // Only the operator can change anything about the entry from the file.
        func error(_ e: SignInError) -> SignInError { fromFile ? .fileBroken : e }
        for overPort in ways {
            switch try await ask(overPort ? OAuthApp.loopback : app.redirect) {
            case .good: return overPort
            // Whoever creates an entry of their own registers the port there.
            case .unclear: return overPort || (ways.count > 1 && !fromFile)
            case .redirectMissing: continue
            case .missing: throw error(.appMissing(app))
            case .confidential: throw error(.confidential(app))
            }
        }
        throw error(.redirectMissing(app))
    }

    /// Sends an invented code without being signed in, which changes nothing in Gitea.
    func ask(_ redirect: String) async throws -> Entry {
        let (code, data) = try await post(["grant_type": "authorization_code", "code": "-", "redirect_uri": redirect])
        if code == 403 { throw SignInError.oauthOff }
        let refusal = Self.refusal(code, data)
        switch refusal?.error {
        case ForeignText.SignIn.unknown: return .missing
        case ForeignText.SignIn.known:
            return switch refusal?.errorDescription {
            case ForeignText.SignIn.onlyTheCode: .good
            case ForeignText.SignIn.confidential: .confidential
            case ForeignText.SignIn.redirectMissing: .redirectMissing
            default: .unclear
            }
        default: throw FetchError.http(code)
        }
    }

    /// Asks for something LGTM has no scope for. Only a clear no is good, and the scopes it lists have to be exactly the requested ones: Another program
    /// that uses the same entry can change them. For reading, `write:issue` is as good as `read:issue`: Gitea has one set of scopes for each entry, so what
    /// someone allows on one device counts on all of them.
    ///
    /// The answer: whether the token may write issues. `nil`: Gitea does not say.
    @discardableResult func verify(_ t: Tokens) async throws -> Bool? {
        var a = URLRequest(url: server.base.appending(path: "api/v1/notifications/new"))
        a.setValue("token \(t.access)", forHTTPHeaderField: "Authorization")
        let (h, data) = try await network.fetch(a), code = h.statusCode
        switch code {
        case 403:
            guard var has = ScopeRefusal(data)?.scopes else { return nil }
            let wanted = Set(scopes.split(separator: " ").map(String.init)).subtracting([Self.accountOnly])
            let writes = has.contains(Self.writeIssues)
            // Whoever may write may also read, so both together are nothing special.
            if writes { has.remove(Self.readIssues) }
            if writes, wanted.contains(Self.readIssues) { has.remove(Self.writeIssues); has.insert(Self.readIssues) }
            let atMost = wanted.union(wanted.map { $0.replacingOccurrences(of: "write:", with: "read:") } + [ScopeRefusal.publicOnly])
            guard has.isSubset(of: atMost) else { throw SignInError.tooManyScopes }
            guard has == wanted else { throw SignInError.missingScopes }
            return writes
        case 200..<300: throw SignInError.tooManyScopes
        case 401: throw SignInError.signInAgain
        default: throw FetchError.http(code)
        }
    }

    private func tokens(_ fields: [String: String]) async throws -> (Tokens, account: Int?) {
        struct Answer: Decodable { let accessToken: String; let refreshToken: String; let expiresIn: Double; let idToken: String? }
        let (code, data) = try await post(fields)
        guard code == 200 else {
            if let e = Self.refusal(code, data)?.error, ForeignText.SignIn.expired.contains(e) { throw SignInError.signInAgain }
            throw FetchError.http(code)
        }
        let t = try giteaDecoder().decode(Answer.self, from: data)
        return (Tokens(access: t.accessToken, refresh: t.refreshToken, expiry: .now.addingTimeInterval(t.expiresIn)), t.idToken.flatMap(Self.account))
    }

    /// The id of the account and nothing else: Depending on the entry, name and email are in there too. LGTM does not verify the signature. The
    /// `id_token` comes straight from the user's own server, and Gitea still decides what they may see.
    static func account(from idToken: String) -> Int? {
        struct Claims: Decodable { let sub: String }
        let parts = idToken.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var middle = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        middle += String(repeating: "=", count: (4 - middle.count % 4) % 4)
        guard let data = Data(base64Encoded: middle), let sub = try? JSONDecoder().decode(Claims.self, from: data).sub,
              let n = Int(sub), n > 0, String(n) == sub else { return nil }
        return n
    }

    private struct Refusal: Decodable { let error: String; let errorDescription: String? }
    private static func refusal(_ code: Int, _ data: Data) -> Refusal? {
        (400..<500).contains(code) ? try? giteaDecoder().decode(Refusal.self, from: data) : nil
    }

    private func post(_ fields: [String: String]) async throws -> (Int, Data) {
        var a = URLRequest(url: server.base.appending(path: "login/oauth/access_token"))
        a.httpMethod = "POST"
        a.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var k = URLComponents()
        k.queryItems = fields.merging(["client_id": app.clientID]) { $1 }.map { URLQueryItem(name: $0, value: $1) }
        // In a form "+" means a space, but URLComponents leaves it as it is.
        a.httpBody = Data((k.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)

        let (h, data) = try await network.fetch(a)
        return (h.statusCode, data)
    }

    static func checksum(_ verifier: String) -> String { base64url(sha256(Data(verifier.utf8))) }
    private static func random() -> String {
        var g = SystemRandomNumberGenerator()
        return base64url(Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &g) }))
    }
    private static func base64url(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// Gitea's refusal when the token lacks a scope.
struct ScopeRefusal {
    static let publicOnly = "public-only"
    /// What the token has. `nil` if Gitea does not say.
    let scopes: Set<String>?
    /// `nil`: a different refusal.
    init?(_ data: Data) {
        struct Refusal: Decodable { let message: String }
        guard let m = (try? JSONDecoder().decode(Refusal.self, from: data))?.message else { return nil }
        self.init(m)
    }
    init?(_ m: String) {
        guard m.hasPrefix(ForeignText.Gitea.scopeMissing) else { return nil }
        scopes = m.range(of: ForeignText.Gitea.scopes).map { Set(m[$0.upperBound...].split(separator: ",").map(String.init)) }
    }
}
