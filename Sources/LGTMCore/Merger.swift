import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum MergeError: CoreError {
    case notSetUp, pullChanged, protectedFiles, unclear
    /// `refused`: the reason as Gitea sends it.
    case notReady(Standing), refused(String)
    /// The consent to merging. The sign-in for reading stays valid.
    case consent(SignInError)
    public var kind: ErrorKind { .merge(self) }
}

/// The powerful credential. Only the refresh token is kept, the access token lives for one merge.
public struct MergeCredential: Codable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let clientID: String
    let refresh: String
    /// Stored under these names on devices. With other names nobody could read it there any more.
    private enum CodingKeys: String, CodingKey { case clientID, refresh = "erneuerung" }
    public var description: String { "MergeCredential" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

/// What someone is asked to use Touch ID for. The app words the sentence.
public enum MergePurpose: Equatable, Sendable {
    case turnOn, merge(Pull.ID), mergeDespiteProtection(Pull.ID)
}

/// Where the merge credential is kept. In the app this is the keychain behind Touch ID.
public protocol MergeCredentialStore: Sendable {
    /// Does not ask for the finger. Throws if the device cannot read one at all.
    func exists(for id: Login.ID) throws -> Bool
    /// Asks for the finger every time. `nil`: The entry is gone, for example after a new finger was added.
    func read(for id: Login.ID, purpose: MergePurpose) async throws -> MergeCredential?
    /// Also replaces what is left from an earlier sign-in.
    func write(_ z: MergeCredential, for id: Login.ID) throws
    func delete() throws
}

/// Can only merge, and only a pull request in the state that someone has seen.
struct Merger: Sendable {
    static let scopes = "write:repository"
    private struct Order: Encodable {
        let method = "merge", head: String
        /// Bypasses every protection rule, even failed required checks. `nil` is not part of the request.
        let force: Bool?
        enum CodingKeys: String, CodingKey { case method = "Do", head = "head_commit_id", force = "force_merge" }
    }
    enum Answer { case merged, onlyProtected }
    let base: URL, token: String
    private let network: HTTPClient

    init(base: URL, token: String, configuration: URLSessionConfiguration) {
        self.base = base; self.token = token
        // In large repositories a merge takes a while, and giving up would be costly here.
        network = HTTPClient(configuration, timeout: 60)
    }

    /// Bypasses nothing. If protected files are Gitea's only objection, the answer says so.
    func merge(_ v: Pull) async throws -> Answer {
        if let h = v.obstacle { throw MergeError.notReady(h) }
        return try await send(v, force: nil)
    }
    /// Only right after `Answer.onlyProtected`, and only with a pull request that was just read again.
    func mergeOverriding(_ v: Pull) async throws {
        guard v.route == .withOverride else { throw MergeError.notReady(v.obstacle ?? v.standing) }
        guard try await send(v, force: true) == .merged else { throw MergeError.refused(ForeignText.Gitea.onlyProtected) }
    }

    private func send(_ v: Pull, force: Bool?) async throws -> Answer {
        var a = URLRequest(url: base.appending(path: "api/v1/repos/\(v.repo)/pulls/\(v.pr.number)/merge"))
        a.httpMethod = "POST"
        a.setValue("token \(token)", forHTTPHeaderField: "Authorization")
        a.setValue("application/json", forHTTPHeaderField: "Content-Type")
        a.httpBody = try JSONEncoder().encode(Order(head: v.pr.head.sha, force: force))
        let h: HTTPURLResponse, data: Data
        do { (h, data) = try await network.fetch(a) } catch let e as URLError where Self.neverArrived.contains(e.code) { throw e }
        catch { throw MergeError.unclear }
        switch h.statusCode {
        case 200..<300: return .merged
        case 400..<500:
            struct Refusal: Decodable { let message: String }
            let message = (try? JSONDecoder().decode(Refusal.self, from: data))?.message ?? ""
            if h.statusCode == 403, ScopeRefusal(message) != nil { throw SignInError.missingScopes }
            if h.statusCode == 405, message == ForeignText.Gitea.onlyProtected { return .onlyProtected }
            throw MergeError.refused(message.isEmpty ? "HTTP \(h.statusCode)" : String(message.prefix(300)))
        // The merge may have gone through even behind a 502.
        default: throw MergeError.unclear
        }
    }

    private static let neverArrived: Set<URLError.Code> = [.cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .notConnectedToInternet,
                                                            .secureConnectionFailed, .serverCertificateUntrusted]
}

extension Session {
    /// Merges `v` the way it is on the screen right now. `page` shows the "Authorize" page if needed. `overriding`: Someone has seen the protected files
    /// of `v` and wants to merge anyway.
    public func merge(_ v: Pull, overriding: Bool = false, page: any ConsentPage) async throws {
        guard let mergeStore else { throw MergeError.notSetUp }
        guard let z = try store.read() else { throw SignInError.signInAgain }
        let current = try await rechecked(v, overriding: overriding)

        let token: String
        do { token = try await writeToken(z, mergeStore, purpose: overriding ? .mergeDespiteProtection(v.id) : .merge(v.id), page) }
        catch let e as SignInError where e != .canceled { throw MergeError.consent(e) }
        let merger = Merger(base: z.server.base, token: token, configuration: configuration)
        // Another program may have changed the entry since the scope check a moment ago. The next time asks for consent again. Only around the write
        // requests: While reading, it is the read token that lacks the scope, and the consent is still good.
        func write<T>(_ request: () async throws -> T) async throws -> T {
            do { return try await request() } catch SignInError.missingScopes {
                if try store.read()?.id == z.id { try mergeStore.delete() }
                throw MergeError.consent(.missingScopes)
            }
        }
        do {
            guard try await write({ try await merger.merge(current) }) == .onlyProtected else { return }
            guard overriding else { throw MergeError.refused(ForeignText.Gitea.onlyProtected) }
            // Not every failed check is required, and Gitea does not name the target either. Overriding bypasses both.
            let again = try await rechecked(v, overriding: true)
            try await write { try await merger.mergeOverriding(again) }
        } catch let e as MergeError { try await resolve(e, v) }
    }

    /// The pull request as it is in Gitea now. Throws if it is no longer the one that someone has seen, or if something is in the way. Without a
    /// protection rule, Gitea does not stop at a check that has failed in the meantime.
    private func rechecked(_ v: Pull, overriding: Bool) async throws -> Pull {
        let current = try await withGitea { try await $0.fresh(v) }
        if current.pr.isOpen, current.pr.head.sha != v.pr.head.sha || current.pr.base.ref != v.pr.base.ref { throw MergeError.pullChanged }
        if let h = current.obstacle { throw MergeError.notReady(h) }
        if Set(current.protectedFiles) != Set(overriding ? v.protectedFiles : []) { throw MergeError.protectedFiles }
        return current
    }

    /// Has someone already consented on this device? Does not ask for the finger.
    public func mergingAllowed() throws -> Bool {
        guard let mergeStore, let z = try store.read() else { return false }
        return try mergeStore.exists(for: z.id)
    }
    /// Consent and finger right away instead of at the next merge. If one of them fails, nothing is left behind.
    public func setUpMerging(page: any ConsentPage) async throws {
        guard let mergeStore else { throw MergeError.notSetUp }
        guard let z = try store.read() else { throw SignInError.signInAgain }
        do {
            if try !mergeStore.exists(for: z.id) { try await consent(z, mergeStore, page) }
            guard try await mergeStore.read(for: z.id, purpose: .turnOn) != nil else { throw SignInError.signInAgain }
            try checkStillSignedIn(z)
        } catch {
            // After signing in differently, the entry belongs to another login.
            if try store.read()?.id == z.id { try mergeStore.delete() }
            if let e = error as? SignInError, e != .canceled { throw MergeError.consent(e) }
            throw error
        }
    }
    /// Only takes back the merging, one stays signed in.
    public func forgetMerging() throws { try mergeStore?.delete() }

    /// The only way to write, with the finger every time.
    private func writeToken(_ z: Login, _ mergeStore: any MergeCredentialStore, purpose: MergePurpose, _ page: any ConsentPage) async throws -> String {
        var consented = false
        while true {
            if try !mergeStore.exists(for: z.id) {
                try await consent(z, mergeStore, page)
                consented = true
            }
            if let f = try await mergeStore.read(for: z.id, purpose: purpose) {
                try checkStillSignedIn(z)
                let a = SignIn(server: z.server, clientID: f.clientID, scopes: Merger.scopes, configuration: configuration)
                do {
                    let t = try await a.ready(Tokens(access: "", refresh: f.refresh, expiry: .distantPast)) { t in
                        if !t.verified { try await self.save(t, clientID: f.clientID, z, mergeStore) }
                    }
                    try checkStillSignedIn(z)
                    return t
                } catch let e as SignInError {
                    try mergeStore.delete()
                    guard [.signInAgain, .missingScopes].contains(e), !consented else { throw e }
                }
            } else {
                try mergeStore.delete()
                if consented { throw SignInError.signInAgain }
            }
        }
    }

    /// Merging follows the sign-in. If the operator's file belongs to it, what it names counts, then the client ID that was typed in. Otherwise, whoever
    /// reads with the Gitea App merges through Gitea's other entry. Whoever reads with an application of their own never silently gets someone else's
    /// entry.
    private func mergeApp(_ z: Login) async throws -> (id: String, fromFile: Bool) {
        let file = try await z.server.setup(configuration: configuration), id = file?.mergeClientId ?? ""
        let namesOne = !id.isEmpty && file.map { OAuthApp(clientID: $0.clientId) } == z.app
        if let own = z.mergeClientID, !namesOne { return (own, false) }
        if z.app == .giteaApp, !namesOne { return (OAuthApp.gitCredentialOAuth.clientID, false) }
        // The same application would give write scopes to the read token, too.
        guard !id.isEmpty, OAuthApp(clientID: id) != z.app else { throw MergeError.notSetUp }
        return (id, true)
    }

    private func consent(_ z: Login, _ mergeStore: any MergeCredentialStore, _ page: any ConsentPage) async throws {
        let (id, fromFile) = try await mergeApp(z)
        let a = SignIn(server: z.server, clientID: id, scopes: Merger.scopes, configuration: configuration)
        let (t, _) = try await a.complete(page, overPort: a.precheck(fromFile: fromFile))
        _ = try await a.ready(t) { _ in }
        try save(t, clientID: id, z, mergeStore)
    }

    private func save(_ t: Tokens, clientID: String, _ z: Login, _ mergeStore: any MergeCredentialStore) throws {
        try checkStillSignedIn(z)
        try mergeStore.write(MergeCredential(clientID: clientID, refresh: t.refresh), for: z.id)
    }

    /// Whoever has signed out in the meantime does not want to merge anything either.
    private func checkStillSignedIn(_ z: Login) throws {
        guard try store.read()?.id == z.id else { throw CancellationError() }
    }

    /// After a refusal or a broken connection, what is in Gitea counts. The merge is never repeated.
    private func resolve(_ e: MergeError, _ v: Pull) async throws {
        for round in 0..<(e == .unclear ? 3 : 1) {
            if round > 0 { try? await Task.sleep(for: pause) }
            guard let pr = try? await withGitea({ try await $0.pr(v) }) else { continue }
            if pr.merged == true { return }
            if e != .unclear, pr.head.sha != v.pr.head.sha { throw MergeError.pullChanged }
        }
        throw e
    }
}
