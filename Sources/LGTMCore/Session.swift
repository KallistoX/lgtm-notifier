import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A sign-in at a server. Without tokens it has expired, the rest stays for signing in again.
public struct Login: Codable, Sendable, Identifiable {
    public private(set) var id = UUID()
    public let server: Server
    public let clientID: String
    /// Only if someone typed in both. Otherwise the one for merging is in `lgtm.json`, or it is Gitea's.
    let mergeClientID: String?
    public internal(set) var tokens: Tokens?
    /// The id of the account in Gitea. Only missing in logins up to version 198, which have to sign in again.
    let account: Int?
    /// Stored under these names on devices. With other names nobody could read it there any more.
    private enum CodingKeys: String, CodingKey { case id, server, clientID, mergeClientID, tokens, account = "konto" }
    public var app: OAuthApp { OAuthApp(clientID: clientID) }
    /// For signing in again. LGTM never reads through the entry for merging, otherwise it would take the scopes away from `git push`.
    public var method: SignInMethod { app.name == nil ? .own(reading: clientID, merging: mergeClientID) : .automatic }

    init(server: Server, clientID: String, mergeClientID: String? = nil, tokens: Tokens?, account: Int?) {
        self.server = server; self.clientID = clientID; self.mergeClientID = mergeClientID; self.tokens = tokens; self.account = account
    }
}

/// Where the login is kept. In the app this is the keychain.
public protocol LoginStore: Sendable {
    func read() throws -> Login?
    func write(_ z: Login?) throws
}

