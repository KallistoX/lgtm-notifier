#if os(macOS) || os(Linux)
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Synchronization
import Testing
@testable import LGTMCore

let giteaProgram = ProcessInfo.processInfo.environment["LGTM_GITEA"]
private let runner = ProcessInfo.processInfo.environment["LGTM_RUNNER"]

/// Plays through signing in and reading with a real Gitea that only runs for this test. Only runs with `LGTM_GITEA=<path of the gitea program>`, see
/// tools/gitea-probe.
@Suite(.enabled(if: giteaProgram != nil), .crypto) struct ProbeTests {
    @Test(.timeLimit(.minutes(2))) func signInAndRead() async throws {
        let g = try await ThrowawayGitea(program: giteaProgram!)
        defer { g.stop() }

        // Gitea does not accept a foreign scheme, but it does accept ours.
        #expect(try await g.api("POST", "user/applications/oauth2", g.app("foreign", "evil.app://x")).0 == 400)
        let (id, clientID) = try await g.create("LGTM")
        let a = SignIn(server: Server(base: g.base), clientID: clientID)

        // Signing in as in the browser window, up to a usable token.
        let v = a.begin()
        let (new, account) = try await a.exchange(code: a.code(from: g.consent(v.url), attempt: v), attempt: v)
        #expect(account ?? 0 > 0)
        let store = Key()
        let token = try await a.ready(new) { await store.put($0) }
        let verified = try #require(await store.content)
        #expect(verified.verified)

        // Reading works, including everything the app needs for a pull request.
        let data = Gitea(base: g.base, token: token, account: try #require(account))
        let state = try await data.load()
        #expect(state.notLoaded.isEmpty)
        let pr = try #require(state.pulls.first)
        #expect(state.pulls.count == 1 && pr.id == "dom/a#1" && !pr.protectionUnknown)
        #expect(pr.standing == .checkMissing("ci"))
        #expect(try await data.files(pr).map(\.filename) == ["x.txt"])
        #expect(try await data.changes(pr).map { [$0.path, "\($0.plus)"] } == [["x.txt", "1"]])
        #expect(try await data.commits(pr).count == 1)

        // Writing does not work.
        #expect(try await g.api("POST", "repos/dom/a/pulls/1/merge", #"{"Do":"merge"}"#, token: token).0 == 403)
        #expect(try await g.api("POST", "repos/dom/a/issues/1/comments", #"{"body":"x"}"#, token: token).0 == 403)

        // Recently merged: The branch has the same name again afterwards, the checks stay those of the merged commit.
        #expect(try await g.api("DELETE", "repos/dom/a/branch_protections/main").0 == 204)
        #expect(try await g.api("POST", "repos/dom/a/statuses/\(pr.pr.head.sha)", #"{"context":"ci","state":"success"}"#).0 == 201)
        var code = 0
        // After the change Gitea briefly checks whether it can be merged.
        for _ in 0..<40 where code != 200 {
            code = try await g.api("POST", "repos/dom/a/pulls/1/merge", #"{"Do":"merge","delete_branch_after_merge":true}"#).0
            if code != 200 { try await Task.sleep(for: .milliseconds(250)) }
        }
        #expect(code == 200)
        #expect(try await g.api("POST", "repos/dom/a/contents/new.txt", #"{"content":"eQ==","message":"new","branch":"main","new_branch":"\#(pr.pr.head.ref)"}"#).0 == 201)
        var history = MergeHistory()
        try await data.loadMore(&history, RepoLevels(server: ""))
        #expect(history.list.map(\.id) == ["dom/a#1"] && history.finished)
        let merged = try await data.mergedPull(try #require(history.list.first))
        #expect(merged.pr.head.sha != pr.pr.head.sha)
        #expect(merged.checks.map(\.context) == ["ci"] && merged.light.color == .green)
        #expect(merged.pr.mergedBy?.login == "dom" && merged.obstacle == .merged)
        #expect(try await data.files(merged).map(\.filename) == ["x.txt"])
        #expect(try await data.changes(merged).map(\.path) == ["x.txt"])
        #expect(try await data.commits(merged).map(\.sha) == [pr.pr.head.sha])

        // Refreshing works, even twice with the same token: iPhone and simulator do not get in each other's way.
        let old = Tokens(access: verified.access, refresh: verified.refresh, expiry: .distantPast)
        for _ in 0..<2 { _ = try await a.ready(old) { _ in } }

        // A typo in the scopes is noticed instead of giving full access.
        let b = SignIn(server: Server(base: g.base), clientID: try await g.create("typo").clientID, scopes: "read:repository read:isue")
        let w = b.begin()
        let (tooMuch, _) = try await b.exchange(code: b.code(from: g.consent(w.url), attempt: w), attempt: w)
        // Up to version 28 Gitea gives too many scopes for it, after that too few.
        await #expect(performing: { try await b.ready(tooMuch) { _ in } }, throws: { [.tooManyScopes, .missingScopes].contains($0 as? SignInError) })

        // If the application is gone, the app says "Please sign in again".
        #expect(try await g.api("DELETE", "user/applications/oauth2/\(id)").0 == 204)
        await #expect(throws: SignInError.signInAgain) { try await a.ready(old) { _ in } }
        // Also with a token that is still valid according to the clock: That is how the app notices the next time it loads.
        let keychain = Box(Login(server: Server(base: g.base), clientID: clientID, tokens: verified, account: account))
        await #expect(throws: SignInError.signInAgain) { try await Session(store: keychain).load() }
        #expect(keychain.content.withLock { $0 != nil && $0?.tokens == nil })
    }

    /// Only with what Gitea ships with: sign in and merge, then with expired tokens and after a revocation.
    @Test(.timeLimit(.minutes(2))) func unprepared() async throws {
        let g = try await ThrowawayGitea(program: giteaProgram!, prepared: false)
        defer { g.stop() }
        #expect(try await g.api("POST", "repos/dom/a/contents/y.txt", #"{"content":"eQ==","message":"y","branch":"main","new_branch":"c"}"#).0 == 201)
        #expect(try await g.api("POST", "repos/dom/a/pulls", #"{"title":"fix: y","head":"c","base":"main"}"#).0 == 201)
        let keychain = Box(nil), vault = Vault(), s = Session(store: keychain, mergeStore: vault, pause: .milliseconds(200)), window = ConsentWindow { try await g.consent($0) }
        func signIn() async throws { try await s.signIn(Server(base: g.base), method: .automatic, retry: { false }, page: window) }
        func merge(_ n: Int) async throws {
            let v = try #require(try await s.load().pulls.first { $0.pr.number == n })
            #expect(try await g.api("POST", "repos/dom/a/statuses/\(v.pr.head.sha)", #"{"context":"ci","state":"success"}"#).0 == 201)
            let ready = try await wait(on: nil) { try await s.refresh(v) }
            try await patient { try await s.merge(ready, page: window) }
        }

        try await signIn()
        #expect(await window.names == [.giteaApp])
        #expect(try await s.load().pulls.map(\.id) == ["dom/a#2", "dom/a#1"])
        // The first time Gitea asks about the other entry.
        try await merge(1)
        #expect(await window.names == [.giteaApp, .gitCredentialOAuth])

        // The token is valid for 10 seconds here instead of an hour. After that Gitea no longer accepts the old one, the app gets a new one, without a window.
        let old = try #require(keychain.read()?.tokens?.access)
        try await Task.sleep(for: .seconds(11))
        #expect(try await g.api("GET", "repos/dom/a", token: old).0 == 401)
        try await merge(2)
        #expect(await window.names.count == 2)
        #expect(try await s.load().pulls.isEmpty)

        // Revoked in Gitea: The app notices and signs in again the same way.
        try await g.revoke("Gitea App")
        await #expect(throws: SignInError.signInAgain) { try await s.load() }
        #expect(keychain.read() != nil && keychain.read()?.tokens == nil)
        try await signIn()
        #expect(try await s.load().notLoaded.isEmpty)
        #expect(await window.names == [.giteaApp, .gitCredentialOAuth, .giteaApp])

        // Someone allows changing issues on another device. From 28.1 on that counts here as well, and reading goes on.
        let severalScopes = try await g.version().compare("28.1", options: .numeric) != .orderedAscending
        if severalScopes {
            let board = SignIn(server: Server(base: g.base), clientID: OAuthApp.giteaApp.clientID, scopes: "read:repository write:issue openid"), v = board.begin()
            _ = try await board.exchange(code: board.code(from: g.consent(v.url), attempt: v), attempt: v)
            #expect(try await s.load().notLoaded.isEmpty)
            let token = try #require(keychain.read()?.tokens?.access)
            #expect(try await g.api("POST", "repos/dom/a/issues/1/comments", #"{"body":"x"}"#, token: token).0 == 201)
        }

        // Another program authorizes "Gitea App" with more scopes. 28.0 refuses that, later versions apply it to LGTM as well. At the next refresh the
        // app throws its token away.
        let others = SignIn(server: Server(base: g.base), clientID: OAuthApp.giteaApp.clientID, scopes: "write:repository read:issue openid"), v = others.begin()
        let url = try await g.consent(v.url)
        if !severalScopes {
            #expect(throws: SignInError.otherScopes(.giteaApp)) { try others.code(from: url, attempt: v) }
            _ = try await s.load()
        } else {
            _ = try await others.exchange(code: others.code(from: url, attempt: v), attempt: v)
            await #expect(throws: SignInError.tooManyScopes) { try await s.load() }
            #expect(keychain.read() != nil && keychain.read()?.tokens == nil)
        }
    }

    /// Some servers take each refresh token only once. Back in the app, everything loads at the same time, and nobody gets signed out.
    @Test(.timeLimit(.minutes(2))) func refreshTokensOnlyOnce() async throws {
        let g = try await ThrowawayGitea(program: giteaProgram!, prepared: false, refreshOnce: true)
        defer { g.stop() }
        let keychain = Box(nil), s = Session(store: keychain)
        try await s.signIn(Server(base: g.base), method: .automatic, retry: { false }, page: ConsentWindow { try await g.consent($0) })
        let first = try #require(keychain.read()?.tokens)
        for _ in 0..<2 {
            async let list = s.load(), repos = s.allRepos(), again = s.load()
            let (first, second, names) = try await (list.pulls.count, again.pulls.count, repos.map(\.name))
            #expect(first == 1 && second == 1 && names == ["dom/a"])
        }
        #expect(keychain.read()?.tokens != nil)
        // The same while someone consents to editing: That makes the old refresh token useless.
        if try await g.version().compare("28.1", options: .numeric) != .orderedAscending {
            async let consent: Void = s.setUpEditing(page: ConsentWindow { try await g.consent($0) })
            for _ in 0..<5 { #expect(try await s.load().pulls.count == 1) }
            try await consent
            #expect(try await s.load().pulls.count == 1 && keychain.read()?.tokens != nil)
        }
        // This server really is one of them.
        let a = SignIn(server: Server(base: g.base), clientID: OAuthApp.giteaApp.clientID)
        await #expect(throws: SignInError.signInAgain) { try await a.ready(Tokens(access: "", refresh: first.refresh, expiry: .distantPast)) { _ in } }
    }

    /// Boards and issues with the scopes LGTM has: for someone who administers the repository, for someone who only works on it, and in every way in which
    /// there can be none.
    @Test(.timeLimit(.minutes(2))) func boardsAndIssues() async throws {
        let g = try await ThrowawayGitea(program: giteaProgram!)
        defer { g.stop() }
        @discardableResult func perform(_ method: String, _ path: String, _ content: String? = nil) async throws -> Data {
            let (code, d) = try await g.api(method, path, content)
            guard code / 100 == 2 else { throw ThrowawayGitea.Failure(description: "\(method) \(path): \(code) \(String(decoding: d, as: UTF8.self))") }
            return d
        }
        func make(_ path: String, _ content: String) async throws -> Int {
            let d = try await perform("POST", path, content)
            return try giteaDecoder().decode(Made.self, from: d).id
        }
        let a = SignIn(server: Server(base: g.base), clientID: try await g.create("LGTM").clientID)
        func data(_ name: String) async throws -> Gitea {
            let v = a.begin()
            try await g.signIn(name)
            let (t, account) = try await a.exchange(code: a.code(from: g.consent(v.url), attempt: v), attempt: v)
            return Gitea(base: g.base, token: try await a.ready(t) { _ in }, account: try #require(account))
        }
        // Eva may write, but does not administer. Leo's team may see issues, but not boards.
        for n in ["eva", "leo"] { #expect(try await g.createUser(n) == 201) }
        try await perform("PUT", "repos/dom/a/collaborators/eva", #"{"permission":"write"}"#)
        let dom = try await data("dom"), eva = try await data("eva"), leo = try await data("leo"), both = [dom, eva]

        // Without a board. Up to 1.27 there is no address for them either.
        let start = try await dom.repo("dom/a")
        #expect(start == RepoParts(name: "dom/a", hasBoards: true, hasIssues: true, openIssues: 0, archived: false))
        for who in both {
            #expect(try await who.boards(start).isEmpty)
            #expect(try await who.issues(start) == [])
        }
        guard try await g.version().compare("28.0", options: .numeric) != .orderedAscending else { return }

        let label = try await make("repos/dom/a/labels", ##"{"name":"prio/high","color":"#ee0701"}"##)
        let two = try await make("repos/dom/a/issues", #"{"title":"two","body":"- [x] a\n- [ ] b","labels":[\#(label)]}"#)
        let done = try await make("repos/dom/a/issues", #"{"title":"three"}"#)
        let pull = try giteaDecoder().decode(Made.self, from: try await perform("GET", "repos/dom/a/issues/1")).id
        let old = try await make("repos/dom/a/projects", #"{"title":"Overview"}"#), new = try await make("repos/dom/a/projects", #"{"title":"From a template","template_type":"basic_kanban"}"#)
        let doing = try await make("repos/dom/a/projects/\(old)/columns", ##"{"title":"Doing","color":"#00AABB"}"##), long = try await make("repos/dom/a/projects/\(old)/columns", #"{"title":"Long"}"#)
        for (i, card) in [done, pull, two].enumerated() {
            try await perform("POST", "repos/dom/a/projects/\(old)/columns/\(doing)/issues/\(card)")
            try await perform("POST", "repos/dom/a/projects/\(old)/issues/\(card)/move", #"{"column_id":\#(doing),"sorting":\#(i)}"#)
        }
        // It stays in its column.
        try await perform("PATCH", "repos/dom/a/issues/3", #"{"state":"closed"}"#)

        for who in both {
            let r = try #require(try await who.allRepos().first)
            #expect(r.name == "dom/a" && r.hasBoards && r.openIssues == 1)
            #expect(try await who.repo("dom/a") == r)
            let boards = try await who.boards(r)
            #expect(boards == [Board(repo: "dom/a", id: old, title: "Overview", openIssues: 2, closedIssues: 1), Board(repo: "dom/a", id: new, title: "From a template", openIssues: 0, closedIssues: 0)])
            let columns = try await who.columns(boards[0])
            #expect(columns.suffix(2).map(\.id) == [doing, long] && columns.suffix(2).map(\.title) == ["Doing", "Long"] && columns.suffix(2).map(\.color) == ["00aabb", nil])
            #expect(try await who.columns(boards[1]).count > 2)
            let cards = try await who.cards(columns[columns.count - 2])
            #expect(cards.cards.map(\.id) == [done, pull, two] && cards.total == 3 && !cards.hasMore)
            #expect(cards.cards.map(\.isPull) == [false, true, false] && cards.cards.map(\.state) == [.closed, .open, .open])
            #expect(cards.cards[2].checklist == Checklist(done: 1, total: 2) && cards.cards[2].labels == [CardLabel(id: label, name: "prio/high", color: "ee0701")])
            #expect(cards.cards[2].author == "dom" && cards.cards[2].createdAt != nil && cards.cards[2].url?.path() == "/dom/a/issues/2")
            #expect(try await who.issues(r) == [cards.cards[2]])
            let labels: [CardLabel] = try await who.labels("dom/a")
            #expect(labels == cards.cards[2].labels)
            // With these scopes nobody changes anything.
            #expect(try await g.api("POST", "repos/dom/a/projects/\(old)/issues/\(two)/move", #"{"column_id":\#(long)}"#, token: who.token).0 == 403)
            #expect(try await g.api("POST", "repos/dom/a/issues/2/labels", #"{"labels":[\#(label)]}"#, token: who.token).0 == 403)
        }

        // Another repository has issues, but nothing on a board.
        try await perform("POST", "user/repos", #"{"name":"b","auto_init":true,"private":true,"default_branch":"main"}"#)
        _ = try await make("repos/dom/b/issues", #"{"title":"one"}"#)
        _ = try await make("repos/dom/b/projects", #"{"title":"Empty"}"#)
        #expect(try await dom.reposWithBoard(dom.allRepos()) == ["dom/a"])
        #expect(try await eva.reposWithBoard(eva.allRepos()) == ["dom/a"])
        try await perform("PATCH", "repos/dom/a/projects/\(old)", #"{"state":"closed"}"#)
        #expect(try await dom.reposWithBoard(dom.allRepos()).isEmpty)
        try await perform("PATCH", "repos/dom/a/projects/\(old)", #"{"state":"open"}"#)

        // More than fit on one page. Then one gets taken away between the first page and the second.
        var last = 0
        for n in 1...51 {
            last = try await make("repos/dom/a/issues", #"{"title":"n\#(n)"}"#)
            try await perform("POST", "repos/dom/a/projects/\(old)/columns/\(long)/issues/\(last)")
        }
        let column = BoardColumn(repo: "dom/a", board: old, id: long, title: "Long", color: nil), page = try await eva.cards(column)
        #expect(page.cards.count == 50 && page.total == 51 && page.hasMore)
        let everything = try await eva.moreCards(column, after: page)
        #expect(everything.cards.count == 51 && everything.pages == 2 && !everything.hasMore)
        #expect(try await eva.issues(start)?.count == 52)
        try await perform("DELETE", "repos/dom/a/projects/\(old)/columns/\(long)/issues/\(page.cards[0].id)")
        let shorter = try await eva.moreCards(column, after: page)
        #expect(shorter.cards == Array(everything.cards.dropFirst()) && shorter.total == 50 && !shorter.hasMore)

        // Turned off. What the repository says about itself is enough, and asking anyway comes to the same, unless someone administers it.
        try await perform("PATCH", "repos/dom/a", #"{"has_projects":false}"#)
        for who in both { #expect(try await !who.repo("dom/a").hasBoards) }
        #expect(try await eva.boards(start).isEmpty)
        try await perform("PATCH", "repos/dom/a", #"{"has_projects":true,"projects_mode":"owner"}"#)
        for who in both {
            #expect(try await !who.repo("dom/a").hasBoards)
            #expect(try await who.boards(start).isEmpty)
        }
        try await perform("PATCH", "repos/dom/a", #"{"has_projects":true,"projects_mode":"repo"}"#)
        for who in both {
            #expect(try await who.repo("dom/a").hasBoards)
            #expect(try await who.boards(start).count == 2)
        }
        try await perform("PATCH", "repos/dom/a", #"{"has_issues":false}"#)
        for who in both { #expect(try await !who.repo("dom/a").hasIssues) }
        #expect(try await eva.issues(start) == nil)
        try await perform("PATCH", "repos/dom/a", #"{"has_issues":true,"external_tracker":{"external_tracker_url":"https://tracker.example","external_tracker_format":"https://tracker.example/{index}","external_tracker_style":"numeric"}}"#)
        for who in both { #expect(try await !who.repo("dom/a").hasIssues) }

        // Leo may not see the board of the company, but its issues.
        try await perform("POST", "orgs", #"{"username":"company"}"#)
        try await perform("POST", "orgs/company/repos", #"{"name":"open","private":true,"auto_init":true,"default_branch":"main"}"#)
        let team = try await make("orgs/company/teams", #"{"name":"readers","permission":"read","units":["repo.code","repo.issues"],"includes_all_repositories":true}"#)
        try await perform("PUT", "teams/\(team)/members/leo")
        _ = try await make("repos/company/open/projects", #"{"title":"Hidden"}"#)
        _ = try await make("repos/company/open/issues", #"{"title":"Visible"}"#)
        let company = try #require(try await leo.allRepos().first)
        #expect(company.name == "company/open" && company.hasBoards)
        #expect(try await leo.boards(company).isEmpty)
        #expect(try await leo.issues(company)?.count == 1)
        #expect(try await dom.boards(company).count == 1)

        // Archived: still there to look at. Renamed and deleted: an error, and not a repository without a board.
        try await perform("PATCH", "repos/company/open", #"{"archived":true}"#)
        #expect(try await dom.repo("company/open").archived)
        #expect(try await dom.boards(company).count == 1)
        try await perform("PATCH", "repos/company/open", #"{"archived":false}"#)
        try await perform("PATCH", "repos/company/open", #"{"name":"new"}"#)
        await #expect(throws: FetchError.http(301)) { try await dom.boards(company) }
        await #expect(throws: FetchError.http(301)) { try await dom.repo("company/open") }
        try await perform("DELETE", "repos/company/new")
        let gone = RepoParts(name: "company/new", hasBoards: true, hasIssues: true, openIssues: 0, archived: false)
        await #expect(throws: FetchError.http(404)) { try await dom.boards(gone) }
        await #expect(throws: FetchError.http(404)) { try await dom.issues(gone) }
    }

    /// Ticking checkboxes with the normal sign-in: the consent on the way, everything that Gitea refuses, and the way back to only reading.
    @Test(.timeLimit(.minutes(2))) func ticking() async throws {
        let g = try await ThrowawayGitea(program: giteaProgram!)
        defer { g.stop() }
        func perform(_ method: String, _ path: String, _ content: String? = nil, asUser: String? = nil) async throws {
            let (code, d) = try await g.api(method, path, content, asUser: asUser)
            guard code / 100 == 2 else { throw ThrowawayGitea.Failure(description: "\(method) \(path): \(code) \(String(decoding: d, as: UTF8.self))") }
        }
        func json(_ o: [String: Any]) throws -> String { String(decoding: try JSONSerialization.data(withJSONObject: o), as: UTF8.self) }
        func boxes(_ text: String) -> [Checkbox] { Block.parse(text, .init(more: "", image: "")).checkboxes }
        func same(_ a: String?, _ b: String?) -> Bool { a.map { Array($0.utf8) } == b.map { Array($0.utf8) } }
        let server = Server(base: g.base), read = try await g.create("LGTM").clientID, merging = try await g.create("LGTM Merging").clientID
        try g.place(#"{"client_id":"\#(read)","merge_client_id":"\#(merging)"}"#)
        /// Signs in on one more device, only for reading.
        func device(_ name: String) async throws -> Device {
            let d = Device { try await g.signIn(name); return try await g.consent($0) }
            try await d.session.signIn(server, method: .configured, retry: { false }, page: d.window)
            return d
        }
        // Eva may only read, Mia may write.
        for (n, right) in [("eva", "read"), ("mia", "write")] {
            #expect(try await g.createUser(n) == 201)
            try await perform("PUT", "repos/dom/a/collaborators/\(n)", #"{"permission":"\#(right)"}"#)
        }
        // Everything that could get lost on the way: comments, both kinds of line ends, spaces at the end and more than ASCII.
        let text = "Ä 🧑‍🧑‍🧒 <!-- hidden [ ] -->\r\n\r\n- [ ] <!-- approve=a -->one  \r\n- [ ] two\n- [x] three\n\n"
        try await perform("POST", "repos/dom/a/issues", json(["title": "two", "body": text]))
        let dom = try await device("dom"), s = dom.session, before = try #require(dom.login)
        func issue(_ d: Device, _ n: Int = 2) async throws -> Card { try await d.session.withGitea { try await $0.issue("dom/a", n) } }
        let first = try await issue(dom)
        print("PROBE the text arrives as it was sent: \(same(first.text, text))")
        guard first.canTick else {
            // Only an old Gitea may lack this. A new one that leaves it out takes the checkboxes away from the app.
            #expect(try await g.version().compare("28.1", options: .numeric) == .orderedAscending)
            await #expect(throws: EditError.notSupported) { try await s.tick(boxes(first.text)[0], in: first, of: "dom/a", page: dom.window) }
            return
        }
        guard try await g.version().compare("28.1", options: .numeric) != .orderedAscending else {
            await #expect(throws: EditError.consent(.otherScopes(.own(read)))) { try await s.tick(boxes(first.text)[0], in: first, of: "dom/a", page: dom.window) }
            return
        }
        // Merging is allowed already, and stays so through everything that follows.
        try await s.setUpMerging(page: dom.window)
        #expect(await dom.window.names.count == 2)

        // The first time Gitea asks, for the same entry. Then never again. Only one byte of the text changes.
        let ticked = try await s.tick(boxes(first.text)[0], in: first, of: "dom/a", page: dom.window)
        #expect(await dom.window.names == [.own(read), .own(merging), .own(read)])
        #expect(same(ticked.text, boxes(first.text)[0].toggled(in: first.text)) && ticked.checklist == Checklist(done: 2, total: 3))
        #expect(try #require(ticked.contentVersion) > first.contentVersion!)
        #expect(try await issue(dom) == ticked)
        let back = try await s.tick(boxes(ticked.text)[0], in: ticked, of: "dom/a", page: dom.window)
        #expect(same(back.text, first.text))
        #expect(await dom.window.names.count == 3)
        let after = try #require(dom.login), access = try #require(after.tokens?.access)
        // The token itself may be the same: Gitea makes it from the entry and the time in whole seconds.
        #expect(after.id == before.id && after.account == before.account)

        // This token can do nothing else: no merging, no commits, no rules.
        #expect(try await g.api("POST", "repos/dom/a/pulls/1/merge", #"{"Do":"merge"}"#, token: access).0 == 403)
        #expect(try await g.api("POST", "repos/dom/a/contents/new.txt", #"{"content":"eQ==","message":"new","branch":"main"}"#, token: access).0 == 403)
        #expect(try await g.api("DELETE", "repos/dom/a/branch_protections/main", token: access).0 == 403)
        #expect(try await g.api("PATCH", "repos/dom/a", #"{"private":false}"#, token: access).0 == 403)

        // An old version: Gitea takes nothing.
        let (stale, answer) = try await g.api("PATCH", "repos/dom/a/issues/2", json(["body": "lost", "content_version": first.contentVersion!]), token: access)
        print("PROBE an old content_version: \(stale) \(String(decoding: answer.prefix(200), as: UTF8.self))")
        #expect((400..<500).contains(stale))
        #expect(try await issue(dom) == back)
        // Someone else has changed the text. The app does not even send it.
        try await perform("PATCH", "repos/dom/a/issues/2", json(["body": text + "- [ ] four"]))
        await #expect(performing: { try await s.tick(boxes(back.text)[0], in: back, of: "dom/a", page: dom.window) }, throws: {
            if case .textChanged(let c) = $0 as? EditError { same(c.text, first.text + "- [ ] four") } else { false }
        })
        // A title does not count as a change of the text.
        var card = try await issue(dom)
        try await perform("PATCH", "repos/dom/a/issues/2", #"{"title":"new"}"#)
        print("PROBE a new title counts for content_version: \(try await issue(dom).contentVersion != card.contentVersion)")
        card = try await s.tick(boxes(card.text)[3], in: card, of: "dom/a", page: dom.window)
        #expect(card.title == "new" && card.checklist == Checklist(done: 2, total: 4))
        // Also when the issue is closed.
        try await perform("PATCH", "repos/dom/a/issues/2", #"{"state":"closed"}"#)
        card = try await s.tick(boxes(card.text)[3], in: card, of: "dom/a", page: dom.window)
        #expect(card.state == .closed && card.checklist == Checklist(done: 1, total: 4))

        // The text of a pull request, like the checkbox of Renovate. Also where issues are turned off.
        try await perform("PATCH", "repos/dom/a/pulls/1", json(["body": "x\r\n\r\n---\n\n- [ ] <!-- rebase-check -->Rebase"]))
        var pull = try #require(try await s.load().pulls.first)
        for on in [true, false] {
            try await perform("PATCH", "repos/dom/a", #"{"has_issues":\#(on)}"#)
            let old = try #require(pull.pr.body), new = try await s.tick(boxes(old)[0], in: pull, page: dom.window)
            #expect(same(new.pr.body, boxes(old)[0].toggled(in: old)) && new.pr.head.sha == pull.pr.head.sha && new.obstacle == pull.obstacle)
            pull = new
        }
        try await perform("PATCH", "repos/dom/a", #"{"has_issues":true}"#)

        // Whoever may only read gets a clear no, except for what they wrote themselves.
        let eva = try await device("eva"), mia = try await device("mia")
        await #expect(throws: EditError.notAllowed) { try await eva.session.tick(boxes(card.text)[0], in: card, of: "dom/a", page: eva.window) }
        let (no, reason) = try await g.api("PATCH", "repos/dom/a/issues/2", json(["body": "lost", "content_version": card.contentVersion!]), token: try #require(eva.login?.tokens?.access))
        print("PROBE without the right to write: \(no) \(String(decoding: reason.prefix(200), as: UTF8.self))")
        #expect(try await issue(dom) == card)
        try await perform("POST", "repos/dom/a/issues", #"{"title":"three","body":"- [ ] a"}"#, asUser: "eva")
        let own = try await issue(eva, 3)
        #expect(try await eva.session.tick(boxes(own.text)[0], in: own, of: "dom/a", page: eva.window).text == "- [x] a")
        card = try await mia.session.tick(boxes(card.text)[0], in: card, of: "dom/a", page: mia.window)
        #expect(card.checklist == Checklist(done: 2, total: 4))

        try await perform("PATCH", "repos/dom/a", #"{"archived":true}"#)
        await #expect(throws: EditError.archived) { try await s.tick(boxes(card.text)[0], in: card, of: "dom/a", page: dom.window) }
        try await perform("PATCH", "repos/dom/a", #"{"archived":false}"#)

        // One more device signs in just for reading. Gitea keeps one set of scopes for each entry, so that may take it away here, and then it asks again.
        let pages = await dom.window.names.count, second = try await device("dom")
        #expect(try await s.load().notLoaded.isEmpty)
        card = try await s.tick(boxes(card.text)[0], in: card, of: "dom/a", page: dom.window)
        print("PROBE another device that signs in takes the scope away: \(await dom.window.names.count > pages)")
        // From now on it counts there as well, without a page.
        card = try await second.session.tick(boxes(card.text)[0], in: card, of: "dom/a", page: second.window)
        #expect(await second.window.names.count == 1)

        // Someone else is signed in in the browser. Nothing changes here.
        let kept = try #require(dom.login?.tokens?.access)
        let wrong = ConsentWindow { try await g.signIn("mia"); return try await g.consent($0) }
        await #expect(throws: EditError.consent(.otherAccount)) { try await s.forgetEditing(page: wrong) }
        #expect(dom.login?.tokens?.access == kept)

        // The way back. After it the login can only read, on every device. Whoever can only read does not see the page.
        try await s.forgetEditing(page: dom.window)
        #expect(dom.login?.id == before.id)
        for d in [dom, second] {
            #expect(try await d.session.load().notLoaded.isEmpty)
            #expect(try await g.api("PATCH", "repos/dom/a/issues/2", #"{"title":"lost"}"#, token: try #require(d.login?.tokens?.access)).0 == 403)
        }
        #expect(try await g.api("PATCH", "repos/dom/a/issues/2", #"{"title":"lost"}"#, token: kept).0 / 100 == 4)
        let shown = await dom.window.names.count
        try await s.forgetEditing(page: dom.window)
        #expect(await dom.window.names.count == shown)
        try await s.setUpEditing(page: dom.window)
        try await s.setUpEditing(page: dom.window)
        #expect(await dom.window.names.count == shown + 1)

        // Merging still needs no new consent, only the finger.
        #expect(try await s.mergingAllowed())
        #expect(try await g.api("POST", "repos/dom/a/statuses/\(pull.pr.head.sha)", #"{"context":"ci","state":"success"}"#).0 == 201)
        let ready = try await wait(on: nil) { try await s.refresh(pull) }
        try await patient { try await s.merge(ready, page: dom.window) }
        #expect(await dom.window.names.count == shown + 1)
    }

    /// Moving cards and changing labels, for someone who administers the repository and for someone who only works on it.
    @Test(.timeLimit(.minutes(2))) func movingAndLabels() async throws {
        let g = try await ThrowawayGitea(program: giteaProgram!)
        defer { g.stop() }
        guard try await g.version().compare("28.1", options: .numeric) != .orderedAscending else { return }
        @discardableResult func perform(_ method: String, _ path: String, _ content: String? = nil) async throws -> Data {
            let (code, d) = try await g.api(method, "repos/dom/a\(path)", content)
            guard code / 100 == 2 else { throw ThrowawayGitea.Failure(description: "\(method) \(path): \(code) \(String(decoding: d, as: UTF8.self))") }
            return d
        }
        func make(_ path: String, _ content: String) async throws -> Int {
            let d = try await perform("POST", path, content)
            return try giteaDecoder().decode(Made.self, from: d).id
        }
        try g.place(#"{"client_id":"\#(try await g.create("LGTM").clientID)","merge_client_id":"\#(try await g.create("LGTM Merging").clientID)"}"#)
        func device(_ name: String) async throws -> Device {
            let d = Device { try await g.signIn(name); return try await g.consent($0) }
            try await d.session.signIn(Server(base: g.base), method: .configured, retry: { false }, page: d.window)
            return d
        }
        for (n, right) in [("eva", "read"), ("mia", "write")] {
            #expect(try await g.createUser(n) == 201)
            let (code, _) = try await g.api("PUT", "repos/dom/a/collaborators/\(n)", #"{"permission":"\#(right)"}"#)
            #expect(code == 204)
        }
        let eva = try await device("eva"), pull = try giteaDecoder().decode(Made.self, from: try await perform("GET", "/issues/1")).id
        for name in ["dom", "mia"] {
            let d = try await device(name), s = d.session, page = d.window
            /// What Gitea says to the same change without the app.
            func say(_ what: String, _ who: Device, _ method: String, _ path: String, _ content: String? = nil) async throws {
                let (code, answer) = try await g.api(method, "repos/dom/a\(path)", content, token: try #require(who.login?.tokens?.access))
                print("PROBE \(name): \(what): \(code) \(String(decoding: answer.prefix(200), as: UTF8.self))")
            }
            var made: [Int] = []
            for n in ["one", "two", "three"] { made.append(try await make("/issues", #"{"title":"\#(n)"}"#)) }
            let board = try await make("/projects", #"{"title":"\#(name)"}"#)
            let left = try await make("/projects/\(board)/columns", #"{"title":"Left"}"#), right = try await make("/projects/\(board)/columns", #"{"title":"Right"}"#)
            for card in made + [pull] { try await perform("POST", "/projects/\(board)/columns/\(left)/issues/\(card)") }
            let there = try #require(try await s.boards(s.repo("dom/a")).first { $0.id == board }), columns = try await s.columns(there)
            let a = try #require(columns.first { $0.id == left }), b = try #require(columns.first { $0.id == right })
            let cards = try await s.cards(a).cards
            func card(_ id: Int) throws -> Card { try #require(cards.first { $0.id == id }) }
            func move(_ id: Int, _ from: BoardColumn, _ to: BoardColumn, _ place: CardPlace, _ who: Device? = nil) async throws -> [Int: [Int]] {
                try await (who?.session ?? s).move(card(id), from: from, to: to, place, pages: [left: 1, right: 1], page: who?.window ?? page).mapValues { $0.cards.map(\.id) }
            }
            let (one, two, three) = (made[0], made[1], made[2])

            // To the top twice within a second, to the bottom, and in its own column. Pull requests as well.
            #expect(try await move(one, a, b, .top)[right] == [one])
            #expect(await page.names.count == 2)
            #expect(try await move(two, a, b, .top)[right] == [two, one])
            let both = try await move(three, a, b, .bottom)
            #expect(both == [left: [pull], right: [two, one, three]])
            #expect(try await move(pull, a, b, .top) == [left: [], right: [pull, two, one, three]])
            #expect(try await move(pull, b, b, .bottom) == [right: [two, one, three, pull]])
            #expect(try await move(three, b, b, .top) == [right: [three, two, one, pull]])
            // Dragging in the browser numbers the whole column anew. Then the app again.
            for (i, c) in [one, two, three, pull].enumerated() { try await perform("POST", "/projects/\(board)/issues/\(c)/move", #"{"column_id":\#(right),"sorting":\#(i)}"#) }
            #expect(try await move(two, b, b, .top) == [right: [two, one, three, pull]])
            #expect(try await move(one, b, b, .bottom) == [right: [two, three, pull, one]])
            #expect(try await move(one, b, a, .bottom) == [left: [one], right: [two, three, pull]])

            // Labels that exclude each other.
            var ids: [Int] = []
            for l in ["prio/high", "prio/low", "bug"] { ids.append(try await make("/labels", ##"{"name":"\##(l)","color":"#ee0701","exclusive":\##(l != "bug")}"##)) }
            let all: [CardLabel] = try await s.labels("dom/a"), (high, low, bug) = (ids[0], ids[1], ids[2]), c = try card(one)
            func label(_ id: Int) throws -> CardLabel { try #require(all.first { $0.id == id }) }
            #expect(try await s.add(label(bug), to: c, of: "dom/a", page: page).labels.map(\.id) == [bug])
            #expect(try await Set(s.add(label(high), to: c, of: "dom/a", page: page).labels.map(\.id)) == [bug, high])
            #expect(try await Set(s.add(label(low), to: c, of: "dom/a", page: page).labels.map(\.id)) == [bug, low])
            // Already there, and already gone.
            #expect(try await Set(s.add(label(low), to: c, of: "dom/a", page: page).labels.map(\.id)) == [bug, low])
            for _ in 1...2 { #expect(try await s.remove(label(low), from: c, of: "dom/a", page: page).labels.map(\.id) == [bug]) }
            await #expect(throws: EditError.noLabelsOnPulls) { try await s.add(label(bug), to: card(pull), of: "dom/a", page: page) }
            // Whoever may only read. The answer is not the one for a missing scope, so nothing asks again.
            await #expect(throws: EditError.notAllowed) { try await move(one, a, b, .top, eva) }
            await #expect(throws: EditError.notAllowed) { try await eva.session.add(label(high), to: c, of: "dom/a", page: eva.window) }
            await #expect(throws: EditError.notAllowed) { try await eva.session.remove(label(bug), from: c, of: "dom/a", page: eva.window) }
            try await say("moving without the right to write", eva, "POST", "/projects/\(board)/issues/\(one)/move", #"{"column_id":\#(right)}"#)

            for l in ids { try await perform("DELETE", "/labels/\(l)") }
            try await say("a label that is gone", d, "POST", "/issues/\(c.number)/labels", #"{"labels":[\#(high)]}"#)
            await #expect(performing: { try await s.add(label(high), to: c, of: "dom/a", page: page) }, throws: { if case .labelGone(let now) = $0 as? EditError { now.labels.isEmpty } else { false } })
            #expect(try await s.remove(label(bug), from: c, of: "dom/a", page: page).labels.isEmpty)

            // A missing card, a missing column, a closed board and a missing one.
            try await perform("DELETE", "/projects/\(board)/columns/\(right)/issues/\(three)")
            try await say("a card that is gone", d, "POST", "/projects/\(board)/issues/\(three)/move", #"{"column_id":\#(right)}"#)
            await #expect(throws: EditError.boardChanged) { try await move(three, b, a, .top) }
            try await perform("PATCH", "/projects/\(board)", #"{"state":"closed"}"#)
            try await say("a closed board", d, "POST", "/projects/\(board)/issues/\(two)/move", #"{"column_id":\#(left)}"#)
            await #expect(throws: EditError.boardClosed) { try await move(two, b, a, .top) }
            try await perform("PATCH", "/projects/\(board)", #"{"state":"open"}"#)
            _ = try await g.api("PATCH", "repos/dom/a", #"{"archived":true}"#)
            await #expect(throws: EditError.archived) { try await move(two, b, a, .top) }
            await #expect(throws: EditError.archived) { try await s.add(label(high), to: c, of: "dom/a", page: page) }
            _ = try await g.api("PATCH", "repos/dom/a", #"{"archived":false}"#)
            try await perform("DELETE", "/projects/\(board)/columns/\(right)")
            try await say("a column that is gone", d, "POST", "/projects/\(board)/issues/\(one)/move", #"{"column_id":\#(right)}"#)
            await #expect(throws: EditError.boardChanged) { try await move(one, a, b, .top) }
            try await perform("DELETE", "/projects/\(board)")
            await #expect(throws: EditError.boardChanged) { try await move(one, a, a, .top) }
        }
    }

    /// Own entries without `CUSTOM_SCHEMES` and without `lgtm.json`: A normal user creates them with the redirect to the port, another one types their
    /// client IDs, reads and merges with them. Plus every answer by which the precheck recognizes an entry that was set up wrong.
    @Test(.timeLimit(.minutes(2))) func ownEntriesOverThePort() async throws {
        let g = try await ThrowawayGitea(program: giteaProgram!, prepared: false)
        defer { g.stop() }
        #expect(try await g.api("POST", "admin/users", #"{"username":"leo","email":"leo@example.invalid","password":"\#(g.password)","must_change_password":false}"#).0 == 201)
        let server = Server(base: g.base), scheme = "de.kallisto-app.lgtm://oauth/callback"
        // Gitea does not accept our scheme here.
        #expect(try await g.api("POST", "user/applications/oauth2", g.app("LGTM", scheme), asUser: "leo").0 == 400)
        let read = try await g.create("LGTM", OAuthApp.loopback, asUser: "leo"), merge = try await g.create("LGTM Merging", OAuthApp.loopback, asUser: "leo").clientID

        let keychain = Box(nil), s = Session(store: keychain, mergeStore: Vault(), pause: .milliseconds(200)), window = ConsentWindow { try await g.consent($0) }
        try await s.signIn(server, method: .own(reading: read.clientID, merging: merge), retry: { false }, page: window)
        let v = try #require(try await s.load().pulls.first)
        #expect(try await g.api("POST", "repos/dom/a/statuses/\(v.pr.head.sha)", #"{"context":"ci","state":"success"}"#).0 == 201)
        let ready = try await wait(on: nil) { try await s.refresh(v) }
        // The read token may not merge.
        let token = try #require(keychain.read()?.tokens?.access)
        #expect(try await g.api("POST", "repos/dom/a/pulls/1/merge", #"{"Do":"merge"}"#, token: token).0 == 403)
        try await patient { try await s.merge(ready, page: window) }
        #expect(try await s.load().pulls.isEmpty)
        #expect(await window.names == [.own(read.clientID), .own(merge)])

        func answer(_ id: String, _ redirect: String = OAuthApp.loopback) async throws -> SignIn.Entry { try await SignIn(server: server, clientID: id).ask(redirect) }
        #expect(try await answer(read.clientID) == .good)
        #expect(try await answer(read.clientID, scheme) == .redirectMissing)
        #expect(try await answer(UUID().uuidString.lowercased()) == .missing)
        #expect(try await answer(OAuthApp.giteaApp.clientID, OAuthApp.giteaApp.redirect) == .good)
        #expect(try await answer(OAuthApp.gitCredentialOAuth.clientID) == .good)
        for wrong in ["http://127.0.0.1/callback", "http://localhost"] {
            #expect(try await answer(g.create("wrong", wrong).clientID) == .redirectMissing, "\(wrong)")
        }
        #expect(try await answer(g.create("slash", "http://127.0.0.1/").clientID) == .good)

        // The built-in ones that nobody should type as their own. gitea-vscode was only added after 28.0.
        let old = try await g.version().compare("28.5", options: .numeric) == .orderedAscending
        for id in OAuthApp.builtIn where !(old && id.hasPrefix("75a9ec3e")) {
            #expect(try await answer(id, id == OAuthApp.giteaApp.clientID ? OAuthApp.giteaApp.redirect : OAuthApp.loopback) == .good, "\(id)")
        }

        // If the operator adds the file later, it counts from the next sign-in on.
        try g.place(#"{"client_id":"\#(read.clientID)","merge_client_id":"\#(merge)"}"#)
        #expect(keychain.read()?.mergeClientID == merge)
        try await s.signIn(server, method: .configured, retry: { false }, page: window)
        #expect(keychain.read()?.clientID == read.clientID && keychain.read()?.mergeClientID == nil)
        #expect(await window.names == [.own(read.clientID), .own(merge), .own(read.clientID)])

        // If someone later ticks "Confidential Client", refreshing ends. Only the precheck names the reason.
        #expect(try await g.api("PATCH", "user/applications/oauth2/\(read.id)", g.app("LGTM", OAuthApp.loopback, confidential: true), asUser: "leo").0 == 200)
        for r in [OAuthApp.loopback, scheme] { #expect(try await answer(read.clientID, r) == .confidential) }
        await #expect(throws: SignInError.signInAgain) { try await s.load() }
        await #expect(throws: SignInError.fileBroken) { try await s.signIn(server, method: .configured, retry: { false }, page: window) }
        #expect(await window.names.count == 3)
    }

    /// Merging with two applications, and everything that Gitea has to refuse on the way.
    @Test(.timeLimit(.minutes(2))) func merge() async throws {
        let g = try await ThrowawayGitea(program: giteaProgram!)
        defer { g.stop() }
        let server = Server(base: g.base)
        let read = try await g.create("LGTM").clientID, merge = try await g.create("LGTM Merging").clientID
        try g.place(#"{"client_id":"\#(read)","merge_client_id":"\#(merge)"}"#)

        let a = SignIn(server: server, clientID: read), v = a.begin()
        let (readTokens, account) = try await a.exchange(code: a.code(from: g.consent(v.url), attempt: v), attempt: v)
        let vault = Vault(), s = Session(store: Box(Login(server: server, clientID: read, tokens: readTokens, account: account)), mergeStore: vault, pause: .milliseconds(200))
        func pr(_ n: Int = 1) async throws -> Pull {
            guard let v = try await s.load().pulls.first(where: { $0.pr.number == n }) else { throw ThrowawayGitea.Failure(description: "PR \(n) missing") }
            return v
        }
        func approve(_ v: Pull) async throws { try await s.merge(v) { try await g.consent($0) } }

        // A required check is missing: The app does not even ask.
        let withoutCheck = try await pr()
        await #expect(throws: MergeError.notReady(.checkMissing("ci"))) { try await approve(withoutCheck) }
        #expect(vault.read == 0)
        // Even if the app were wrong, Gitea would not allow it. For that, a token that bypasses the app.
        let b = SignIn(server: server, clientID: merge, scopes: Merger.scopes), w = b.begin()
        let write = try await b.ready(b.exchange(code: b.code(from: g.consent(w.url), attempt: w), attempt: w).0) { _ in }
        func raw(_ sha: String, protected: Bool = false) -> Pull { withoutCheck.with(sha: sha, protected: protected) }
        let direct = Merger(base: g.base, token: write, configuration: .ephemeral)
        await #expect(performing: { try await direct.merge(raw(withoutCheck.pr.head.sha)) }, throws: { Self.refused($0) })

        // Green, but with the wrong commit.
        #expect(try await g.api("POST", "repos/dom/a/statuses/\(withoutCheck.pr.head.sha)", #"{"context":"ci","state":"success"}"#).0 == 201)
        await #expect(performing: { try await direct.merge(raw(String(repeating: "0", count: 40))) }, throws: { Self.refused($0) })
        // A protected file, and the rule allows nobody an override.
        #expect(try await g.api("PATCH", "repos/dom/a/branch_protections/main", #"{"protected_file_patterns":"x.txt","block_admin_merge_override":true}"#).0 == 200)
        let cause = Standing.noOverride, protected = try await wait(on: cause) { try await pr() }
        #expect(try await direct.merge(raw(withoutCheck.pr.head.sha)) == .onlyProtected)
        await #expect(throws: MergeError.notReady(cause)) { try await approve(protected) }
        await #expect(throws: MergeError.refused(ForeignText.Gitea.onlyProtected)) { try await direct.mergeOverriding(raw(withoutCheck.pr.head.sha, protected: true)) }
        #expect(try await g.api("PATCH", "repos/dom/a/branch_protections/main", #"{"protected_file_patterns":"","block_admin_merge_override":false}"#).0 == 200)

        // One more commit came after looking at it.
        let old = try await wait(on: nil) { try await pr() }
        #expect(old.obstacle == nil)
        #expect(try await g.api("POST", "repos/dom/a/contents/y.txt", #"{"content":"eQ==","message":"y","branch":"b"}"#).0 == 201)
        await #expect(throws: MergeError.pullChanged) { try await approve(old) }
        #expect(vault.read == 0)
        // Refreshing the open pull request sees it, too, including the missing required check.
        let rechecked = try await s.refresh(old)
        #expect(rechecked.pr.head.sha != old.pr.head.sha && rechecked.missingRequired == ["ci"])

        // Looked at, green, finger: merged, as a merge commit.
        let sha = try await pr().pr.head.sha
        #expect(try await g.api("POST", "repos/dom/a/statuses/\(sha)", #"{"context":"ci","state":"success"}"#).0 == 201)
        let good = try await wait(on: nil) { try await s.refresh(rechecked) }
        var inVain = try await patient { try await approve(good) }
        #expect(vault.read == inVain + 1)
        #expect(try await s.load().pulls.isEmpty)
        struct Commit: Decodable { struct Parent: Decodable { let sha: String }; let parents: [Parent] }
        let top = try giteaDecoder().decode(Commit.self, from: try await g.api("GET", "repos/dom/a/git/commits/main").1)
        #expect(top.parents.map(\.sha).last == sha && top.parents.count == 2)
        await #expect(throws: MergeError.notReady(.merged)) { try await approve(good) }

        // The second time there is no window anymore, but the finger. And the read token still cannot merge.
        #expect(try await g.api("POST", "repos/dom/a/contents/z.txt", #"{"content":"eg==","message":"z","branch":"main","new_branch":"c"}"#).0 == 201)
        #expect(try await g.api("POST", "repos/dom/a/pulls", #"{"title":"fix: z","head":"c","base":"main"}"#).0 == 201)
        let two = try await pr(2)
        #expect(try await g.api("POST", "repos/dom/a/statuses/\(two.pr.head.sha)", #"{"context":"ci","state":"success"}"#).0 == 201)
        #expect(try await g.api("POST", "repos/dom/a/pulls/2/merge", #"{"Do":"merge"}"#, token: readTokens.access).0 == 403)
        let finished = try await wait(on: nil) { try await pr(2) }
        inVain += try await patient { try await s.merge(finished) { _ in Issue.record("no window expected"); throw CancellationError() } }
        #expect(vault.read == inVain + 2)
    }

    /// The levels per repository depend on Gitea's filters and on it naming the right to merge.
    @Test(.timeLimit(.minutes(2))) func levelsPerRepo() async throws {
        let g = try await ThrowawayGitea(program: giteaProgram!)
        defer { g.stop() }
        func perform(_ httpMethodName: String, _ path: String, _ content: String? = nil, asUser: String? = nil) async throws {
            let (code, d) = try await g.api(httpMethodName, path, content, asUser: asUser)
            guard code / 100 == 2 else { throw ThrowawayGitea.Failure(description: "\(httpMethodName) \(path): \(code) \(String(decoding: d, as: UTF8.self))") }
        }
        // The public repository belongs to Eva. Leo has the app and may do nothing there, but is in the team that is asked to review.
        for n in ["eva", "leo"] {
            try await perform("POST", "admin/users", #"{"username":"\#(n)","email":"\#(n)@example.invalid","password":"\#(g.password)","must_change_password":false}"#)
        }
        try await perform("POST", "orgs", #"{"username":"company"}"#, asUser: "eva")
        try await perform("POST", "orgs/company/repos", #"{"name":"open","auto_init":true,"default_branch":"main"}"#, asUser: "eva")
        struct Team: Decodable { let id: Int }
        let (_, d) = try await g.api("POST", "orgs/company/teams", #"{"name":"reviewers","permission":"read","units":["repo.code","repo.pulls","repo.issues"],"includes_all_repositories":true}"#, asUser: "eva")
        try await perform("PUT", "teams/\(try giteaDecoder().decode(Team.self, from: d).id)/members/leo", asUser: "eva")
        let repo = "repos/company/open"
        for n in 1...6 {
            try await perform("POST", "\(repo)/contents/\(n).txt", #"{"content":"eA==","message":"x","branch":"main","new_branch":"b\#(n)"}"#, asUser: "eva")
            // Leo opens the first one. From version 29 on, only someone who may write to the branch can do that.
            if n == 1 { try await perform("PUT", "\(repo)/collaborators/leo", #"{"permission":"write"}"#, asUser: "eva") }
            try await perform("POST", "\(repo)/pulls", #"{"title":"t\#(n)","head":"b\#(n)","base":"main"}"#, asUser: n == 1 ? "leo" : "eva")
            if n == 1 { try await perform("DELETE", "\(repo)/collaborators/leo", asUser: "eva") }
        }
        try await perform("PATCH", "\(repo)/issues/2", #"{"assignees":["leo"]}"#, asUser: "eva")
        try await perform("POST", "\(repo)/pulls/3/requested_reviewers", #"{"reviewers":["leo"]}"#, asUser: "eva")
        try await perform("POST", "\(repo)/pulls/4/requested_reviewers", #"{"team_reviewers":["reviewers"]}"#, asUser: "eva")
        try await perform("POST", "\(repo)/pulls/5/requested_reviewers", #"{"reviewers":["leo"]}"#, asUser: "eva")
        try await perform("POST", "\(repo)/pulls/5/reviews", #"{"event":"COMMENT","body":"hm"}"#, asUser: "leo")

        let a = SignIn(server: Server(base: g.base), clientID: try await g.create("LGTM").clientID)
        func data(_ name: String) async throws -> Gitea {
            let v = a.begin()
            try await g.signIn(name)
            let (t, account) = try await a.exchange(code: a.code(from: g.consent(v.url), attempt: v), attempt: v)
            return Gitea(base: g.base, token: try await a.ready(t) { _ in }, account: try #require(account))
        }
        let leo = try await data("leo")
        var s = RepoLevels(server: "")
        func numbers(_ e: Overview) -> [Int] { e.pulls.map(\.pr.number).sorted() }
        // Default without the right to merge: only one's own. Leo does not see Dom's private repository at all.
        let m = Transcript()
        var e = try await leo.load(s, including: []) { await m.take($0) }
        // The search already names titles, and at the end nobody is waiting anymore.
        #expect(await m.state.rows?.map(\.shortTitle) == ["t5", "t4", "t3", "t2", "t1"])
        #expect(await m.state.loaded == 5)
        #expect(numbers(e) == [1, 2, 3, 4, 5] && e.leftOut.isEmpty && e.completeRepos.isEmpty && e.readOnlyRepos == ["company/open"] && e.notLoaded.isEmpty)
        e = try await leo.load(s, including: ["company/open#6"])
        #expect(numbers(e) == [1, 2, 3, 4, 5, 6] && e.onRequest == ["company/open#6"])
        // For a notification it is enough to know whether it is still open. Leo cannot see the other one.
        e = try await leo.load(s, including: [], asking: ["Company/Open#6", "dom/a#1"]) { _ in }
        #expect(numbers(e) == [1, 2, 3, 4, 5] && e.leftOut == ["company/open#6"] && e.closed == ["dom/a#1"] && e.notLoaded.isEmpty)
        s.set("company/open", .all)
        #expect(numbers(try await leo.load(s, including: [])) == [1, 2, 3, 4, 5, 6])
        s.set("company/open", .hidden)
        e = try await leo.load(s, including: [])
        #expect(e.pulls.isEmpty && e.leftOut.count == 5)
        // Also merged ones, here as if it were a day.
        for n in [5, 6] {
            var code = 0
            for _ in 0..<40 where code != 200 {
                code = try await g.api("POST", "\(repo)/pulls/\(n)/merge", #"{"Do":"merge"}"#, asUser: "eva").0
                if code != 200 { try await Task.sleep(for: .milliseconds(250)) }
            }
            #expect(code == 200)
        }
        s = RepoLevels(server: "")
        e = try await leo.load(s, including: [], asking: ["company/open#6"]) { _ in }
        #expect(numbers(e) == [1, 2, 3, 4] && e.leftOut.isEmpty && e.closed == ["company/open#6"])
        var r = MergeHistory()
        try await leo.loadMore(&r, s)
        #expect(r.list.map(\.number) == [5] && s.visible(r.list).count == 1)
        // Whoever may merge sees everything at first.
        e = try await data("eva").load(s, including: [])
        #expect(numbers(e) == [1, 2, 3, 4] && e.readOnlyRepos.isEmpty && e.leftOut.isEmpty)
    }

    /// Protected files: The override only merges what is finished otherwise. The order of Gitea's refusals carries that.
    @Test(.timeLimit(.minutes(2))) func despiteProtectedFiles() async throws {
        let g = try await ThrowawayGitea(program: giteaProgram!)
        defer { g.stop() }
        let server = Server(base: g.base)
        let read = try await g.create("LGTM").clientID, merge = try await g.create("LGTM Merging").clientID
        try g.place(#"{"client_id":"\#(read)","merge_client_id":"\#(merge)"}"#)
        let a = SignIn(server: server, clientID: read), v = a.begin()
        let (readTokens, account) = try await a.exchange(code: a.code(from: g.consent(v.url), attempt: v), attempt: v)
        let vault = Vault(), s = Session(store: Box(Login(server: server, clientID: read, tokens: readTokens, account: account)), mergeStore: vault, pause: .milliseconds(200))
        let b = SignIn(server: server, clientID: merge, scopes: Merger.scopes), w = b.begin()
        let write = try await b.ready(b.exchange(code: b.code(from: g.consent(w.url), attempt: w), attempt: w).0) { _ in }
        let direct = Merger(base: g.base, token: write, configuration: .ephemeral)

        func rule(_ fields: String) async throws { #expect(try await g.api("PATCH", "repos/dom/a/branch_protections/main", fields).0 == 200) }
        func check(_ v: Pull, _ name: String, _ state: String) async throws {
            #expect(try await g.api("POST", "repos/dom/a/statuses/\(v.pr.head.sha)", #"{"context":"\#(name)","state":"\#(state)"}"#).0 == 201)
        }
        func pr(_ n: Int = 1) async throws -> Pull {
            guard let v = try await s.load().pulls.first(where: { $0.pr.number == n }) else { throw ThrowawayGitea.Failure(description: "PR \(n) missing") }
            return v
        }
        func approve(_ v: Pull) async throws { try await s.merge(v, overriding: true) { try await g.consent($0) } }
        /// What Gitea itself says to the normal merge, bypassing the checks of the app.
        func refusal(_ v: Pull) async throws -> String {
            for _ in 0..<40 {
                do { return try await direct.merge(v.with(sha: v.pr.head.sha)) == .onlyProtected ? ForeignText.Gitea.onlyProtected : "merged" }
                catch MergeError.refused("Please try again later") { try await Task.sleep(for: .milliseconds(250)) }
                catch MergeError.refused(let cause) { return cause }
            }
            return "Gitea does not finish"
        }

        try await rule(#"{"protected_file_patterns":"{x,secret}.txt","block_admin_merge_override":false}"#)
        let without = try await wait(on: .checkMissing("ci")) { try await pr() }
        #expect(without.changesProtected)
        #expect(try await refusal(without) == "Not all required status checks successful")
        try await check(without, "ci", "failure")
        #expect(try await refusal(without) == "Not all required status checks successful")
        let red = try await wait(on: .checkFailed("ci")) { try await pr() }
        await #expect(throws: MergeError.notReady(.checkFailed("ci"))) { try await approve(red) }
        try await check(without, "ci", "success")

        // Gitea names everything the rule demands before the protected files.
        try await rule(#"{"required_approvals":1}"#)
        #expect(try await refusal(without) == "Does not have enough approvals")
        let withoutApproval = try await wait(on: .approvalsMissing(1)) { try await pr() }
        await #expect(throws: MergeError.notReady(.approvalsMissing(1))) { try await approve(withoutApproval) }
        try await rule(#"{"required_approvals":0}"#)
        let ready = try await wait(on: nil) { try await pr() }
        // It does not name a red check that is not required. Only the app sees that one.
        try await check(without, "meanwhile", "failure")
        #expect(try await refusal(without) == ForeignText.Gitea.onlyProtected)
        await #expect(throws: MergeError.notReady(.checkFailed("meanwhile"))) { try await approve(ready) }
        #expect(try await pr().pr.merged != true)
        try await check(without, "meanwhile", "success")

        // Finished otherwise: one finger, and exactly this commit is merged.
        let good = try await wait(on: nil) { try await pr() }, previously = vault.read
        #expect(good.route == .withOverride)
        await #expect(throws: MergeError.protectedFiles) { try await s.merge(good) { try await g.consent($0) } }
        let inVain = try await patient { try await approve(good) }
        #expect(vault.read == previously + inVain + 1)
        #expect(try await s.load().pulls.isEmpty)

        // The new name is free, the old one is protected.
        func files(_ json: String) async throws { #expect(try await g.api("POST", "repos/dom/a/contents", json).0 == 201) }
        #expect(try await g.api("DELETE", "repos/dom/a/branch_protections/main").0 == 204)
        try await files(#"{"branch":"main","message":"secret","files":[{"operation":"create","path":"secret.txt","content":"Z2VoZWltCg=="}]}"#)
        #expect(try await g.api("POST", "repos/dom/a/branch_protections", #"{"rule_name":"main","protected_file_patterns":"secret.txt"}"#).0 == 201)
        try await files(#"{"branch":"main","new_branch":"mv","message":"mv","files":[{"operation":"create","path":"free.txt","content":"Z2VoZWltCg=="},{"operation":"delete","path":"secret.txt","sha":"96e0abdea0d61e6635d75fc950f05a2a38aa88ab"}]}"#)
        #expect(try await g.api("POST", "repos/dom/a/pulls", #"{"title":"mv","head":"mv","base":"main"}"#).0 == 201)
        let at = try await wait(on: nil) { try #require(try await s.load().pulls.first) }
        #expect(at.protectedFiles.map(\.filename) == ["free.txt"] && at.route == .withOverride)
        #expect(try await at.protectedChanges(in: s.changes(at))?.map(\.previously) == ["secret.txt"])
        // Before 28.4 Gitea only knew the new name of a renamed file and therefore merges without a refusal. The app asks there, too.
        if try await g.version().compare("28.4", options: .numeric) == .orderedAscending {
            #expect(try await refusal(at) == "merged")
        } else {
            #expect(try await refusal(at) == ForeignText.Gitea.onlyProtected)
            try await patient { try await approve(at) }
        }
        #expect(try await s.load().pulls.isEmpty)
    }

    /// Mia may write to Dom's repository, but does not administer it. Leo reviews. What the app says about it has to match what Gitea does.
    @Test(.timeLimit(.minutes(2))) func withoutAdminRightsOnTheRepo() async throws {
        let g = try await ThrowawayGitea(program: giteaProgram!)
        defer { g.stop() }
        func perform(_ httpMethodName: String, _ path: String, _ content: String? = nil, asUser: String? = nil) async throws {
            let (code, d) = try await g.api(httpMethodName, path, content, asUser: asUser)
            guard code / 100 == 2 else { throw ThrowawayGitea.Failure(description: "\(httpMethodName) \(path): \(code) \(String(decoding: d, as: UTF8.self))") }
        }
        func rule(_ fields: String) async throws { try await perform("PATCH", "repos/dom/a/branch_protections/main", fields) }
        for n in ["mia", "leo"] {
            try await perform("POST", "admin/users", #"{"username":"\#(n)","email":"\#(n)@example.invalid","password":"\#(g.password)","must_change_password":false}"#)
            try await perform("PUT", "repos/dom/a/collaborators/\(n)", #"{"permission":"write"}"#)
        }
        let server = Server(base: g.base), read = try await g.create("LGTM").clientID, merge = try await g.create("LGTM Merging").clientID
        try g.place(#"{"client_id":"\#(read)","merge_client_id":"\#(merge)"}"#)
        func session(_ name: String) async throws -> Session {
            try await g.signIn(name)
            let a = SignIn(server: server, clientID: read), v = a.begin()
            let (t, account) = try await a.exchange(code: a.code(from: g.consent(v.url), attempt: v), attempt: v)
            return Session(store: Box(Login(server: server, clientID: read, tokens: t, account: account)), mergeStore: Vault(), pause: .milliseconds(200))
        }
        let dom = try await session("dom"), mia = try await session("mia")
        #expect(try await g.api("GET", "repos/dom/a/branch_protections", asUser: "mia").0 == 403)
        func pr(_ s: Session, _ n: Int = 1) async throws -> Pull {
            guard let v = try await s.load().pulls.first(where: { $0.pr.number == n }) else { throw ThrowawayGitea.Failure(description: "PR \(n) missing") }
            return v
        }
        /// Both see the same, except for the protected files.
        func both(_ cause: Standing?, _ n: Int = 1) async throws {
            for (s, unknown) in [(dom, false), (mia, true)] {
                let v = try await wait(on: cause) { try await pr(s, n) }
                #expect(v.obstacle == cause && v.filesUnknown == unknown)
            }
        }
        func approve(_ v: Pull) async throws { try await mia.merge(v) { try await g.consent($0) } }

        try await rule(#"{"required_approvals":1,"block_on_rejected_reviews":true,"protected_file_patterns":"secret.txt","block_admin_merge_override":false}"#)
        try await both(.checkMissing("ci"))
        try await perform("POST", "repos/dom/a/statuses/\(pr(mia).pr.head.sha)", #"{"context":"ci","state":"success"}"#)
        try await both(.approvalsMissing(1))
        try await perform("POST", "repos/dom/a/pulls/1/reviews", #"{"event":"COMMENT","body":"hm"}"#, asUser: "leo")
        try await both(.approvalsMissing(1))
        try await perform("POST", "repos/dom/a/pulls/1/reviews", #"{"event":"REQUEST_CHANGES","body":"no"}"#, asUser: "leo")
        try await both(.changesRequested)
        // Leo had second thoughts. The first opinion does not count anymore then.
        try await perform("POST", "repos/dom/a/pulls/1/reviews", #"{"event":"APPROVED","body":"good"}"#, asUser: "leo")
        try await both(nil)

        // Only Leo is on the list, and that goes for Dom, too.
        try await rule(#"{"enable_merge_whitelist":true,"merge_whitelist_usernames":["leo"]}"#)
        try await both(.notAllowedToMerge)
        #expect(try await g.api("POST", "repos/dom/a/pulls/1/merge", #"{"Do":"merge"}"#, asUser: "mia").0 == 405)
        try await rule(#"{"merge_whitelist_usernames":["leo","mia"]}"#)
        let ready = try await wait(on: nil) { try await pr(mia) }
        #expect(ready.standing == .green(.filesUnknown))
        try await patient { try await approve(ready) }
        #expect(try await mia.load().pulls.isEmpty)

        // Mia does not see a protected file coming. Gitea refuses, and that is that.
        try await rule(#"{"required_approvals":0,"enable_merge_whitelist":false}"#)
        try await perform("POST", "repos/dom/a/contents/secret.txt", #"{"content":"eA==","message":"g","branch":"main","new_branch":"g"}"#, asUser: "leo")
        try await perform("POST", "repos/dom/a/pulls", #"{"title":"fix: g","head":"g","base":"main"}"#, asUser: "leo")
        try await perform("POST", "repos/dom/a/statuses/\(pr(mia, 2).pr.head.sha)", #"{"context":"ci","state":"success"}"#)
        let confidential = try await wait(on: nil) { try await pr(mia, 2) }
        #expect(confidential.route == .normal && !confidential.changesProtected)
        #expect(try await wait(on: nil) { try await pr(dom, 2) }.route == .withOverride)
        await #expect(throws: MergeError.refused(ForeignText.Gitea.onlyProtected)) { try await patient { try await approve(confidential) } }
        #expect(try await pr(mia, 2).pr.merged != true)

        // Without write access, but with read access: no button, and the app says why.
        try await perform("PUT", "repos/dom/a/collaborators/mia", #"{"permission":"read"}"#)
        let only = try await mia.load(RepoLevels(server: ""), including: ["dom/a#2"]) { _ in }
        #expect(only.pulls.first?.obstacle == .notAllowedToMerge)
    }

    /// If nothing has happened on a pull request for a long time, Gitea only checks it after another merge once someone fetches it. Here every one counts as old.
    @Test(.timeLimit(.minutes(2))) func oldPullAfterAnotherMerge() async throws {
        let g = try await ThrowawayGitea(program: giteaProgram!, checksLate: true)
        defer { g.stop() }
        #expect(try await g.api("DELETE", "repos/dom/a/branch_protections/main").0 == 204)
        #expect(try await g.api("POST", "repos/dom/a/contents/y.txt", #"{"content":"eQ==","message":"y","branch":"main","new_branch":"c"}"#).0 == 201)
        #expect(try await g.api("POST", "repos/dom/a/pulls", #"{"title":"fix: y","head":"c","base":"main"}"#).0 == 201)
        let a = SignIn(server: Server(base: g.base), clientID: try await g.create("LGTM").clientID), v = a.begin()
        let (t, account) = try await a.exchange(code: a.code(from: g.consent(v.url), attempt: v), attempt: v)
        let data = Gitea(base: g.base, token: try await a.ready(t) { _ in }, account: try #require(account))
        func list() async throws -> Bool? {
            let (_, d) = try await g.api("GET", "repos/dom/a/pulls")
            let prs = try giteaDecoder().decode([PullRequest].self, from: d)
            return prs.first { $0.number == 1 }?.mergeable
        }
        _ = try await wait(on: nil) { try #require(try await data.load().pulls.first { $0.pr.number == 1 }) }
        #expect(try await list() == true)

        try await patient {
            let (code, d) = try await g.api("POST", "repos/dom/a/pulls/2/merge", #"{"Do":"merge"}"#)
            struct Refusal: Decodable { let message: String }
            guard code == 200 else { throw MergeError.refused(try JSONDecoder().decode(Refusal.self, from: d).message) }
        }
        for _ in 0..<40 where try await list() != false { try await Task.sleep(for: .milliseconds(100)) }
        // Nothing changes about that on its own.
        try await Task.sleep(for: .seconds(3))
        #expect(try await list() == false)
        #expect(try await data.load().pulls.map(\.obstacle) == [nil])
        #expect(try await list() == true)
    }

    /// A red and a running check from real Gitea Actions. The runner executes the steps without Docker.
    @Test(.enabled(if: runner != nil), .timeLimit(.minutes(2))) func checksFromTheInside() async throws {
        let g = try await ThrowawayGitea(program: giteaProgram!, runner: runner)
        defer { g.stop() }
        func expiry(_ name: String, _ allSteps: String) -> String {
            let t = "name: \(name)\non: pull_request\njobs:\n  job:\n    runs-on: host\n    steps:\n\(allSteps)"
            return #"{"operation":"create","path":".gitea/workflows/\#(name).yml","content":"\#(Data(t.utf8).base64EncodedString())"}"#
        }
        let red = expiry("a-red", """
              - name: May fail
                continue-on-error: true
                run: exit 7
              - name: Pause
                run: sleep 4
              - name: Really red
                run: echo important; exit 8
              - name: Afterwards
                run: echo x
        """), long = expiry("b-long", """
              - name: Short
                run: echo short
              - name: Long
                run: sleep 30
        """)
        #expect(try await g.api("POST", "repos/dom/a/contents", #"{"branch":"main","new_branch":"ci","message":"ci","files":[\#(red),\#(long)]}"#).0 == 201)
        #expect(try await g.api("POST", "repos/dom/a/pulls", #"{"title":"ci","head":"ci","base":"main"}"#).0 == 201)

        let a = SignIn(server: Server(base: g.base), clientID: try await g.create("LGTM").clientID), v = a.begin()
        let (t, account) = try await a.exchange(code: a.code(from: g.consent(v.url), attempt: v), attempt: v)
        let token = try await a.ready(t) { _ in }
        let data = Gitea(base: g.base, token: token, account: try #require(account))
        var pr = try #require(try await data.load().pulls.first { $0.pr.title == "ci" })
        // The runner takes one after the other, the red one comes first.
        func card(_ name: String) -> CheckCard? { pr.cards.first { $0.check.name.hasPrefix(name) } }
        for _ in 0..<200 where !(card("a-red")?.check.state == .red && card("b-long")?.check.isRunning == true) {
            try await Task.sleep(for: .milliseconds(250))
            pr = try await data.refresh(pr)
        }

        let redOne = try #require(card("a-red")?.link), job = try await data.job(pr, redOne)
        #expect(job.standing == .redAt("Really red") && job.needsLog)
        #expect(job.allSteps.map(\.state) == [.green, .green, .red, .skipped])
        let excerpt = try await data.excerpt(pr, redOne, job)
        #expect(excerpt.kind == .error && !excerpt.isTruncated)
        #expect(excerpt.short.suffix(2).map(\.text) == ["important", "Process completed with exit code 8."])

        let ongoing = try #require(card("b-long")?.link)
        var j = try await data.job(pr, ongoing)
        for _ in 0..<40 where j.standing != .step(2, of: 2, "Long") { try await Task.sleep(for: .milliseconds(250)); j = try await data.job(pr, ongoing) }
        #expect(j.standing == .step(2, of: 2, "Long") && !j.finished)

        // The read token may not start it again.
        #expect(try await g.api("POST", "repos/dom/a/actions/runs/\(redOne.run)/rerun", token: token).0 == 403)
    }

    private static func refused(_ e: any Error) -> Bool {
        print("Gitea:", e.localizedDescription)
        if case MergeError.refused? = e as? MergeError { return true }
        return false
    }
    /// After a new commit Gitea briefly still calls the pull request mergeable, but is already checking it: Then it puts the user off, or calls it a
    /// conflict for that long. Returns how often the finger was used in vain.
    @discardableResult private func patient(_ merging: () async throws -> Void) async throws -> Int {
        var round = 0, inVain = 0
        while true {
            do { try await merging(); return inVain }
            catch MergeError.refused("Please try again later") where round < 40 { inVain += 1 }
            catch MergeError.notReady(.conflict) where round < 40 {}
            round += 1
            try await Task.sleep(for: .milliseconds(250))
        }
    }
    /// After a push or a new protection rule Gitea briefly checks whether the pull request can be merged.
    private func wait(on obstacle: Standing?, _ v: () async throws -> Pull) async throws -> Pull {
        for _ in 0..<40 {
            let w = try await v()
            if w.obstacle == obstacle { return w }
            try await Task.sleep(for: .milliseconds(250))
        }
        return try await v()
    }
}

/// What Gitea answers after creating something.
private struct Made: Decodable { let id: Int }

private final class Box: LoginStore {
    let content: Mutex<Login?>
    init(_ z: Login?) { content = Mutex(z) }
    func read() -> Login? { content.withLock { $0 } }
    func write(_ z: Login?) { content.withLock { $0 = z } }
}

private extension Pull {
    /// As if everything were green: This way only Gitea checks.
    func with(sha: String, protected: Bool = false) -> Pull {
        let j = #"{"number":\#(pr.number),"title":"x","html_url":"https://x.test","created_at":"2026-12-20T10:00:00Z","updated_at":"2026-12-20T10:00:00Z","user":{"login":"a"},"head":{"sha":"\#(sha)","ref":"b"},"base":{"ref":"main"}}"#
        return Pull(repo: repo, pr: try! giteaDecoder().decode(PullRequest.self, from: Data(j.utf8)), checks: [],
                       files: protected ? [ChangedFile(filename: "x", status: "changed", additions: 1, deletions: 0)] : nil,
                       protection: protected ? .init(protectedFilePatterns: "x", blockAdminMergeOverride: false) : .unprotected)
    }
}

/// The finger is always on the sensor already.
private final class Vault: MergeCredentialStore {
    private let content = Mutex<(Login.ID, MergeCredential)?>(nil), count = Mutex(0)
    var read: Int { count.withLock { $0 } }
    func exists(for id: Login.ID) -> Bool { content.withLock { $0?.0 == id } }
    func read(for id: Login.ID, purpose: MergePurpose) async -> MergeCredential? {
        count.withLock { $0 += 1 }
        return content.withLock { $0?.0 == id ? $0?.1 : nil }
    }
    func write(_ z: MergeCredential, for id: Login.ID) { content.withLock { $0 = (id, z) } }
    func delete() { content.withLock { $0 = nil } }
}

/// One more iPhone.
private struct Device {
    private let keychain = Box(nil)
    let session: Session, window: ConsentWindow
    var login: Login? { keychain.read() }
    init(_ consent: @escaping @Sendable (URL) async throws -> URL) {
        session = Session(store: keychain, mergeStore: Vault(), pause: .milliseconds(200))
        window = ConsentWindow(consent)
    }
}

/// The consent window including the way over the port. Remembers which pages of Gitea opened.
private actor ConsentWindow: ConsentPage {
    private(set) var names: [OAuthApp] = []
    private let consent: @Sendable (URL) async throws -> URL
    init(_ consent: @escaping @Sendable (URL) async throws -> URL) { self.consent = consent }

    func show(_ a: OAuthApp, overPort: Bool, _ begin: @Sendable (UInt16?) -> SignIn.Attempt) async throws -> (SignIn.Attempt, URL) {
        names.append(a)
        let v = begin(overPort ? 50123 : nil), url = try await consent(v.url)
        guard overPort else { return (v, url) }
        // The browser asks at the port, and the app redirects it to itself.
        #expect(url.absoluteString.hasPrefix("http://127.0.0.1:50123/?") || url.absoluteString.hasPrefix("http://127.0.0.1:50123?"))
        let request = "GET /?\(url.query(percentEncoded: true) ?? "") HTTP/1.1\r\n\r\n"
        let answer = String(decoding: v.answer(to: Data(request.utf8))?.data ?? Data(), as: UTF8.self)
        let target = answer.components(separatedBy: "\r\n").first { $0.hasPrefix("Location: ") }?.dropFirst("Location: ".count)
        return (v, try #require(target.flatMap { URL(string: String($0)) }))
    }
}

private actor Key {
    private(set) var content: Tokens?
    func put(_ t: Tokens) { content = t }
}

/// Starts Gitea in a folder of its own, with one user, one repository and one pull request.
struct ThrowawayGitea {
    struct Failure: Error, CustomStringConvertible { let description: String }
    let base: URL
    private let folder: URL, process: Process
    let password = UUID().uuidString
    private var helper: Process?
    private let browser: URLSession

    /// With `runner` Gitea Actions run as well, their steps directly on this machine. Not `prepared`: without the scheme of LGTM, and tokens expire after
    /// 10 seconds. `refreshOnce`: takes each refresh token only once. `checksLate`: Every pull request counts at once as one on which nothing has happened for a long time.
    init(program: String, runner: String? = nil, prepared: Bool = true, refreshOnce: Bool = false, checksLate: Bool = false) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "lgtm-probe-\(UUID().uuidString)")
        self.folder = folder
        let port = Int.random(in: 20000..<40000)
        base = URL(string: "http://127.0.0.1:\(port)")!
        // A browser session: remembers cookies and stops at every redirect.
        browser = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let ini = folder.appending(path: "app.ini")
        try """
        RUN_MODE = prod
        WORK_PATH = \(folder.path)
        [server]
        HTTP_ADDR = 127.0.0.1
        HTTP_PORT = \(port)
        ROOT_URL = \(base.absoluteString)/
        DISABLE_SSH = true
        OFFLINE_MODE = true
        [database]
        DB_TYPE = sqlite3
        PATH = \(folder.path)/gitea.db
        [security]
        INSTALL_LOCK = true
        [service]
        REQUIRE_SIGNIN_VIEW = true
        [oauth2]
        \(prepared ? "CUSTOM_SCHEMES = \(SignIn.scheme)" : "ACCESS_TOKEN_EXPIRATION_TIME = 10")
        INVALIDATE_REFRESH_TOKENS = \(refreshOnce)
        [actions]
        ENABLED = \(runner != nil)
        \(checksLate ? "[repository.pull-request]\nDELAY_CHECK_FOR_INACTIVE_DAYS = 0" : "")
        """.write(to: ini, atomically: true, encoding: .utf8)
        func start(_ givenArguments: [String], with others: String? = nil, output: Pipe? = nil) throws -> Process {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: others ?? program)
            p.arguments = givenArguments + (others == nil ? ["--config", ini.path] : [])
            p.currentDirectoryURL = folder
            p.environment = ProcessInfo.processInfo.environment.merging(["GITEA_WORK_DIR": folder.path, "HOME": folder.path]) { $1 }
            p.standardOutput = output ?? FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            try p.run()
            return p
        }
        process = try start(["web"])
        do {
            var present = false
            for _ in 0..<120 where !present {
                try await Task.sleep(for: .milliseconds(250))
                present = (try? await raw(URLRequest(url: base.appending(path: "api/healthz"))).0.statusCode) == 200
            }
            guard present else { throw Failure(description: "Gitea does not start") }
            let user = try start(["admin", "user", "create", "--username", "dom", "--password", password,
                                    "--email", "dom@example.invalid", "--admin", "--must-change-password=false"])
            user.waitUntilExit()
            guard user.terminationStatus == 0 else { throw Failure(description: "User not created") }

            for (path, content) in [
                ("user/repos", #"{"name":"a","auto_init":true,"private":true,"default_branch":"main"}"#),
                ("repos/dom/a/branch_protections", #"{"rule_name":"main","enable_status_check":true,"status_check_contexts":["ci"]}"#),
                ("repos/dom/a/contents/x.txt", #"{"content":"eA==","message":"x","branch":"main","new_branch":"b"}"#),
                ("repos/dom/a/pulls", #"{"title":"feat: x","head":"b","base":"main"}"#),
            ] {
                let code = try await api("POST", path, content).0
                guard code == 201 else { throw Failure(description: "\(path): \(code)") }
            }
            if let runner {
                let output = Pipe(), pretended = try start(["actions", "generate-runner-token"], output: output)
                let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                pretended.waitUntilExit()
                let new = try start(["register", "--no-interactive", "--instance", base.absoluteString, "--name", "probe", "--labels", "host:host",
                                     "--token", text.split(whereSeparator: \.isWhitespace).last.map(String.init) ?? ""], with: runner)
                new.waitUntilExit()
                guard new.terminationStatus == 0 else { throw Failure(description: "Runner not registered") }
                helper = try start(["daemon"], with: runner)
            }
            try await signIn("dom")
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        helper?.terminate(); helper?.waitUntilExit()
        process.terminate(); process.waitUntilExit()
        try? FileManager.default.removeItem(at: folder)
    }

    /// `/.well-known/lgtm.json`, the way the operator adds it.
    func place(_ content: String) throws {
        let d = folder.appending(path: "custom/public/.well-known")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        try content.write(to: d.appending(path: "lgtm.json"), atomically: true, encoding: .utf8)
    }

    private func raw(_ a: URLRequest) async throws -> (HTTPURLResponse, Data) {
        let (d, h) = try await browser.data(for: a)
        return (h as! HTTPURLResponse, d)
    }

    /// In the browser. Whoever was signed in before is no longer signed in afterwards.
    func signIn(_ name: String) async throws {
        browser.configuration.httpCookieStorage?.removeCookies(since: .distantPast)
        let (h, _) = try await form("user/login", ["user_name": name, "password": password])
        guard h.statusCode == 303 else { throw Failure(description: "Signing in in the browser: \(h.statusCode)") }
    }

    /// Without a token, with the password of the user, so with everything they may do. Dom is an admin.
    func api(_ httpMethodName: String, _ path: String, _ content: String? = nil, token: String? = nil, asUser: String? = nil) async throws -> (Int, Data) {
        var a = URLRequest(url: base.appending(path: "api/v1/\(path)"))
        a.httpMethod = httpMethodName
        a.httpShouldHandleCookies = false
        a.httpBody = content.map { Data($0.utf8) }
        a.setValue("application/json", forHTTPHeaderField: "Content-Type")
        a.setValue(token.map { "token \($0)" } ?? "Basic " + Data("\(asUser ?? "dom"):\(password)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        let (h, d) = try await raw(a)
        return (h.statusCode, d)
    }

    /// With the same password as `dom`.
    func createUser(_ name: String) async throws -> Int {
        try await api("POST", "admin/users", #"{"username":"\#(name)","email":"\#(name)@example.invalid","password":"\#(password)","must_change_password":false}"#).0
    }

    func version() async throws -> String {
        struct Answer: Decodable { let version: String }
        return try giteaDecoder().decode(Answer.self, from: try await api("GET", "version").1).version
    }
    /// Settings > Applications > Revoke, as in the browser.
    func revoke(_ name: String) async throws {
        let (_, d) = try await raw(URLRequest(url: base.appending(path: "user/settings/applications")))
        let page = String(decoding: d, as: UTF8.self)
        guard let ab = page.range(of: #"<div class="item-title">\#(name)</div>"#)?.upperBound,
              let m = page[ab...].firstMatch(of: /data-url="\/(user\/settings\/applications\/oauth2\/\d+\/revoke\/\d+)"/)
        else { throw Failure(description: "\(name) is not among the applications") }
        let (h, _) = try await form(String(m.1), [:])
        guard h.statusCode < 400 else { throw Failure(description: "Revoking: \(h.statusCode)") }
    }

    func app(_ name: String, _ redirect: String, confidential: Bool = false) -> String {
        #"{"name":"\#(name)","confidential_client":\#(confidential),"redirect_uris":["\#(redirect)"]}"#
    }
    func create(_ name: String, _ redirect: String = "de.kallisto-app.lgtm://oauth/callback", asUser: String? = nil) async throws -> (id: Int, clientID: String) {
        struct Answer: Decodable { let id: Int; let clientId: String }
        let (code, d) = try await api("POST", "user/applications/oauth2", app(name, redirect), asUser: asUser)
        guard code == 201 else { throw Failure(description: "Application: \(code)") }
        let a = try giteaDecoder().decode(Answer.self, from: d)
        return (a.id, a.clientId)
    }

    private func form(_ path: String, _ fields: [String: String]) async throws -> (HTTPURLResponse, Data) {
        var a = URLRequest(url: base.appending(path: path)), k = URLComponents()
        a.httpMethod = "POST"
        a.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        k.queryItems = fields.map { URLQueryItem(name: $0, value: $1) }
        a.httpBody = Data(k.percentEncodedQuery!.replacingOccurrences(of: "+", with: "%2B").utf8)
        return try await raw(a)
    }

    /// Opens the consent page, taps "Authorize" and returns the address with which Gitea jumps back into the app.
    func consent(_ address: URL) async throws -> URL {
        let (h, d) = try await raw(URLRequest(url: address))
        guard h.statusCode == 200 else { throw Failure(description: "Consent page: \(h.statusCode)") }
        let page = String(decoding: d, as: UTF8.self)
        var fields = ["granted": "true"]
        for m in page.matches(of: /<input type="hidden" name="(\w+)" value="([^"]*)"/) {
            fields[String(m.1)] = String(m.2).replacingOccurrences(of: "&#43;", with: "+").replacingOccurrences(of: "&amp;", with: "&")
        }
        let (z, _) = try await form("login/oauth/grant", fields)
        guard let target = z.value(forHTTPHeaderField: "Location").flatMap(URL.init(string:)) else {
            throw Failure(description: "No redirect: \(z.statusCode)")
        }
        return target
    }
}
#endif
