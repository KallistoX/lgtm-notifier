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

/// Instead of keychain and Touch ID. `finger` runs on every read and can cancel.
private final class Vault: MergeCredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var content: (Login.ID, MergeCredential)?
    private var list: [MergePurpose] = []
    /// A newly enrolled finger makes the entry unreadable although it still exists.
    private var unreadable = false
    let finger: @Sendable () throws -> Void

    init(_ id: Login.ID? = nil, refresh: String = "r-old", unreadable: Bool = false, finger: @escaping @Sendable () throws -> Void = {}) {
        content = id.map { ($0, MergeCredential(clientID: "merge", refresh: refresh)) }
        self.unreadable = unreadable; self.finger = finger
    }
    var purposes: [MergePurpose] { lock.withLock { list } }
    var refresh: String? { lock.withLock { content?.1.refresh } }

    func exists(for id: Login.ID) -> Bool { lock.withLock { content?.0 == id } }
    func read(for id: Login.ID, purpose: MergePurpose) async throws -> MergeCredential? {
        lock.withLock { list.append(purpose) }
        try finger()
        return lock.withLock { content?.0 == id && !unreadable ? content?.1 : nil }
    }
    func write(_ z: MergeCredential, for id: Login.ID) { lock.withLock { content = (id, z); unreadable = false } }
    func delete() { lock.withLock { content = nil } }
}

private func login() -> Login {
    Login(server: Server(input: "git.test")!, clientID: "abc",
           tokens: Tokens(access: "reading", refresh: "reading-r", expiry: .now.addingTimeInterval(3600), verified: true), account: 7)
}
private func session(_ f: Key, _ t: Vault?) -> Session { Session(store: f, mergeStore: t, configuration: fakeNetwork, pause: .zero) }

private func prJSON(sha: String = "s1", target: String = "main", state: String = "open", merged: Bool = false, addition: String = "") -> String {
    """
    {"number":1,"title":"fix: x","body":null,"html_url":"https://git.test/a/b/pulls/1","created_at":"2026-12-20T10:00:00Z",
     "updated_at":"2026-12-20T10:00:00Z","mergeable":true,"labels":null,"user":{"login":"a"},"state":"\(state)","merged":\(merged),
     "head":{"sha":"\(sha)","ref":"b"},"base":{"ref":"\(target)"}\(addition)}
    """
}
private func pull(_ json: String = prJSON(), checks: [(String, String)] = [("ci", "success")], files: [ChangedFile]? = nil,
                     protection: BranchProtection? = .unprotected) throws -> Pull {
    Pull(repo: "a/b", pr: try giteaDecoder().decode(PullRequest.self, from: Data(json.utf8)),
            checks: checks.map { Check(context: $0.0, status: $0.1, description: nil) }, files: files, protection: protection)
}

