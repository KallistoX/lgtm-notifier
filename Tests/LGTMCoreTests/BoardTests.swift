import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import LGTMCore

/// What a fake Gitea has under `/api/v1/repos/`. Pages like the real one and names the total in the header.
private enum Answer: Sendable {
    case list([String]), one(String), status(Int, String = "{}")
}
/// `perPage`: The server returns at most this many entries, whatever the app wants.
private func installBoards(_ answers: [String: Answer], perPage: Int = 50) {
    FakeServer.install { r in
        let query = URLComponents(url: r.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ n: String) -> Int? { query.first { $0.name == n }?.value.flatMap(Int.init) }
        switch answers[r.url!.path().replacingOccurrences(of: "/api/v1/repos/", with: "")] {
        case .list(let all):
            let size = min(perPage, value("limit") ?? 30), part = all.dropFirst(((value("page") ?? 1) - 1) * size).prefix(size).joined(separator: ",")
            let body = r.url!.path().hasSuffix("/repos/search") ? #"{"ok":true,"data":[\#(part)]}"# : "[\(part)]"
            return (200, ["X-Total-Count": "\(all.count)"], Data(body.utf8))
        case .one(let text): return (200, [:], Data(text.utf8))
        case .status(let code, let text): return (code, code == 301 ? ["Location": "https://git.test/api/v1/repos/new/name"] : [:], Data(text.utf8))
        case nil: return (404, [:], Data("{}".utf8))
        }
    }
}
private func gitea(account: Int = 7) -> Gitea { Gitea(base: URL(string: "https://git.test")!, token: "secret", account: account, configuration: fakeNetwork) }
private func paths() -> [String] { FakeServer.requests.map { $0.url!.path().replacingOccurrences(of: "/api/v1/repos/", with: "") } }
private func query(_ r: URLRequest) -> [String: String] {
    Dictionary(uniqueKeysWithValues: (URLComponents(url: r.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
}

private func repoJSON(_ more: String = "", name: String = "a/b", id: Int = 1) -> String { #"{"id":\#(id),"full_name":"\#(name)"\#(more.isEmpty ? "" : "," + more)}"# }
/// As Gitea 28.5.0 sends it, without the fields that the app does not read.
private func cardJSON(_ n: Int, _ more: String = "") -> String {
    #"{"id":\#(1000 + n),"number":\#(n),"title":"t\#(n)","body":"","html_url":"https://git.test/a/b/issues/\#(n)","state":"open","labels":[],"user":{"login":"eva"},"created_at":"2026-12-20T10:00:00+01:00","pull_request":null\#(more.isEmpty ? "" : "," + more)}"#
}
private func columnJSON(_ id: Int, _ title: String, _ more: String = "") -> String { #"{"id":\#(id),"title":"\#(title)","sorting":0\#(more.isEmpty ? "" : "," + more)}"# }
private func boardJSON(_ id: Int, open: Int = 0, closed: Int = 0) -> String { #"{"id":\#(id),"title":"B\#(id)","num_open_issues":\#(open),"num_closed_issues":\#(closed),"state":"open"}"# }

private func parts(_ more: String = "") throws -> RepoParts { RepoParts(try giteaDecoder().decode(RepoAnswer.self, from: Data(repoJSON(more).utf8))) }
private let board = Board(repo: "a/b", id: 3, title: "B3", openIssues: 0, closedIssues: 0)
private let column = BoardColumn(repo: "a/b", board: 3, id: 9, title: "Doing", color: nil)
private let place = "a/b/projects/3/columns/9/issues"
private func card(_ json: String) throws -> Card { Card(try giteaDecoder().decode(IssueAnswer.self, from: Data(json.utf8))) }

@Suite struct CardTests {
    @Test func readsAnIssue() throws {
        let c = try card(cardJSON(5, #""body":"Text","labels":[{"id":2,"name":"prio/high","color":"ee0701"}],"future":{"x":1}"#).replacingOccurrences(of: #""body":"","#, with: "")
            .replacingOccurrences(of: #""labels":[],"#, with: ""))
        #expect(c.id == 1005 && c.number == 5 && c.title == "t5" && c.text == "Text" && !c.isPull && c.state == .open && c.checklist == nil)
        #expect(c.labels == [CardLabel(id: 2, name: "prio/high", color: "ee0701")])
        #expect(c.url?.absoluteString == "https://git.test/a/b/issues/5" && c.author == "eva" && c.createdAt == Date(timeIntervalSince1970: 1_797_757_200))
    }

    /// Only what identifies it has to be there.
    @Test(arguments: ["", #","body":null,"labels":null,"user":null,"html_url":"","state":"","pull_request":null"#, #","state":"something new""#]) func missingFields(_ more: String) throws {
        let c = try card(#"{"id":1005,"number":5,"title":"t5"\#(more)}"#)
        #expect(c.text.isEmpty && c.labels.isEmpty && c.state == .open && !c.isPull && c.url == nil && c.author == nil && c.createdAt == nil)
    }

    /// Gitea leaves what is done in its column.
    @Test(arguments: [("open", "null", false, .open), ("closed", "null", false, .closed), ("open", #"{"merged":false}"#, true, .open), ("closed", #"{"merged":false}"#, true, .closed),
                      ("closed", #"{"merged":true}"#, true, .merged), ("closed", "{}", true, .closed)] as [(String, String, Bool, Card.State)])
    func whatIsDone(_ state: String, _ pull: String, _ isPull: Bool, _ wanted: Card.State) throws {
        let c = try card(#"{"id":1,"number":1,"title":"x","state":"\#(state)","pull_request":\#(pull)}"#)
        #expect(c.isPull == isPull && c.state == wanted)
    }

    @Test func countsCheckboxes() {
        #expect(Checklist("- [x] a\n- [ ] b\n  - [X] c\n\n1. [ ] d") == Checklist(done: 2, total: 4))
        // Also in parts that are collapsed or quoted.
        #expect(Checklist("<details><summary>More</summary>\n\n- [x] a\n\n</details>\n\n> - [ ] b") == Checklist(done: 1, total: 2))
        #expect(Checklist("- [x] a\r\n- [ ] b\r\n") == Checklist(done: 1, total: 2))
        for text in ["", "- a\n- b", "see [x] and [ ]", "```\n- [ ] code\n```", "[x](https://git.test)"] { #expect(Checklist(text) == nil, "\(text)") }
    }

    /// Anything else would be a color that nobody has chosen.
    @Test(arguments: [("ee0701", "ee0701"), ("#EE0701", "ee0701"), ("", nil), ("#fff", nil), ("red", nil), ("12345g", nil), ("#ee07011", nil), (nil, nil)] as [(String?, String?)])
    func colors(_ s: String?, _ wanted: String?) { #expect(hexColor(s) == wanted) }

    /// SwiftUI only draws a card again if it is no longer the same.
    @Test func otherLabelsMakeAnotherCard() throws {
        #expect(try card(cardJSON(1)) == card(cardJSON(1)))
        #expect(try card(cardJSON(1)) != card(cardJSON(1).replacingOccurrences(of: #""labels":[]"#, with: #""labels":[{"id":1,"name":"a","color":"ffffff"}]"#)))
    }

    @Test func whatARepositoryHas() throws {
        let usual = try parts(#""has_issues":true,"internal_tracker":{},"has_projects":true,"projects_mode":"all","open_issues_count":14,"archived":false"#)
        #expect(usual == RepoParts(name: "a/b", hasBoards: true, hasIssues: true, openIssues: 14, archived: false))
        #expect(try !parts(#""has_projects":false,"projects_mode":"all""#).hasBoards)
        #expect(try !parts(#""has_projects":true,"projects_mode":"owner""#).hasBoards)
        #expect(try parts(#""has_projects":true,"projects_mode":"repo","archived":true"#).hasBoards && parts(#""archived":true"#).archived)
        // The number stays in Gitea when issues are turned off or live in another program.
        for off in [#""has_issues":false,"open_issues_count":3"#, #""has_issues":true,"open_issues_count":3,"external_tracker":{"external_tracker_url":"https://x.test"}"#] {
            #expect(try !parts(off).hasIssues && parts(off).openIssues == 0)
        }
        // If the server does not say, asking shows it.
        #expect(try parts() == RepoParts(name: "a/b", hasBoards: true, hasIssues: true, openIssues: 0, archived: false))
    }

    /// The oldest is the overview. A board that is closed by now is not in the list anymore.
    @Test func whichBoardFirst() {
        let all = [5, 2, 8].map { Board(repo: "a/b", id: $0, title: "", openIssues: 0, closedIssues: 0) }
        #expect(all.choice(last: nil)?.id == 2 && all.choice(last: 8)?.id == 8 && all.choice(last: 7)?.id == 2 && [Board]().choice(last: 2) == nil)
    }
}

extension NetworkTests { @Suite struct BoardTests {
    // MARK: Repositories

    @Test func onlyTheUsersRepositories() async throws {
        installBoards(["search": .list((1...51).map { repoJSON(#""open_issues_count":\#($0)"#, name: "a/r\($0)", id: $0) })])
        let r = try await gitea().allRepos()
        #expect(r.map(\.name) == (1...51).map { "a/r\($0)" } && r.last?.openIssues == 51)
        #expect(paths() == ["search", "search"] && FakeServer.requests.allSatisfy { query($0)["uid"] == "7" && query($0)["limit"] == "50" })
        #expect(FakeServer.requests.allSatisfy { $0.httpMethod == "GET" && $0.value(forHTTPHeaderField: "Authorization") == "token secret" })
        // With zero, Gitea would return all repositories on the server.
        installBoards(["search": .list([repoJSON()])])
        await #expect(throws: SignInError.signInAgain) { try await gitea(account: 0).allRepos() }
        #expect(FakeServer.requests.isEmpty)
    }

    // MARK: Boards

    @Test func boardsOldestFirst() async throws {
        installBoards(["a/b/projects": .list([boardJSON(4), boardJSON(3, open: 9, closed: 2)])])
        let b = try await gitea().boards(parts())
        #expect(b == [Board(repo: "a/b", id: 3, title: "B3", openIssues: 9, closedIssues: 2), Board(repo: "a/b", id: 4, title: "B4", openIssues: 0, closedIssues: 0)])
        #expect(paths() == ["a/b/projects"] && query(FakeServer.requests[0])["state"] == "open")
    }

    /// Every way in which Gitea 28 says that there is no board.
    @Test func noBoard() async throws {
        for off in [#""has_projects":false"#, #""has_projects":true,"projects_mode":"owner""#] {
            installBoards([:])
            #expect(try await gitea().boards(parts(off)).isEmpty && FakeServer.requests.isEmpty, "\(off)")
        }
        for (answer, requests) in [(Answer.list([]), 1), (.one("null"), 1), (.status(403, #"{"message":"user should have a permission to read"}"#), 1), (.status(404), 2)] {
            installBoards(["a/b/projects": answer, "a/b": .one(repoJSON())])
            #expect(try await gitea().boards(parts()).isEmpty && FakeServer.requests.count == requests, "\(answer)")
        }
    }

    /// The same 404 comes if the repository is gone. Then it is an error, and so is everything else.
    @Test(arguments: [(404, 404), (404, 301), (301, 200), (500, 200), (401, 200)]) func boardsFail(_ boards: Int, _ repo: Int) async throws {
        installBoards(["a/b/projects": .status(boards), "a/b": repo == 200 ? .one(repoJSON()) : .status(repo)])
        await #expect(throws: FetchError.http(repo == 200 ? boards : repo)) { try await gitea().boards(parts()) }
        #expect(paths().allSatisfy { $0.hasPrefix("a/b") } && FakeServer.requests.allSatisfy { $0.url?.host() == "git.test" })
    }

    /// Without the scope, no answer is a word about the board.
    @Test func missingScopeIsNotAMissingBoard() async throws {
        let refusal = #"{"message":"token does not have at least one of required scope(s), required=[read:issue], token scope=read:repository"}"#
        installBoards(["a/b/projects": .status(403, refusal), "a/b/issues": .status(403, refusal)])
        await #expect(throws: FetchError.http(403)) { try await gitea().boards(parts()) }
        await #expect(throws: FetchError.http(403)) { try await gitea().issues(parts()) }
    }

    /// `sorting` is 0 everywhere if the board comes from a template.
    @Test func columnsInGiteasOrder() async throws {
        installBoards(["a/b/projects/3/columns": .list([columnJSON(12, "Backlog", ##""color":"#00AABB""##), columnJSON(9, "Doing", #""color":"""#), columnJSON(10, "Done", #""color":null"#)])])
        let c = try await gitea().columns(board)
        #expect(c.map(\.id) == [12, 9, 10] && c.map(\.title) == ["Backlog", "Doing", "Done"] && c.map(\.color) == ["00aabb", nil, nil])
        #expect(c.allSatisfy { $0.repo == "a/b" && $0.board == 3 })
        installBoards(["a/b/projects/3/columns": .list([])])
        #expect(try await gitea().columns(board).isEmpty)
        installBoards([:])
        await #expect(throws: FetchError.http(404)) { try await gitea().columns(board) }
    }

    // MARK: Cards

    @Test func cardsInGiteasOrder() async throws {
        installBoards([place: .list([cardJSON(7), cardJSON(2, #""x":1"#), cardJSON(5)])])
        let l = try await gitea().cards(column)
        #expect(l.cards.map(\.number) == [7, 2, 5] && l.total == 3 && !l.hasMore && l.pages == 1)
        #expect(paths() == [place])
        for empty in [Answer.list([]), .one("null")] {
            installBoards([place: empty])
            let none = try await gitea().cards(column)
            #expect(none.cards.isEmpty && none.total == 0 && !none.hasMore)
        }
    }

    /// The first 50 and the total. The rest only when someone scrolls there.
    @Test(arguments: [(50, 50), (51, 50), (120, 50), (45, 20)]) func pageByPage(_ count: Int, _ perPage: Int) async throws {
        installBoards([place: .list((1...count).map { cardJSON($0) })], perPage: perPage)
        var l = try await gitea().cards(column), requests = 1
        #expect(l.cards.count == min(count, perPage) && l.total == count && l.hasMore == (count > perPage))
        while l.hasMore {
            l = try await gitea().moreCards(column, after: l); requests += 1
            #expect(FakeServer.requests.count == requests && l.pages == requests)
        }
        #expect(l.cards.map(\.number) == Array(1...count) && requests == (count + perPage - 1) / perPage)
        // At the end there is nothing to ask for.
        #expect(try await gitea().moreCards(column, after: l) == l && FakeServer.requests.count == requests)
        // Whoever comes back sees as much as before.
        #expect(try await gitea().cards(column, pages: l.pages) == l && FakeServer.requests.count == 2 * requests)
        // Fewer cards than before are fine as well.
        #expect(try await gitea().cards(column, pages: 9).cards == l.cards)
    }

    /// Without a total, only an empty page is the end.
    @Test func withoutATotal() async throws {
        FakeServer.install { r in (200, [:], Data((query(r)["page"] == "1" ? "[\(cardJSON(1))]" : "[]").utf8)) }
        var l = try await gitea().cards(column)
        #expect(l.total == 1 && l.hasMore)
        l = try await gitea().moreCards(column, after: l)
        #expect(l.total == 1 && !l.hasMore && l.cards.count == 1)
    }

    /// One card was taken away or came on top. Everything has moved by one, so what is there is read again.
    @Test(arguments: [Array(2...60), [99] + Array(1...60)]) func columnMovesMeanwhile(_ later: [Int]) async throws {
        installBoards([place: .list((1...60).map { cardJSON($0) })])
        let l = try await gitea().cards(column)
        installBoards([place: .list(later.map { cardJSON($0) })])
        let m = try await gitea().moreCards(column, after: l)
        #expect(m.cards.map(\.number) == later && m.total == later.count && !m.hasMore)
        #expect(FakeServer.requests.map { query($0)["page"] } == ["2", "1", "2"])
    }

    /// A column that never settles is not shown as if it were complete.
    @Test func columnNeverSettles() async throws {
        FakeServer.install { r in
            let n = FakeServer.requests.count
            return (200, ["X-Total-Count": "\(1000 - n)"], Data("[\((0..<50).map { cardJSON(n * 100 + $0) }.joined(separator: ","))]".utf8))
        }
        await #expect(throws: FetchError.incomplete) { try await gitea().cards(column, pages: 2) }
        #expect(FakeServer.requests.count == 6)
    }

    @Test func oneColumnFails() async throws {
        installBoards([place: .status(500), "a/b/projects/3/columns/10/issues": .list([cardJSON(1)])])
        let g = gitea()
        await #expect(throws: FetchError.http(500)) { try await g.cards(column) }
        #expect(try await g.cards(BoardColumn(repo: "a/b", board: 3, id: 10, title: "", color: nil)).cards.count == 1)
        installBoards([place: .one(#"{"a":1}"#)])
        await #expect(throws: FetchError.unreadable) { try await gitea().cards(column) }
    }

    // MARK: Issues and labels

    @Test func openIssuesWithoutPullRequests() async throws {
        installBoards(["a/b/issues": .list((1...51).map { cardJSON($0) })])
        #expect(try await gitea().issues(parts())?.map(\.number) == Array(1...51))
        #expect(FakeServer.requests.count == 2 && FakeServer.requests.allSatisfy { query($0)["type"] == "issues" && query($0)["state"] == "open" })
        installBoards(["a/b/issues": .list([])])
        #expect(try await gitea().issues(parts()) == [])
    }

    /// 28.5.0 says 403 and 28.0.0 says 404 if issues are turned off.
    @Test func noIssues() async throws {
        for off in [#""has_issues":false"#, #""external_tracker":{}"#] {
            installBoards([:])
            #expect(try await gitea().issues(parts(off)) == nil && FakeServer.requests.isEmpty)
        }
        for code in [403, 404] {
            installBoards(["a/b/issues": .status(code), "a/b": .one(repoJSON())])
            #expect(try await gitea().issues(parts()) == nil)
        }
        installBoards(["a/b/issues": .status(404)])
        await #expect(throws: FetchError.http(404)) { try await gitea().issues(parts()) }
        installBoards(["a/b/issues": .status(502)])
        await #expect(throws: FetchError.http(502)) { try await gitea().issues(parts()) }
    }

    @Test func labelsOfTheRepository() async throws {
        installBoards(["a/b/labels": .list((1...51).map { #"{"id":\#($0),"name":"l\#($0)","color":"00ff00"}"# })])
        let l: [CardLabel] = try await gitea().labels("a/b")
        #expect(l.count == 51 && l.first == CardLabel(id: 1, name: "l1", color: "00ff00"))
    }

    // MARK: Which repositories have something on a board

    private static func hit(_ n: Int, repo: Int = 1, _ projects: String) -> String { cardJSON(n, #""projects":\#(projects),"repository":{"id":\#(repo),"name":"b","owner":"a","full_name":"\#(repo == 1 ? "a/b" : "a/r\(repo)")"}"#) }
    /// As Gitea 28.5.0 puts it into an issue.
    private static func on(_ id: Int, repo: Int? = 1, type: String = "repository", closed: Bool = false) -> String { #"{"id":\#(id),"title":"x","repo_id":\#(repo ?? 0),"type":"\#(type)","is_closed":\#(closed)}"# }
    private static func repo(_ name: String, boards: Bool = true, open: Int = 1) -> RepoParts { RepoParts(name: name, hasBoards: boards, hasIssues: true, openIssues: open, archived: false) }

    /// Only an open board of the repository itself. Those of people and organizations do not show up in it.
    @Test(arguments: [("[\(on(3))]", true), ("[\(on(4, closed: true)),\(on(3))]", true), ("[]", false), ("null", false), ("[\(on(3, closed: true))]", false), ("[\(on(3, repo: 2))]", false),
                      ("[\(on(3, type: "individual"))]", false), ("[\(on(3, repo: nil, type: "organization"))]", false), ("[{}]", false), ("[null]", false)])
    func whatCountsAsOnABoard(_ projects: String, _ wanted: Bool) async throws {
        installBoards(["issues/search": .list([Self.hit(5, projects)])])
        #expect(try await gitea().reposWithBoard([Self.repo("a/b")]) == (wanted ? ["a/b"] : []))
    }
    /// Before 28.0 the field is missing.
    @Test func withoutTheField() async throws {
        installBoards(["issues/search": .list([cardJSON(5, #""repository":{"id":1,"full_name":"a/b"}"#)])])
        #expect(try await gitea().reposWithBoard([Self.repo("a/b")]).isEmpty)
    }

    /// One search for each owner, page by page. Without an owner, Gitea would go through all public repositories on the server.
    @Test func oneSearchForEachOwner() async throws {
        installBoards(["issues/search": .list((1...50).map { Self.hit($0, "[]") } + [Self.hit(51, "[\(Self.on(3))]"), Self.hit(52, repo: 9, "[\(Self.on(8, repo: 9))]")])])
        let repos = [Self.repo("a/b"), Self.repo("c/d"), Self.repo("a/x"), Self.repo("e/off", boards: false), Self.repo("f/empty", open: 0)]
        // a/r9 is not among those the app asks about.
        #expect(try await gitea().reposWithBoard(repos) == ["a/b"])
        #expect(FakeServer.requests.map { "\(query($0)["owner"] ?? "") \(query($0)["page"] ?? "")" } == ["a 1", "a 2", "c 1", "c 2"])
        #expect(FakeServer.requests.allSatisfy { query($0)["type"] == "issues" && query($0)["state"] == "open" && query($0)["limit"] == "50" })
    }
    @Test func nothingToAskFor() async throws {
        installBoards([:])
        #expect(try await gitea().reposWithBoard([]).isEmpty)
        #expect(try await gitea().reposWithBoard([Self.repo("a/b", boards: false), Self.repo("a/c", open: 0)]).isEmpty && FakeServer.requests.isEmpty)
    }
    /// Otherwise a mark would be missing, and nobody would know.
    @Test func failsAsAWhole() async throws {
        installBoards(["issues/search": .status(500)])
        await #expect(throws: FetchError.http(500)) { try await gitea().reposWithBoard([Self.repo("a/b")]) }
        // Only an owner who is gone by now does not count.
        installBoards(["issues/search": .status(400)])
        #expect(try await gitea().reposWithBoard([Self.repo("a/b")]).isEmpty)
    }

    // MARK: Through the login

    private final class Key: LoginStore, @unchecked Sendable {
        private let lock = NSLock()
        private var content: Login? = Login(server: Server(input: "git.test")!, clientID: "abc",
                                            tokens: Tokens(access: "secret", refresh: "r", expiry: .now.addingTimeInterval(3600), verified: true), account: 7)
        func read() -> Login? { lock.withLock { content } }
        func write(_ z: Login?) { lock.withLock { content = z } }
    }
    private func session() -> Session { Session(store: Key(), configuration: fakeNetwork) }

    @Test func everythingThroughTheLogin() async throws {
        installBoards(["search": .list([repoJSON()]), "a/b": .one(repoJSON()), "a/b/projects": .list([boardJSON(3)]), "a/b/projects/3/columns": .list([columnJSON(9, "Doing")]),
                 place: .list((1...51).map { cardJSON($0) }), "a/b/issues": .list([cardJSON(1)]), "a/b/labels": .list([#"{"id":1,"name":"l"}"#]),
                 "issues/search": .list([Self.hit(5, "[\(Self.on(3))]")])])
        let s: any BoardSource = session()
        let r = try #require(try await s.allRepos().first)
        #expect(try await s.repo("a/b") == r)
        let b = try #require(try await s.boards(r).choice(last: nil)), c = try #require(try await s.columns(b).first), l = try await s.cards(c)
        #expect(try await s.moreCards(c, after: l).cards.count == 51)
        #expect(try await s.issues(r)?.count == 1)
        #expect(try await s.labels("a/b") == [CardLabel(id: 1, name: "l", color: nil)])
        #expect(try await s.reposWithBoard([Self.repo("a/b")]) == ["a/b"])
        #expect(FakeServer.requests.allSatisfy { $0.httpMethod == "GET" && $0.url?.host() == "git.test" })
    }

    /// Each column is a call of its own, so a limit for each call would not be one.
    @Test func atMostFourAtOnce() async throws {
        let busy = Busy(), network = URLSessionConfiguration.ephemeral
        network.protocolClasses = [SlowServer.self]
        FakeServer.install { _ in
            busy.enter(); defer { busy.leave() }
            Thread.sleep(forTimeInterval: 0.02)
            return (200, ["X-Total-Count": "1"], Data("[\(cardJSON(1))]".utf8))
        }
        let s = Session(store: Key(), configuration: network)
        try await withThrowingTaskGroup(of: Void.self) { g in
            for i in 1...12 { g.addTask { _ = try await s.cards(BoardColumn(repo: "a/b", board: 3, id: i, title: "", color: nil)) } }
            try await g.waitForAll()
        }
        #expect(FakeServer.requests.count == 12 && busy.most <= 4 && busy.most > 1)
    }
    /// `FakeServer` answers one after the other, so there would never be two at once.
    private final class SlowServer: FakeServer, @unchecked Sendable {
        /// On Linux `URLProtocol` itself says that it is not `Sendable`, and that wins over the line above.
        private struct Carried: @unchecked Sendable { let server: SlowServer }
        override func startLoading() {
            let carried = Carried(server: self)
            // Not from a pool: On a busy machine that may have only one thread to spare.
            Thread.detachNewThread { carried.server.answerNow() }
        }
        private func answerNow() { super.startLoading() }
    }
    private final class Busy: @unchecked Sendable {
        private let lock = NSCondition(), patience = Date.now + 10
        private var now = 0, highest = 0
        var most: Int { lock.withLock { highest } }
        /// The first one waits for a second one, however long that takes on a busy machine.
        func enter() {
            lock.withLock {
                now += 1; highest = max(highest, now)
                lock.broadcast()
                while highest < 2, lock.wait(until: patience) {}
            }
        }
        func leave() { lock.withLock { now -= 1 } }
    }
} }