/// The stored login and everything the app does with it. The keychain is the only truth: After every wait, what is in there now counts.
public actor Session: PullSource {
    let store: any LoginStore
    /// Without it the app can only read.
    let mergeStore: (any MergeCredentialStore)?
    let configuration: URLSessionConfiguration
    /// Between the questions when the result of a merge is unclear or Gitea is checking a pull request again.
    let pause: Duration
    /// A view asks for many jobs at once, each with its own `Gitea`. Here they wait for each other.
    private let jobs = Gate(4)
    /// The same for everything about boards and issues.
    let boardGate = Gate(4)
    /// The new token that is on its way, and for which login. Whoever needs one meanwhile waits for the same.
    private var renewal: (login: Login.ID, token: Task<String, any Error>)?
    /// A new consent that is just replacing the tokens. Nobody may refresh meanwhile.
    private var consenting: Task<Void, any Error>?
    /// The last number that put a card at the top.
    private var lastTop = 0
    /// Valid for one login.
    private var repos = RepoList(), conflicts = ConflictList()

    public init(store: any LoginStore, mergeStore: (any MergeCredentialStore)? = nil, configuration: URLSessionConfiguration = .ephemeral,
                pause: Duration = .seconds(2)) {
        self.store = store; self.mergeStore = mergeStore; self.configuration = configuration; self.pause = pause
    }

    public func login() throws -> Login? { try store.read() }
    public func signOut() throws {
        // The more powerful one first.
        try mergeStore?.delete()
        try store.write(nil)
        repos = RepoList(); conflicts = ConflictList()
    }

    /// Is the server set up for LGTM? Sends nothing about the user. `retry` runs if the server could not be reached: If iOS has just asked about the
    /// local network, it waits for the answer and says yes.
    public func configured(input: String, retry: @Sendable () async -> Bool = { false }) async throws -> Bool {
        guard let server = Server(input: input) else { throw SignInError.invalidAddress }
        return try await setup(server, retry) != nil
    }
    private func setup(_ server: Server, _ retry: @Sendable () async -> Bool) async throws -> ServerSetup? {
        do { return try await server.setup(configuration: configuration) } catch let e as URLError {
            guard e.code != .cancelled, await retry() else { throw e }
            return try await server.setup(configuration: configuration)
        }
    }

    /// `retry` as in `configured`.
    public func signIn(input: String, method: SignInMethod, retry: @Sendable () async -> Bool = { false }, page: any ConsentPage) async throws {
        guard let server = Server(input: input) else { throw SignInError.invalidAddress }
        try await signIn(server, method: method, retry: retry, page: page)
    }
    func signIn(_ server: Server, method: SignInMethod, retry: @Sendable () async -> Bool, page: any ConsentPage) async throws {
        let file = try await setup(server, retry)
        let id: String, mergingID: String?
        switch (file, method) {
        case (let d?, _): (id, mergingID) = (OAuthApp(clientID: d.clientId).clientID, nil)
        case (nil, .configured): throw SignInError.noLongerConfigured
        case (nil, .automatic): (id, mergingID) = (OAuthApp.giteaApp.clientID, nil)
        case (nil, .own(let l, let m)):
            (id, mergingID) = (OAuthApp(clientID: l).clientID, m.map { OAuthApp(clientID: $0).clientID })
            // With the same one, the read token could merge as well.
            guard id != mergingID, OAuthApp.builtIn.isDisjoint(with: [id, mergingID ?? ""]) else { throw SignInError.notYourOwn }
        }
        let a = SignIn(server: server, clientID: id, configuration: configuration)
        let overPort = try await a.precheck(fromFile: file != nil)
        // Otherwise a wrong one would only be noticed at the first merge.
        if let mergingID { _ = try await SignIn(server: server, clientID: mergingID, configuration: configuration).precheck(fromFile: false) }
        let (tokens, account) = try await a.complete(page, overPort: overPort)
        // Before storing anything, otherwise the old login would already be gone.
        guard let account else { throw SignInError.accountUnknown }
        _ = try await a.ready(tokens) { t in
            try await self.replaceLogin(Login(server: server, clientID: id, mergeClientID: mergingID, tokens: t, account: account))
        }
    }

    public func load(_ s: RepoLevels, including: Set<Pull.ID>, asking: Set<Pull.ID>, report: @escaping ProgressReporter) async throws -> Overview {
        try await withGitea { try await $0.load(s, including: including, asking: asking, report: report) }
    }
    public func files(_ v: Pull) async throws -> [ChangedFile] { try await withGitea { try await $0.files(v) } }
    public func commits(_ v: Pull) async throws -> [Commit] { try await withGitea { try await $0.commits(v) } }
    public func changes(_ v: Pull) async throws -> [FileChange] { try await withGitea { try await $0.changes(v) } }
    public func job(_ v: Pull, _ l: JobLink) async throws -> Job {
        try await jobs.pass { try await self.withGitea { try await $0.job(v, l) } }
    }
    public func excerpt(_ v: Pull, _ l: JobLink, _ j: Job) async throws -> LogExcerpt {
        try await jobs.pass { try await self.withGitea { try await $0.excerpt(v, l, j) } }
    }

    public func merged(_ z: Period, _ s: RepoLevels) async throws -> [MergedPull] {
        try await withGitea { try await $0.merged(z, s) }
    }
    public func mergedPull(_ g: MergedPull) async throws -> Pull { try await withGitea { try await $0.mergedPull(g) } }

    /// Only this one pull request, while someone waits for its checks. `PullWatch` says how often.
    public func refresh(_ v: Pull) async throws -> Pull { try await withGitea { try await $0.refresh(v) } }

    func withGitea<T: Sendable>(_ work: @Sendable (Gitea) async throws -> T) async throws -> T {
        guard let z = try store.read(), z.tokens != nil else { throw SignInError.signInAgain }
        do {
            guard let account = z.account else { throw SignInError.signInAgain }
            let token = try await token(z)
            do { return try await perform(z, account, token, work) } catch FetchError.http(401) {
                // Invalid ahead of time, for example revoked. Refreshing shows whether the sign-in is still valid.
                return try await perform(z, account, self.token(z, refused: token), work)
            }
        } catch let e as SignInError {
            if var current = try store.read(), current.id == z.id { current.tokens = nil; try store.write(current) }
            throw e
        }
    }

    /// A token that should work. `refused`: Gitea did not take this one.
    ///
    /// There is only one refresh at a time, because some servers take each refresh token only once. It has a task of its own: If whoever asked for it leaves,
    /// the answer still gets stored.
    func token(_ z: Login, refused: String? = nil) async throws -> String {
        while true {
            // How it ends is up to whoever consented. What is stored afterwards counts.
            if let consenting { _ = await consenting.result; continue }
            guard let renewal, renewal.login == z.id else { break }
            let token = try await renewal.token.value
            // The stored one still looked good, so nothing was refreshed.
            if token != refused { return token }
        }
        guard let current = try store.read(), current.id == z.id, var t = current.tokens else { throw CancellationError() }
        // Otherwise someone else has refreshed since then.
        if t.access == refused { t = Tokens(access: t.access, refresh: t.refresh, expiry: .distantPast) }
        let a = SignIn(server: z.server, clientID: z.clientID, configuration: configuration), old = t
        let task = Task {
            defer { if renewal?.login == z.id { renewal = nil } }
            return try await a.ready(old) { try await self.save($0, for: z.id) }
        }
        renewal = (z.id, task)
        return try await task.value
    }

    private func perform<T: Sendable>(_ z: Login, _ account: Int, _ token: String, _ work: @Sendable (Gitea) async throws -> T) async throws -> T {
        let a = SignIn(server: z.server, clientID: z.clientID, configuration: configuration)
        let g = Gitea(base: z.server.base, token: token, account: account, configuration: configuration, repos: repos, conflicts: conflicts, pause: pause)
        let result: Result<T, any Error>
        do { result = .success(try await work(g)) } catch { result = .failure(error) }
        // If a scope is missing, someone has changed the entry. That does not always show as an error: A list might just arrive incomplete.
        if await g.gap.seen {
            do { try await a.verify(Tokens(access: token, refresh: "", expiry: .distantFuture)) }
            catch let e as SignInError { throw e } catch {}
        }
        return try result.get()
    }

    /// A number for `BoardWriter.move` below every one before, also after a restart of the app. Gitea itself counts up from 0.
    func nextTop() -> Int {
        lastTop = min(-Int(Date.now.timeIntervalSince1970), lastTop - 1)
        return lastTop
    }

    /// Whether the login may write issues, as Gitea says right now. Another device may have changed that. `nil`: Gitea does not say.
    func mayEdit() async throws -> Bool? {
        let configuration = configuration
        guard let z = try store.read() else { throw SignInError.signInAgain }
        return try await withGitea { g in
            let a = SignIn(server: z.server, clientID: z.clientID, configuration: configuration)
            do { return try await a.verify(Tokens(access: g.token, refresh: "", expiry: .distantFuture)) }
            // It has only expired.
            catch SignInError.signInAgain { throw FetchError.http(401) }
        }
    }

    /// The same login with other scopes. It keeps its `id`, so merging needs no new consent. Nothing is stored before everything about the new tokens is
    /// right: the scopes, and that it is the same account.
    func consentAgain(editing: Bool, page: any ConsentPage) async throws {
        guard let z = try store.read(), z.tokens != nil else { throw SignInError.signInAgain }
        let a = SignIn(server: z.server, clientID: z.clientID, scopes: editing ? SignIn.editScopes : SignIn.readScopes, configuration: configuration)
        let file = try await z.server.setup(configuration: configuration)
        let overPort = try await a.precheck(fromFile: file.map { OAuthApp(clientID: $0.clientId) } == z.app)
        let (attempt, code) = try await a.consent(page, overPort: overPort)
        // From here on the old refresh token may be used up, because some servers only accept the latest one.
        while true {
            if let consenting { _ = await consenting.result } else if let renewal { _ = await renewal.token.result } else { break }
        }
        // Whoever has signed out in the meantime does not want this either.
        guard try store.read()?.id == z.id else { throw CancellationError() }
        // A task of its own, so that it finishes even if whoever asked leaves.
        let task = Task {
            defer { consenting = nil }
            var (tokens, account) = try await a.exchange(code: code, attempt: attempt)
            guard let account else { throw SignInError.accountUnknown }
            guard account == z.account else { throw SignInError.otherAccount }
            if try await a.verify(tokens) == true, !editing { throw SignInError.tooManyScopes }
            tokens.verified = true
            try save(tokens, for: z.id)
        }
        consenting = task
        try await task.value
    }

    private func replaceLogin(_ z: Login) throws { try store.write(z); repos = RepoList(); conflicts = ConflictList() }

    /// Only while it is still the same login.
    private func save(_ t: Tokens, for id: Login.ID) throws {
        guard var z = try store.read(), z.id == id, z.tokens != nil else { throw CancellationError() }
        z.tokens = t
        try store.write(z)
    }
}
