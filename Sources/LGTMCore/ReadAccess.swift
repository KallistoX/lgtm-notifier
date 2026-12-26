import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Why the notifier refuses to work with a token. Not a `CoreError`: the app never sees it, the notifier has its own messages.
public enum AccessError: Error, Equatable, Sendable {
    /// Not a usable address, or the file holds no token.
    case invalidAddress, missingToken
    /// Gitea does not know the token (any more).
    case rejected
    /// It may do more than read repositories and issues, lacks one of the two, or sees public repositories only.
    case tooManyScopes, missingScopes, publicOnly
    /// Before 1.27 Gitea does not say what a token may do.
    case tooOld(String), notGitea
}

/// The server asked for a break or does not answer. `after`: for how many seconds, if it says so.
public struct ServerPause: Equatable, Sendable {
    public let after: Int?

    /// `Retry-After` holds seconds or a point in time.
    static func seconds(_ header: String?, now: Date = .now) -> Int? {
        guard let header = header?.trimmingCharacters(in: .whitespaces), !header.isEmpty else { return nil }
        if let n = Int(header) { return max(0, n) }
        // A date a thousand years from now does not fit into every number.
        return date(header).map { Int(min(max(0, $0.timeIntervalSince(now).rounded(.up)), 1e9)) }
    }
    /// The way HTTP writes a point in time.
    static func date(_ header: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "GMT"); f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return f.date(from: header)
    }
}

/// Remembers during one snapshot whether the server is overloaded.
actor Throttle {
    private(set) var pause: ServerPause?
    /// After 429 this snapshot asks for nothing else.
    private(set) var stopped = false
    func slowDown(after: Int? = nil, stop: Bool = false) {
        pause = ServerPause(after: [pause?.after, after].compactMap { $0 }.max())
        stopped = stopped || stop
    }
    /// Other errors from 500 up can be the fault of a single pull request and do not slow everything down.
    func check(_ h: HTTPURLResponse) {
        guard [429, 503].contains(h.statusCode) else { return }
        slowDown(after: ServerPause.seconds(h.value(forHTTPHeaderField: "Retry-After")), stop: h.statusCode == 429)
    }
}

/// One look at what is open in Gitea.
public struct Snapshot: Sendable {
    public let result: Result<Overview, any Error>
    /// Set even if something arrived anyway.
    public let pause: ServerPause?
}