/// A Gitea with one pull request. `afterwards` is the pull request as soon as someone has tried to merge it.
private func install(pr: String = prJSON(), afterwards: String? = nil, check: String = "success", rules: (Int, String) = (200, "[]"),
                    merge: (Int, String) = (200, ""), file: String = #"{"client_id":"abc","merge_client_id":"merge"}"#,
                    token: @escaping @Sendable (String) -> (Int, String) = { _ in (200, #"{"access_token":"writing","expires_in":3600,"refresh_token":"r-new"}"#) },
                    probe: Int = 403, despite: (Int, String) = (500, ""), checkAfterwards: String? = nil, rulesAfterwards: (Int, String)? = nil,
                    files: String = oneFile, filesAfterwards: String? = nil, branch: String? = nil, reviews: String = "[]") {
    FakeServer.install { r in
        let attempted = !merges().isEmpty
        let bearer = r.value(forHTTPHeaderField: "Authorization")
        switch (r.httpMethod ?? "GET", r.url!.path()) {
        case ("GET", "/.well-known/lgtm.json"): return (200, [:], Data(file.utf8))
        case ("POST", "/login/oauth/access_token"):
            if let v = precheckResponse(r) { return v }
            let (c, t) = token(String(decoding: bodyData(r), as: UTF8.self))
            return (c, [:], Data(t.utf8))
        case ("GET", "/api/v1/notifications/new"): return (probe, [:], Data())
        case ("GET", "/api/v1/repos/a/b/pulls/1") where bearer == "token reading":
            return (200, [:], Data((attempted ? afterwards ?? pr : pr).utf8))
        case ("GET", "/api/v1/repos/a/b/branch_protections"):
            let r = attempted ? rulesAfterwards ?? rules : rules
            return (r.0, [:], Data(r.1.utf8))
        case ("GET", "/api/v1/repos/a/b/branches/main"): return branch.map { (200, [:], Data($0.utf8)) } ?? (404, [:], Data())
        case ("GET", "/api/v1/repos/a/b/pulls/1/reviews"):
            return (200, ["X-Total-Count": "\(reviews.components(separatedBy: #""state""#).count - 1)"], Data(reviews.utf8))
        case ("GET", "/api/v1/repos/a/b/pulls/1/files"):
            let d = attempted ? filesAfterwards ?? files : files
            return (200, ["X-Total-Count": "\(d.components(separatedBy: #""filename""#).count - 1)"], Data(d.utf8))
        case ("GET", let p) where p.hasSuffix("/status"):
            return (200, ["X-Total-Count": "1"], Data(#"{"statuses":[{"id":1,"context":"ci","status":"\#(attempted ? checkAfterwards ?? check : check)","description":null}]}"#.utf8))
        case ("POST", "/api/v1/repos/a/b/pulls/1/merge") where bearer == "token writing":
            let m = String(decoding: bodyData(r), as: UTF8.self).contains("force") ? despite : merge
            return (m.0, [:], Data(m.1.utf8))
        default: return (404, [:], Data())
        }
    }
}
private let oneFile = #"[{"filename":"x","status":"changed","additions":1,"deletions":0}]"#
private func rule(_ pattern: String = "x", forbidden: Bool? = false) -> (Int, String) {
    let v = forbidden.map { #","block_admin_merge_override":\#($0)"# } ?? ""
    return (200, #"[{"rule_name":"*","protected_file_patterns":"\#(pattern)"\#(v)}]"#)
}
private func merges() -> [URLRequest] { FakeServer.requests.filter { $0.url!.path().hasSuffix("/merge") } }
private let noWindow: @Sendable (URL) async throws -> URL = { _ in Issue.record("no window expected"); throw CancellationError() }
private let consent: @Sendable (URL) async throws -> URL = { u in
    let state = URLComponents(url: u, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == "state" }!.value!
    return URL(string: "de.kallisto-app.lgtm://oauth/callback?code=c&state=\(state)")!
}

/// The table of when the button works.
@Suite struct ObstacleTests {
    @Test func canBeMerged() throws {
        #expect(try pull().obstacle == nil)
        #expect(try pull(checks: []).obstacle == nil)
        #expect(try pull(checks: [("a", "success"), ("b", "skipped")]).obstacle == nil)
        // Even if automation would merge it later on its own.
        #expect(try pull(prJSON(addition: #","labels":[{"name":"automerge"}]"#).replacing(#""labels":null,"#, with: "")).obstacle == nil)
    }

    @Test func cannotBeMerged() throws {
        let required = BranchProtection(enableStatusCheck: true, statusCheckContexts: ["required"])
        #expect(try pull(checks: [("a", "success"), ("b", "pending")]).obstacle == .checkRunning("b"))
        #expect(try pull(checks: [("a", "odd")]).obstacle == .checkRunning("a"))
        #expect(try pull(checks: [("a", "failure")]).obstacle == .checkFailed("a"))
        #expect(try pull(protection: required).obstacle == .checkMissing("required"))
        #expect(try pull(checks: [], protection: required).obstacle == .checkMissing("required"))
        #expect(try pull(protection: nil).obstacle == .requiredUnknown)
        #expect(try pull(prJSON(addition: #","draft":true"#)).obstacle == .draft)
        #expect(try pull(prJSON().replacing(#""mergeable":true"#, with: #""mergeable":false"#)).obstacle == .conflict)
        #expect(try pull(prJSON(state: "closed", merged: true)).obstacle == .merged)
        #expect(try pull(prJSON(state: "closed")).obstacle == .closed)
    }

    /// Protected files are a route of their own only if nothing else is in the way.
    @Test func withOverride() throws {
        let file = [ChangedFile(filename: "x", status: "changed", additions: 1, deletions: 0)]
        let overridable = BranchProtection(enableStatusCheck: true, statusCheckContexts: ["ci"], protectedFilePatterns: "x", blockAdminMergeOverride: false)
        let v = try pull(files: file, protection: overridable)
        #expect(v.route == .withOverride && v.obstacle == nil && v.protectedFiles == file)
        #expect(try pull(files: [], protection: overridable).route == .normal)
        #expect(try pull(checks: [("ci", "success"), ("b", "failure")], files: file, protection: overridable).route == .blocked(.checkFailed("b")))
        #expect(try pull(checks: [("ci", "success"), ("b", "pending")], files: file, protection: overridable).route == .blocked(.checkRunning("b")))
        #expect(try pull(checks: [], files: file, protection: overridable).route == .blocked(.checkMissing("ci")))
        #expect(try pull(prJSON(addition: #","draft":true"#), files: file, protection: overridable).route == .blocked(.draft))
        #expect(try pull(prJSON().replacing(#""mergeable":true"#, with: #""mergeable":false"#), files: file, protection: overridable).obstacle != nil)
        // Forbidden, or a Gitea that says nothing about it.
        for forbidden in [true, nil] {
            let s = BranchProtection(protectedFilePatterns: "x", blockAdminMergeOverride: forbidden)
            #expect(try pull(files: file, protection: s).route == .blocked(.noOverride))
            #expect(try pull(checks: [("a", "failure")], files: file, protection: s).obstacle == .checkFailed("a"))
        }
    }

    /// Which button the pull request has. Without a button, the reason is there.
    @Test func step() throws {
        let file = [ChangedFile(filename: "x", status: "changed", additions: 1, deletions: 0)]
        let ready = try pull(), red = try pull(checks: [("a", "failure")])
        let protected = try pull(files: file, protection: BranchProtection(protectedFilePatterns: "x", blockAdminMergeOverride: false))
        let forbidden = try pull(files: file, protection: BranchProtection(protectedFilePatterns: "x", blockAdminMergeOverride: true))
        #expect(ready.step() == .merge && protected.step() == .protected)
        #expect(red.step() == nil && forbidden.step() == nil)
        for v in [ready, protected, red, forbidden] {
            // Whatever was added after reading has to be looked at first, no matter what else would work.
            #expect(v.step(unseen: true) == .look && v.step(unseen: true, mergingOff: true) == .look)
            #expect(v.step(mergingOff: true) == nil)
            #expect(v.step(merged: true) == nil && v.step(merged: true, unseen: true) == nil)
        }
    }

    /// Someone who renames a protected file changes it, too.
    @Test func renamed() throws {
        let s = BranchProtection(protectedFilePatterns: "secret/**", blockAdminMergeOverride: false)
        let d = try giteaDecoder().decode([ChangedFile].self, from: Data("""
        [{"filename":"free.txt","previous_filename":"secret/a","status":"renamed","additions":0,"deletions":0},
         {"filename":"secret/b","previous_filename":"open.txt","status":"renamed","additions":0,"deletions":0},
         {"filename":"secret/c","status":"changed","additions":1,"deletions":0},
         {"filename":"new.txt","previous_filename":"old.txt","status":"renamed","additions":0,"deletions":0}]
        """.utf8))
        #expect(try pull(files: [d[0]], protection: s).route == .withOverride)
        #expect(try pull(files: d, protection: s).protectedFiles.map(\.filename) == ["free.txt", "secret/b", "secret/c"])
        #expect(try pull(files: [d[3]], protection: s).route == .normal)
    }

    /// Before "Merge anyway" every protected file has to be visible, otherwise there is nothing to confirm.
    @Test func showsEveryProtectedChange() throws {
        let s = BranchProtection(protectedFilePatterns: "secret/**", blockAdminMergeOverride: false)
        let v = try pull(files: [ChangedFile(filename: "free.txt", status: "renamed", additions: 0, deletions: 0, previousFilename: "secret/a"),
                                      ChangedFile(filename: "secret/c", status: "changed", additions: 1, deletions: 0),
                                      ChangedFile(filename: "whatever", status: "changed", additions: 1, deletions: 0)], protection: s)
        func diff(_ names: [String]) -> [FileChange] {
            FileChange.parse(Data(names.map { "diff --git a/\($0) b/\($0)\n--- a/\($0)\n+++ b/\($0)\n@@ -1 +1 @@\n-a\n+b\n" }.joined().utf8))
        }
        #expect(v.protectedChanges(in: diff(["whatever", "free.txt", "secret/c"]))?.map(\.path) == ["free.txt", "secret/c"])
        #expect(v.protectedChanges(in: diff(["whatever", "free.txt"])) == nil)
        #expect(v.protectedChanges(in: []) == nil)
    }
}

extension NetworkTests { @Suite struct MergerTests {
    /// Whoever only takes back merging stays signed in, and has to consent again the next time.
    @Test func forgettingOnlyTakesBackMerging() async throws {
        install()
        let z = login(), f = Key(z), t = Vault(z.id), s = session(f, t)
        #expect(try await s.mergingAllowed())
        try await s.forgetMerging()
        #expect(try await !s.mergingAllowed())
        #expect(f.read()?.tokens?.access == "reading")
        #expect(t.purposes.isEmpty)
        await #expect(throws: CancellationError.self) { try await s.merge(try pull()) { _ in throw CancellationError() } }
        #expect(merges().isEmpty)
    }

    /// Whoever flips the switch is done with everything afterwards: Merging only needs the finger.
    @Test func turningOnAsksForConsentAndFinger() async throws {
        install(afterwards: prJSON(state: "closed", merged: true))
        let z = login(), t = Vault(), s = session(Key(z), t)
        try await s.setUpMerging(window: consent)
        #expect(try await s.mergingAllowed())
        #expect(t.purposes == [.turnOn])
        #expect(merges().isEmpty)
        try await s.merge(try pull(), window: noWindow)
        #expect(merges().count == 1)
    }

    /// There is no half turned on. The user stays signed in either way.
    @Test func canceledSetupLeavesNothingBehind() async throws {
        install()
        let f = Key(login()), withoutFinger = Vault { throw CancellationError() }
        await #expect(throws: CancellationError.self) { try await session(f, withoutFinger).setUpMerging(window: consent) }
        #expect(withoutFinger.refresh == nil)
        let withoutWindow = Vault()
        await #expect(throws: CancellationError.self) { try await session(f, withoutWindow).setUpMerging { _ in throw CancellationError() } }
        #expect(withoutWindow.refresh == nil && withoutWindow.purposes.isEmpty)
        #expect(f.read()?.tokens?.access == "reading")
    }

    @Test func turningOnOnlyWorksWithTheRightApp() async throws {
        for file in [#"{"client_id":"abc"}"#, #"{"client_id":"abc","merge_client_id":"abc"}"#] {
            install(file: file)
            let t = Vault()
            await #expect(throws: MergeError.notSetUp) { try await session(Key(login()), t).setUpMerging(window: noWindow) }
            #expect(t.refresh == nil && t.purposes.isEmpty)
        }
        install(probe: 200)
        let t = Vault()
        await #expect(throws: MergeError.consent(.tooManyScopes)) { try await session(Key(login()), t).setUpMerging(window: consent) }
        #expect(t.refresh == nil && t.purposes.isEmpty)
        await #expect(throws: SignInError.signInAgain) { try await session(Key(nil), t).setUpMerging(window: noWindow) }
    }

    /// Whoever signs out meanwhile does not want to turn anything on anymore either.
    @Test func signingOutDuringSetup() async throws {
        install()
        let f = Key(login()), t = Vault { f.write(nil) }
        await #expect(throws: CancellationError.self) { try await session(f, t).setUpMerging(window: consent) }
    }

    /// A permission belongs to one login.
    @Test func allowedOnlyForThisLogin() async throws {
        #expect(try await !session(Key(login()), Vault(UUID())).mergingAllowed())
        #expect(try await !session(Key(nil), Vault(UUID())).mergingAllowed())
        #expect(try await !session(Key(login()), nil).mergingAllowed())
    }

    /// Exactly one request, with the commit that someone has seen, and without any shortcut.
    @Test func mergesExactlyWhatWasSeen() async throws {
        install()
        let z = login(), t = Vault(z.id)
        try await session(Key(z), t).merge(try pull(), window: noWindow)
        try #require(merges().count == 1)
        #expect(merges()[0].url?.absoluteString == "https://git.test/api/v1/repos/a/b/pulls/1/merge")
        let k = try #require(try JSONSerialization.jsonObject(with: bodyData(merges()[0])) as? [String: String])
        #expect(k == ["Do": "merge", "head_commit_id": "s1"])
        #expect(t.purposes == [.merge("a/b#1")])
        #expect(t.refresh == "r-new")
        // The app writes nothing anywhere else.
        #expect(Set(FakeServer.requests.filter { $0.httpMethod != "GET" }.map { $0.url!.path() }) == ["/login/oauth/access_token", "/api/v1/repos/a/b/pulls/1/merge"])
    }

    @Test func everyMergeNeedsTheFinger() async throws {
        install()
        let z = login(), t = Vault(z.id), s = session(Key(z), t)
        for _ in 0..<2 { try await s.merge(try pull(), window: noWindow) }
        #expect(t.purposes.count == 2 && merges().count == 2)
    }

    @Test func cancelingTheFingerMergesNothing() async throws {
        install()
        let z = login(), t = Vault(z.id) { throw CancellationError() }
        await #expect(throws: CancellationError.self) { try await session(Key(z), t).merge(try pull(), window: noWindow) }
        #expect(merges().isEmpty && t.refresh == "r-old")
        #expect(!FakeServer.requests.contains { $0.url!.path() == "/login/oauth/access_token" })
    }

    /// The first time the "Authorize" page appears once, then still the finger.
    @Test func firstTimeAsksForConsent() async throws {
        install()
        let z = login(), f = Key(z), t = Vault()
        try await session(f, t).merge(try pull()) { u in
            let q = URLComponents(url: u, resolvingAgainstBaseURL: false)!.queryItems!
            #expect(q.first { $0.name == "scope" }?.value == "write:repository")
            #expect(q.first { $0.name == "client_id" }?.value == "merge")
            return try await consent(u)
        }
        #expect(merges().count == 1 && t.purposes.count == 1 && t.refresh == "r-new")
        // The login for reading stays as it was.
        #expect(f.read()?.tokens?.access == "reading" && f.read()?.clientID == "abc")
    }

    @Test func cancelingTheConsentMergesNothing() async throws {
        install()
        let t = Vault()
        await #expect(throws: CancellationError.self) {
            try await session(Key(login()), t).merge(try pull()) { _ in throw CancellationError() }
        }
        #expect(merges().isEmpty && t.refresh == nil && t.purposes.isEmpty)
    }

    /// Consent from an earlier login: Maybe that was another account.
    @Test func newLoginNeedsNewConsent() async throws {
        install()
        let asked = Counter()
        try await session(Key(login()), Vault(UUID())).merge(try pull()) { asked.increment(); return try await consent($0) }
        #expect(asked.value == 1 && merges().count == 1)
    }

    /// Expired after 30 days, revoked or a new finger: consent once more, then it goes on.
    @Test(arguments: [false, true]) func renewConsent(newFinger: Bool) async throws {
        install(token: { k in
            k.contains("refresh_token=r-old") ? (400, #"{"error":"invalid_grant"}"#)
                : (200, #"{"access_token":"writing","expires_in":3600,"refresh_token":"r-new"}"#)
        })
        let z = login(), f = Key(z), t = Vault(z.id, unreadable: newFinger), asked = Counter()
        try await session(f, t).merge(try pull()) { asked.increment(); return try await consent($0) }
        #expect(asked.value == 1 && merges().count == 1 && t.refresh == "r-new")
        #expect(f.read()?.tokens != nil)
    }

    /// If consenting again does not help either, that is the end. The login for reading is still valid.
    @Test func doesNotAskForever() async throws {
        install(token: { k in
            k.contains("grant_type=refresh_token") ? (400, #"{"error":"invalid_grant"}"#)
                : (200, #"{"access_token":"writing","expires_in":3600,"refresh_token":"r-new"}"#)
        })
        let z = login(), f = Key(z), asked = Counter()
        await #expect(throws: MergeError.consent(.signInAgain)) {
            try await session(f, Vault(z.id)).merge(try pull()) { asked.increment(); return try await consent($0) }
        }
        #expect(asked.value == 1 && merges().isEmpty && f.read()?.tokens != nil)
    }

    @Test func tooManyScopesAreNotUsed() async throws {
        install(probe: 200)
        let z = login(), f = Key(z)
        for t in [Vault(z.id), Vault()] {
            await #expect(throws: MergeError.consent(.tooManyScopes)) { try await session(f, t).merge(try pull(), window: consent) }
            #expect(t.refresh == nil)
        }
        #expect(merges().isEmpty && f.read()?.tokens != nil)
    }

    /// The same application for both would give the read token write access, too.
    @Test(arguments: [#"{"client_id":"abc"}"#, #"{"client_id":"abc","merge_client_id":""}"#, #"{"client_id":"abc","merge_client_id":"abc"}"#, "broken"])
    func noMergingWithoutAnOwnApp(_ file: String) async throws {
        install(file: file)
        await #expect(throws: MergeError.notSetUp) { try await session(Key(login()), Vault()).merge(try pull(), window: noWindow) }
        #expect(merges().isEmpty)
    }

    /// The app looks once more shortly before. Without a protection rule Gitea would not stop a red check.
    @Test func looksFirst() async throws {
        let z = login()
        func attempts(_ expected: MergeError) async throws {
            let t = Vault(z.id)
            await #expect(throws: expected) { try await session(Key(z), t).merge(try pull(), window: noWindow) }
            #expect(merges().isEmpty && t.purposes.isEmpty)
        }
        install(pr: prJSON(sha: "s2")); try await attempts(.pullChanged)
        install(pr: prJSON(target: "release")); try await attempts(.pullChanged)
        install(check: "failure"); try await attempts(.notReady(.checkFailed("ci")))
        install(rules: (403, "")); try await attempts(.notReady(.requiredUnknown))
// Only protected since just now: Nobody has seen that yet.
        install(rules: rule()); try await attempts(.protectedFiles)
        install(rules: rule(forbidden: true)); try await attempts(.notReady(.noOverride))
        install(pr: prJSON(state: "closed", merged: true)); try await attempts(.notReady(.merged))
    }

    // MARK: Without admin rights on the repository

    private static func branch(approvals: Int = 0, canMerge: Bool = true) -> String {
        #"{"protected":true,"required_approvals":\#(approvals),"enable_status_check":true,"status_check_contexts":["ci"],"user_can_merge":\#(canMerge)}"#
    }
    private static let consented = #"{"id":1,"state":"APPROVED","official":true,"stale":false,"dismissed":false}"#

    @Test func mergesWithoutAdminRights() async throws {
        let z = login(), t = Vault(z.id)
        install(rules: (403, ""), branch: Self.branch(approvals: 1), reviews: "[\(Self.consented)]")
        try await session(Key(z), t).merge(try pull(), window: noWindow)
        #expect(try body() == [Self.normal] && t.purposes == [.merge("a/b#1")])
    }

    /// Whatever was added since looking at it stops the merge before the finger.
    @Test func withoutAdminRightsSomethingIsMissing() async throws {
        let z = login(), refused = Self.consented.replacing("APPROVED", with: "REQUEST_CHANGES").replacing(#""id":1"#, with: #""id":2"#)
        for (branch, reviews, cause) in [
            (Self.branch(canMerge: false), "[]", Standing.notAllowedToMerge), (Self.branch(approvals: 1), "[]", .approvalsMissing(1)),
            (Self.branch(approvals: 1), "[\(Self.consented),\(refused)]", .changesRequested),
        ] {
            let t = Vault(z.id)
            install(rules: (403, ""), branch: branch, reviews: reviews)
            await #expect(throws: MergeError.notReady(cause)) { try await session(Key(z), t).merge(try pull(), window: noWindow) }
            #expect(merges().isEmpty && t.purposes.isEmpty)
        }
    }

    /// The app does not know then which files are protected. Gitea refuses, and there is no override.
    @Test(arguments: [false, true]) func unknownProtectedFiles(overriding: Bool) async throws {
        let z = login()
        install(rules: (403, ""), merge: Self.refusal, despite: (200, ""), branch: Self.branch())
        await #expect(throws: MergeError.refused("Changed protected files")) {
            try await session(Key(z), Vault(z.id)).merge(try pull(), window: noWindow)
        }
        #expect(try body() == [Self.normal])
        // Not even if someone saw a sheet as an administrator and the rights are gone afterwards.
        guard overriding else { return }
        install(rules: rule(), merge: Self.refusal, despite: (200, ""), rulesAfterwards: (403, ""), branch: Self.branch())
        await #expect(throws: MergeError.protectedFiles) {
            try await session(Key(z), Vault(z.id)).merge(try protected(), overriding: true, window: noWindow)
        }
        #expect(try body() == [Self.normal])
    }

    // MARK: Despite protected files

    private static let refusal = (405, #"{"message":"Changed protected files"}"#)
    private func protected(_ pattern: String = "x") throws -> Pull {
        try pull(files: [ChangedFile(filename: "x", status: "changed", additions: 1, deletions: 0)],
                    protection: .init(protectedFilePatterns: pattern, blockAdminMergeOverride: false))
    }
    /// With sorted fields, so that an additional one stands out, too.
    private func body() throws -> [String] {
        try merges().map { String(decoding: try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: bodyData($0)), options: .sortedKeys), as: UTF8.self) }
    }
    private static let normal = #"{"Do":"merge","head_commit_id":"s1"}"#
    private static let evenIfHidden = #"{"Do":"merge","force_merge":true,"head_commit_id":"s1"}"#

    /// First the app asks quite normally. That way Gitea checks everything else itself.
    @Test func overrideOnlyAfterGiteaRefused() async throws {
        install(rules: rule(), merge: Self.refusal, despite: (200, ""))
        let z = login(), t = Vault(z.id)
        try await session(Key(z), t).merge(try protected(), overriding: true, window: noWindow)
        #expect(try body() == [Self.normal, Self.evenIfHidden])
        #expect(t.purposes == [.mergeDespiteProtection("a/b#1")])
        // In between it reads everything once more.
        let paths = FakeServer.requests.map { $0.url!.path() }
        let first = try #require(paths.firstIndex { $0.hasSuffix("/merge") }), second = try #require(paths.lastIndex { $0.hasSuffix("/merge") })
        #expect(Set(paths[(first + 1)..<second]) == ["/api/v1/repos/a/b/pulls/1", "/api/v1/repos/a/b/branch_protections",
                                                       "/api/v1/repos/a/b/pulls/1/files", "/api/v1/repos/a/b/commits/s1/status"])
    }

    /// If Gitea has no objection at all, it stays a normal merge.
    @Test func overrideWithoutNeed() async throws {
        install(rules: rule())
        let z = login()
        try await session(Key(z), Vault(z.id)).merge(try protected(), overriding: true, window: noWindow)
        #expect(try body() == [Self.normal])
    }

    /// What else Gitea 28.4.0 says. None of it may lead to the override.
    @Test(arguments: ["Not all required status checks successful", "Does not have enough approvals", "There are requested changes",
                      "The head branch is behind the base branch", "User not allowed to merge PR", "Work in progress PRs cannot be merged",
                      "Please try again later", "There are missing code owner reviews", "There are official review requests",
                      "changed protected files", "Changed protected files.", ""])
    func otherRefusalsCount(_ cause: String) async throws {
        install(rules: rule(), merge: (405, #"{"message":"\#(cause)"}"#), despite: (200, ""))
        let z = login()
        await #expect(throws: MergeError.refused(cause.isEmpty ? "HTTP 405" : cause)) {
            try await session(Key(z), Vault(z.id)).merge(try protected(), overriding: true, window: noWindow)
        }
        #expect(try body() == [Self.normal])
    }
    @Test func theSameWordsWithAnotherStatusDoNotCount() async throws {
        let z = login()
        for code in [403, 409, 422] {
            install(rules: rule(), merge: (code, Self.refusal.1), despite: (200, ""))
            await #expect(throws: MergeError.refused("Changed protected files")) {
                try await session(Key(z), Vault(z.id)).merge(try protected(), overriding: true, window: noWindow)
            }
            #expect(try body() == [Self.normal])
        }
    }

    /// Between the two requests everything can change that Gitea does not name itself.
    @Test func noOverrideIfSomethingChangesInBetween() async throws {
        let z = login(), two = #"[{"filename":"x","status":"changed","additions":1,"deletions":0},{"filename":"y","status":"changed","additions":1,"deletions":0}]"#
        func attempts(_ expected: MergeError) async throws {
            await #expect(throws: expected) { try await session(Key(z), Vault(z.id)).merge(try protected(), overriding: true, window: noWindow) }
            #expect(try body() == [Self.normal])
        }
        install(rules: rule(), merge: Self.refusal, despite: (200, ""), checkAfterwards: "failure"); try await attempts(.notReady(.checkFailed("ci")))
        install(rules: rule(), merge: Self.refusal, despite: (200, ""), checkAfterwards: "pending"); try await attempts(.notReady(.checkRunning("ci")))
        install(afterwards: prJSON(sha: "s2"), rules: rule(), merge: Self.refusal, despite: (200, "")); try await attempts(.pullChanged)
        install(afterwards: prJSON(target: "release"), rules: rule(), merge: Self.refusal, despite: (200, "")); try await attempts(.pullChanged)
        install(afterwards: prJSON(addition: #","draft":true"#), rules: rule(), merge: Self.refusal, despite: (200, "")); try await attempts(.notReady(.draft))
        install(afterwards: prJSON(state: "closed"), rules: rule(), merge: Self.refusal, despite: (200, "")); try await attempts(.notReady(.closed))
        install(rules: rule(), merge: Self.refusal, despite: (200, ""), rulesAfterwards: rule(forbidden: true))
        try await attempts(.notReady(.noOverride))
        install(rules: rule(), merge: Self.refusal, despite: (200, ""), rulesAfterwards: (403, "")); try await attempts(.notReady(.requiredUnknown))
        install(rules: rule("{x,y}"), merge: Self.refusal, despite: (200, ""), filesAfterwards: two); try await attempts(.protectedFiles)
        install(rules: rule(), merge: Self.refusal, despite: (200, ""), rulesAfterwards: rule("other")); try await attempts(.protectedFiles)
    }

    /// Even before the finger: More is protected than was on the sheet.
    @Test func moreProtectedThanShown() async throws {
        let z = login(), t = Vault(z.id)
        install(rules: rule("{x,y}"), merge: Self.refusal, despite: (200, ""),
               files: #"[{"filename":"x","status":"changed","additions":1,"deletions":0},{"filename":"y","status":"changed","additions":1,"deletions":0}]"#)
        await #expect(throws: MergeError.protectedFiles) { try await session(Key(z), t).merge(try protected(), overriding: true, window: noWindow) }
        #expect(merges().isEmpty && t.purposes.isEmpty)
    }

    /// No override without a sheet, even if Gitea sends exactly this refusal.
    @Test func normalMergeNeverBecomesAnOverride() async throws {
        let z = login()
        install(merge: Self.refusal, despite: (200, ""))
        await #expect(throws: MergeError.refused("Changed protected files")) { try await session(Key(z), Vault(z.id)).merge(try pull(), window: noWindow) }
        #expect(try body() == [Self.normal])
        install(rules: rule(), merge: Self.refusal, despite: (200, ""))
        await #expect(throws: MergeError.protectedFiles) { try await session(Key(z), Vault(z.id)).merge(try protected(), window: noWindow) }
        #expect(merges().isEmpty)
    }

    /// If the connection breaks at the first or second request, no other one follows.
    @Test(arguments: [URLError.networkConnectionLost.rawValue, 502, 500]) func overrideUnclear(_ code: Int) async throws {
        let z = login()
        func merge() async throws { try await session(Key(z), Vault(z.id)).merge(try protected(), overriding: true, window: noWindow) }
        install(rules: rule(), merge: (code, ""), despite: (200, ""))
        await #expect(throws: MergeError.unclear) { try await merge() }
        #expect(try body() == [Self.normal])
        install(rules: rule(), merge: Self.refusal, despite: (code, ""))
        await #expect(throws: MergeError.unclear) { try await merge() }
        #expect(try body() == [Self.normal, Self.evenIfHidden])
        install(rules: rule(), merge: Self.refusal, despite: (405, #"{"message":"no"}"#))
        await #expect(throws: MergeError.refused("no")) { try await merge() }
        #expect(merges().count == 2)
    }

    @Test func giteaRefuses() async throws {
        let z = login()
        for code in [403, 404, 405, 409, 423] {
            install(merge: (code, #"{"message":"Does not have enough approvals"}"#))
            await #expect(throws: MergeError.refused("Does not have enough approvals")) { try await session(Key(z), Vault(z.id)).merge(try pull(), window: noWindow) }
            #expect(merges().count == 1)
        }
        install(merge: (405, "<html>"))
        await #expect(throws: MergeError.refused("HTTP 405")) { try await session(Key(z), Vault(z.id)).merge(try pull(), window: noWindow) }
        // One more commit came between the recheck and the merge.
        install(afterwards: prJSON(sha: "s2"), merge: (409, #"{"message":"head out of date"}"#))
        await #expect(throws: MergeError.pullChanged) { try await session(Key(z), Vault(z.id)).merge(try pull(), window: noWindow) }
    }

    /// If the connection breaks, Gitea decides what counts. Nothing is ever repeated.
    @Test(arguments: [URLError.networkConnectionLost.rawValue, URLError.timedOut.rawValue, 502, 504, 302])
    func unclearResult(_ code: Int) async throws {
        let z = login()
        install(afterwards: prJSON(state: "closed", merged: true), merge: (code, ""))
        try await session(Key(z), Vault(z.id)).merge(try pull(), window: noWindow)
        #expect(merges().count == 1)
        install(merge: (code, ""))
        await #expect(throws: MergeError.unclear) { try await session(Key(z), Vault(z.id)).merge(try pull(), window: noWindow) }
        #expect(merges().count == 1)
    }

    /// If the request never arrived, nothing is unclear.
    @Test func unreachable() async throws {
        let z = login()
        install(merge: (URLError.cannotConnectToHost.rawValue, ""))
        await #expect(throws: URLError.self) { try await session(Key(z), Vault(z.id)).merge(try pull(), window: noWindow) }
        #expect(merges().count == 1)
    }

    @Test func signingOutAlsoDeletesMerging() async throws {
        let z = login(), t = Vault(z.id), f = Key(z)
        try await session(f, t).signOut()
        #expect(f.read() == nil && t.refresh == nil)
    }

    /// Signing out while the finger is being asked for: After that, nothing may be merged or stored anymore.
    @Test func signingOutWins() async throws {
        install()
        let z = login(), f = Key(z), t = Vault(z.id) { f.write(nil) }
        await #expect(throws: CancellationError.self) { try await session(f, t).merge(try pull(), window: noWindow) }
        #expect(merges().isEmpty && t.refresh != "r-new")
    }

    @Test func nothingWithoutALogin() async throws {
        install()
        await #expect(throws: SignInError.signInAgain) { try await session(Key(nil), Vault()).merge(try pull(), window: noWindow) }
        #expect(FakeServer.requests.isEmpty)
    }

    @Test func showsNoSecrets() {
        let z = MergeCredential(clientID: "merge", refresh: "r-old")
        var dump = ""
        Swift.dump(z, to: &dump)
        #expect(!"\(z) \(String(reflecting: z)) \(dump)".contains("r-old"))
    }
} }

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var value: Int { lock.withLock { n } }
    func increment() { lock.withLock { n += 1 } }
}
