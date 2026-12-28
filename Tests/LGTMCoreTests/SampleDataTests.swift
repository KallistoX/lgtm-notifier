import Foundation
import Testing
@testable import LGTMCore

/// "View sample" shows these two files to everyone who has the app. So nothing real may be in them.
@Suite struct SampleDataTests {
    private static let automatic: Set = ["automerge"]
    private static let day = SampleSource.recorded

    private func raw() throws -> String {
        try [SampleSource.file, SampleSource.boardFile].map { try String(decoding: Data(contentsOf: $0), as: UTF8.self) }.joined()
    }
    private func content() throws -> [String: Any] {
        func read(_ file: URL) throws -> [String: Any] { try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]) }
        var all = try read(SampleSource.file)
        let repos = try #require(all["repos"] as? [String: [String: Any]]), boards = try #require(try read(SampleSource.boardFile)["repos"] as? [String: [String: Any]])
        #expect(Set(repos.keys) == Set(boards.keys))
        all["repos"] = repos.merging(boards) { $0.merging($1) { a, _ in a } }
        return all
    }
    /// Every text in the file, including the names of the fields.
    private func texts(_ x: Any) -> [String] {
        switch x {
        case let d as [String: Any]: d.flatMap { [$0.key] + texts($0.value) }
        case let a as [Any]: a.flatMap(texts)
        case let s as String: [s]
        default: []
        }
    }

    @Test func allReposAreInvented() throws {
        let d = try content()
        let repos = try #require(d["repos"] as? [String: Any])
        #expect(repos.count > 1)
        for name in repos.keys { #expect(name.hasPrefix("example/")) }
        for name in try #require(d["not_loaded"] as? [String]) { #expect(name.hasPrefix("example/")) }
    }

    /// It exists in English only, whatever language the app speaks.
    @Test func nothingIsGerman() throws {
        for t in try texts(content()) {
            #expect(!t.contains(/[ÄÖÜäöüß]|\b(der|das|und|oder|nicht|ist|wird|wartet|eine?|auf|zum|vom|beispiel)\b/.ignoresCase()), "\(t.prefix(80))")
        }
    }

    /// `.example` is reserved for examples, the address cannot belong to anyone.
    @Test func allLinksPointToTheExampleDomain() throws {
        var counts = 0
        for t in try texts(content()) {
            for m in t.matches(of: /[A-Za-z][A-Za-z0-9+.\-]*:\/\/([^\/\s"'<>()\[\]?#]*)/) {
                counts += 1
                #expect(m.1 == "git.example" || m.1.hasSuffix(".example"), "\(m.0)")
            }
        }
        #expect(counts > 50)
        for (name, r) in try #require(try content()["repos"] as? [String: [String: Any]]) {
            for (kind, p) in ["pulls", "merged", "issues"].flatMap({ k in (r[k] as? [[String: Any]] ?? []).map { (k, $0) } }) {
                let number = try #require(p["number"] as? Int)
                #expect(p["html_url"] as? String == "https://git.example/\(name)/\(kind == "issues" && p["pull_request"] == nil ? "issues" : "pulls")/\(number)")
            }
        }
    }

    @Test(arguments: ["kallisto", "homelab", "internal"]) func noRealTerms(_ isWord: String) throws {
        #expect(try !raw().localizedCaseInsensitiveContains(isWord))
        #expect(try texts(content()).allSatisfy { !$0.localizedCaseInsensitiveContains(isWord) })
    }

    @Test func noAddressesOfMachinesOrPeople() throws {
        for t in try texts(content()) {
            #expect(!t.contains(/\b\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}\b/), "IP address")
            #expect(!t.contains(/[\w.+\-]+@[\w\-]+\.[A-Za-z]{2,}/), "email address")
        }
    }

    /// Whatever the interface tells apart should also be visible without signing in.
    @Test func showsEveryStanding() async throws {
        let v = try await SampleSource(now: Self.day).load().pulls
        #expect(Set(v.map { $0.group(automatic: Self.automatic, now: Self.day) }) == Set(PullGroup.allCases))
        #expect(Set(v.flatMap(\.bumps).compactMap(\.kind)).isSuperset(of: ["major", "minor", "patch", "digest"]))
        #expect(v.contains { $0.bumps.count > 1 })
        #expect(v.contains { $0.standing(automatic: Self.automatic, now: Self.day) == .green(.protected) && $0.route == .withOverride })
        #expect(v.contains { $0.changesProtected && $0.waitsUntil(Self.day) != nil })
        #expect(v.contains { $0.standing(automatic: Self.automatic, now: Self.day) == .minimumAge(protected: false) })
        #expect(v.contains { $0.conflict } && v.contains { $0.redChecks.count > 1 })
        #expect(v.contains { $0.checks.count > 10 } && v.contains { $0.checks.contains { $0.state == .skipped } })
        #expect(v.contains { ($0.pr.body ?? "").count > 1500 })
        for l in [Standing.changesRequested, .approvalsMissing(1), .notAllowedToMerge, .green(.filesUnknown)] {
            #expect(v.contains { $0.standing(automatic: Self.automatic, now: Self.day) == l }, "\(l)")
        }
        for h in [Caution.majorUpdate, .breaking, .protected] { #expect(v.contains { $0.cautions.contains(h) }) }
    }

    /// Boards and issues as well: every way a repository can look, and every kind of card.
    @Test func showsEveryKindOfCard() async throws {
        let s = SampleSource(now: Self.day), repos = try await s.allRepos()
        #expect(repos.map(\.name) == (try await s.load().completeRepos).sorted())
        var boards: [String: [Board]] = [:], cards: [Card] = [], columns: [CardList] = []
        for r in repos {
            #expect(try await s.repo(r.name) == r)
            boards[r.name] = try await s.boards(r)
            for b in boards[r.name]! {
                let c = try await s.columns(b)
                #expect(Set(c.map(\.id)).count == c.count && c.count > 1)
                var onBoard: [Card] = []
                for column in c { columns.append(try await s.cards(column)); onBoard += columns.last!.cards }
                #expect(b.openIssues == onBoard.count { $0.state == .open } && b.closedIssues == onBoard.count { $0.state != .open }, "\(r.name) \(b.title)")
                #expect(Set(onBoard.map(\.id)).count == onBoard.count)
                cards += onBoard
            }
            let issues = try await s.issues(r)
            #expect((issues != nil) == r.hasIssues && issues?.count ?? 0 == r.openIssues && issues?.contains { $0.isPull || $0.state != .open } != true)
            #expect(try await Set(cards.filter { $0.url?.path().contains(r.name) == true }.flatMap(\.labels)).isSubset(of: s.labels(r.name)))
        }
        // Several boards, one, none but issues, and only pull requests.
        #expect(Set(boards.values.map(\.count)) == [0, 1, 2] && repos.contains { boards[$0.name] == [] && $0.openIssues > 0 } && repos.contains { !$0.hasBoards && !$0.hasIssues })
        #expect(columns.contains { $0.cards.isEmpty } && columns.contains { $0.cards.count > 4 } && columns.allSatisfy { !$0.hasMore && $0.total == $0.cards.count })
        #expect(Set(cards.map(\.state)) == [.open, .closed, .merged] && cards.contains { $0.isPull && $0.state == .open } && cards.contains { !$0.isPull && $0.state == .closed })
        #expect(cards.contains { $0.labels.count > 1 } && cards.contains { $0.labels.isEmpty } && cards.contains { $0.title.count > 80 })
        #expect(cards.contains { $0.checklist.map { $0.done == $0.total } == true } && cards.contains { $0.checklist.map { 0 < $0.done && $0.done < $0.total } == true })
    }

    /// The mark is there exactly where an open issue is on a board.
    @Test func marksRepositoriesWithABoard() async throws {
        let s = SampleSource(now: Self.day), repos = try await s.allRepos()
        var wanted = Set<String>()
        for r in repos {
            for b in try await s.boards(r) {
                for c in try await s.columns(b) where try await s.cards(c).cards.contains(where: { !$0.isPull && $0.state == .open }) { wanted.insert(r.name) }
            }
        }
        #expect(try await s.reposWithBoard(repos) == wanted && !wanted.isEmpty && wanted.count < repos.count)
        #expect(try await s.reposWithBoard([]).isEmpty)
    }

    private static let noPage = TestWindow { _ in Issue.record("no page expected"); throw CancellationError() }
    private static func boxes(_ text: String) -> [Checkbox] { Block.parse(text, .init(more: "", image: "")).checkboxes }

    /// Also without a Gitea, and without asking for anything. It stays until the app forgets the source.
    @Test func ticksAnIssue() async throws {
        let s = SampleSource(now: Self.day), repo = try await s.repo("example/tide-clock")
        let c = try #require(try await s.issues(repo)?.first { $0.checklist.map { $0.done < $0.total } == true }), box = try #require(Self.boxes(c.text).first { !$0.done })
        #expect(c.canTick)
        let new = try await s.tick(box, in: c, of: repo.name, page: Self.noPage)
        #expect(new.checklist == Checklist(done: c.checklist!.done + 1, total: c.checklist!.total) && new.id == c.id && new.text.utf8.count == c.text.utf8.count && new != c)
        #expect(try await s.issues(repo)?.first { $0.id == c.id } == new)
        var onBoard: Card?
        for b in try await s.boards(repo) { for column in try await s.columns(b) { onBoard = try await s.cards(column).cards.first { $0.id == c.id } ?? onBoard } }
        #expect(onBoard == new)
        // From the old text, nothing gets overwritten.
        await #expect(throws: EditError.textChanged(new)) { try await s.tick(box, in: c, of: repo.name, page: Self.noPage) }
        let back = try await s.tick(try #require(Self.boxes(new.text).first { $0.place == box.place }), in: new, of: repo.name, page: Self.noPage)
        #expect(back.text == c.text)
        #expect(try await SampleSource(now: Self.day).issues(repo)?.first { $0.id == c.id }?.text == c.text)
        await #expect(throws: FetchError.notInSample) { try await s.tick(box, in: c, of: "example/toolshed", page: Self.noPage) }
        await #expect(throws: FetchError.notInSample) { try await s.tick(box, in: c, of: "example/none", page: Self.noPage) }
    }

    /// The one of Renovate, with a comment behind it.
    @Test func ticksAPullRequest() async throws {
        let s = SampleSource(now: Self.day), all = try await s.load().pulls
        let v = try #require(all.first { $0.id == "example/toolshed#305" }), text = try #require(v.pr.body), box = try #require(Self.boxes(text).first)
        let new = try await s.tick(box, in: v, page: Self.noPage)
        #expect(new.id == v.id && Self.boxes(new.pr.body ?? "").map(\.done) == [!box.done] && new.checks.count == v.checks.count && new.files?.count == v.files?.count && new.standing == v.standing)
        let after = try await s.load().pulls
        #expect(after.first { $0.id == v.id }?.pr.body == new.pr.body)
        #expect(Set(after.map { "\($0.id) \($0.pr.body ?? "")" }).symmetricDifference(all.map { "\($0.id) \($0.pr.body ?? "")" }).count == 2)
        do { _ = try await s.tick(box, in: v, page: Self.noPage); Issue.record("should have failed") } catch EditError.textChanged(let c) { #expect(c.isPull && c.number == 305 && c.text == new.pr.body && c.title == v.pr.title) }
        try await s.setUpEditing(page: Self.noPage)
        try await s.forgetEditing(page: Self.noPage)
    }

    @Test func movesACard() async throws {
        let s = SampleSource(now: Self.day), repo = try await s.repo("example/tide-clock"), b = try #require(try await s.boards(repo).first), columns = try await s.columns(b)
        let from = columns[0], to = columns[1], old = try await s.cards(from).cards, there = try await s.cards(to).cards, c = old[2]
        func move(_ to: BoardColumn, _ place: CardPlace) async throws -> [BoardColumn.ID: CardList] { try await s.move(c, from: from, to: to, place, pages: [:], page: Self.noPage) }
        #expect(try await move(from, .top)[from.id]?.cards == [c] + old.filter { $0 != c })
        #expect(try await move(from, .bottom)[from.id]?.cards == old.filter { $0 != c } + [c])
        let new = try await move(to, .bottom)
        #expect(new[to.id]?.cards == there + [c] && new[from.id]?.cards == old.filter { $0 != c })
        #expect(try await s.cards(to) == new[to.id])
        #expect(try await s.cards(from) == new[from.id])
        #expect(try await SampleSource(now: Self.day).cards(from).cards == old)
        await #expect(throws: EditError.boardChanged) { try await move(BoardColumn(repo: repo.name, board: b.id, id: 999, title: "", color: nil), .top) }
    }

    @Test func changesLabels() async throws {
        let s = SampleSource(now: Self.day), repo = try await s.repo("example/tide-clock"), all = try await s.labels(repo.name)
        func label(_ n: String) throws -> CardLabel { try #require(all.first { $0.name == n }) }
        let c = try #require(try await s.issues(repo)?.first { $0.labels.map(\.name) == ["feature", "prio/high"] })
        // The two exclude each other.
        let low = try await s.add(label("prio/low"), to: c, of: repo.name, page: Self.noPage)
        #expect(low.labels.map(\.name) == ["feature", "prio/low"])
        let without = try await s.remove(label("feature"), from: low, of: repo.name, page: Self.noPage)
        #expect(without.labels.map(\.name) == ["prio/low"])
        #expect(try await s.issues(repo)?.first { $0.id == c.id } == without)
        await #expect(throws: EditError.labelGone(without)) { try await s.add(CardLabel(id: 9, name: "x", color: nil), to: c, of: repo.name, page: Self.noPage) }
        var pull: Card?
        for column in try await s.columns(try #require(try await s.boards(repo).first)) { pull = try await s.cards(column).cards.first(where: \.isPull) ?? pull }
        await #expect(throws: EditError.noLabelsOnPulls) { try await s.add(label("bug"), to: try #require(pull), of: repo.name, page: Self.noPage) }
    }

    /// From a card one gets to the pull request, so both have to be the same.
    @Test func cardsMatchThePullRequests() async throws {
        let s = SampleSource(now: Self.day), pulls = try await s.load().pulls
        var found = 0
        for r in try await s.allRepos() {
            for b in try await s.boards(r) {
                for c in try await s.columns(b) {
                    for card in try await s.cards(c).cards where card.isPull && card.state == .open {
                        found += 1
                        let v = pulls.first { $0.id == "\(r.name)#\(card.number)" }
                        #expect(v?.pr.title == card.title && v?.pr.body ?? "" == card.text, "\(card.number)")
                    }
                }
            }
        }
        #expect(found > 1)
    }
}