/// A token someone created in Gitea, without a sign-in window. For reading only, and only for this one server.
public actor ReadAccess {
    public struct Account: Equatable, Sendable { package let id: Int; public let name: String }
    /// The server's name in notifications and settings, even if the notifier reaches it at a different address.
    public nonisolated let server: Server
    private let base: URL, token: String
    private let network: HTTPClient, recheckDelay: Duration, loadMaxAge: TimeInterval
    private var account: Account?
    private let conflicts = ConflictList(), rules: RuleCache, repos = RepoList(), cache: LoadCache

    /// `gitea`: from the setup code, https only. `internalURL`: another way there, entered by whoever runs the notifier. Only that one may use
    /// http or have a path. `loadMaxAge`: after how many seconds to load everything again, also what does not seem to have changed.
    /// The list of repositories holds what the user may do there. No search tells about changes to that, so it is read again after ten minutes.
    public init(gitea: String, internalURL: String? = nil, token: String, configuration: URLSessionConfiguration = .ephemeral,
                recheckDelay: Duration = .seconds(2), rulesMaxAge: TimeInterval = 600, loadMaxAge: TimeInterval = 1800, overlap: TimeInterval = 30) throws {
        guard let s = Server(input: gitea) else { throw AccessError.invalidAddress }
        server = s
        if let internalURL { guard let u = Self.parseInternal(internalURL) else { throw AccessError.invalidAddress }; base = u } else { base = s.base }
        self.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        // A line break in the middle would end up in the request header.
        guard self.token.wholeMatch(of: /[\x21-\x7E]+/) != nil else { throw AccessError.missingToken }
        self.recheckDelay = recheckDelay
        network = HTTPClient(configuration); rules = RuleCache(maxAge: rulesMaxAge)
        cache = LoadCache(maxAge: loadMaxAge, overlap: overlap); self.loadMaxAge = loadMaxAge
    }

    package static func accepts(internalURL: String) -> Bool { parseInternal(internalURL) != nil }
    static func parseInternal(_ input: String) -> URL? {
        guard var u = URLComponents(string: input.trimmingCharacters(in: .whitespacesAndNewlines)), ["http", "https"].contains(u.scheme?.lowercased()),
              u.host?.isEmpty == false, u.user == nil, u.password == nil, u.query == nil, u.fragment == nil else { return nil }
        while u.path.hasSuffix("/") { u.path.removeLast() }
        return u.url
    }

    /// Whose token it is. Throws if it may do more or less than read.
    public func verify() async throws -> Account { try await verify(Throttle()) }
    /// Asks again, even if it is known already.
    package func check() async -> (result: Result<Account, any Error>, pause: ServerPause?) {
        let throttle = Throttle()
        do { return (.success(try await verify(throttle)), await throttle.pause) } catch { return (.failure(error), await throttle.pause) }
    }
    private func verify(_ throttle: Throttle) async throws -> Account {
        struct Answer: Decodable { struct User: Decodable { let id: Int; let login: String }; let scopes: [String]?; let user: User? }
        account = nil
        let (h, data) = try await get("token", throttle)
        switch h.statusCode {
        case 200: break
        case 401: throw AccessError.rejected
        case 404: throw try await tooOld(throttle)
        default: throw FetchError.http(h.statusCode)
        }
        guard let a = try? giteaDecoder().decode(Answer.self, from: data) else { throw AccessError.notGitea }
        let has = Set(a.scopes ?? []), wanted: Set = ["read:repository", "read:issue"]
        guard has.isSubset(of: wanted.union([ScopeRefusal.publicOnly])) else { throw AccessError.tooManyScopes }
        if has.contains(ScopeRefusal.publicOnly) { throw AccessError.publicOnly }
        guard has == wanted else { throw AccessError.missingScopes }
        // Without an id Gitea would return the repositories of the whole server.
        guard let u = a.user, u.id > 0 else { throw FetchError.unreadable }
        let result = Account(id: u.id, name: u.login)
        account = result
        return result
    }

    private func tooOld(_ throttle: Throttle) async throws -> AccessError {
        struct Answer: Decodable { let version: String }
        let (h, data) = try await get("version", throttle)
        guard h.statusCode == 200, let a = try? giteaDecoder().decode(Answer.self, from: data) else { return .notGitea }
        return .tooOld(a.version)
    }

    private func get(_ path: String, _ throttle: Throttle) async throws -> (HTTPURLResponse, Data) {
        var r = URLRequest(url: base.appending(path: "api/v1/\(path)"))
        r.setValue("token \(token)", forHTTPHeaderField: "Authorization")
        let (h, data) = try await network.fetch(r)
        await throttle.check(h)
        return (h, data)
    }

    /// The labels that can be chosen in the app, from the repositories in `s`. Whatever does not answer is left out.
    package func labels(_ s: Overview) async -> Set<String> {
        guard let account else { return [] }
        let g = Gitea(base: base, token: token, account: account.id, network: network, conflicts: conflicts, pause: recheckDelay,
                      ruleCache: rules, throttle: Throttle())
        return await g.labels(s.completeRepos.union(s.pulls.map(\.repo))).union(s.pulls.flatMap { ($0.pr.labels ?? []).map(\.name) })
    }

    /// For the tests: whether the next look can do without loading this repository's pull requests.
    func keeps(_ repo: String) async -> Bool { await cache.list(repo) != nil }
    private func forget() async { await cache.forget(); await repos.forget() }

    /// With the settings the app has stored.
    public func snapshot(_ w: SenderChoice) async -> Snapshot { await snapshot(w.levels, evenIfHidden: w.evenIfHidden) }

    /// Everything that is open, loaded with the app's code. Verifies the token the first time, and again if a scope turns out to be missing.
    /// `evenIfHidden`: hidden repositories to load anyway.
    public func snapshot(_ levels: RepoLevels, evenIfHidden: Set<String> = []) async -> Snapshot {
        let throttle = Throttle()
        do {
            let who = if let account { account } else { try await verify(throttle) }
            let g = Gitea(base: base, token: token, account: who.id, network: network, repos: repos, conflicts: conflicts, pause: recheckDelay,
                          ruleCache: rules, throttle: throttle, cache: cache, repoListAge: min(loadMaxAge, 600))
            let result: Result<Overview, any Error>
            do { result = .success(try await g.load(levels.showing(evenIfHidden), including: []) { _ in }) } catch { result = .failure(error) }
            if await g.gap.seen { _ = try await verify(throttle) }
            let overview = try result.get()
            // A repository may have been renamed or the user may have lost access. The next look finds out.
            if !overview.notLoaded.isEmpty { await forget() }
            return Snapshot(result: .success(overview), pause: await throttle.pause)
        } catch {
            await forget()
            var reason = error
            if case FetchError.http(401) = error { account = nil; reason = AccessError.rejected }
            // Nothing arrived at all, so it is the server and not a single pull request.
            if case FetchError.http(500...) = error { await throttle.slowDown() }
            if let e = error as? URLError, e.code != .cancelled { await throttle.slowDown() }
            return Snapshot(result: .failure(reason), pause: await throttle.pause)
        }
    }
}

extension ReadAccess: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public nonisolated var description: String { "ReadAccess" }
    public nonisolated var debugDescription: String { description }
    public nonisolated var customMirror: Mirror { Mirror(self, children: []) }
}

extension RepoLevels {
    /// What to load so that hidden repositories with notifications arrive as well.
    func showing(_ hidden: Set<String>) -> Self {
        var s = self
        for r in hidden where s.isHidden(r) { s.set(r, .all) }
        return s
    }
}
