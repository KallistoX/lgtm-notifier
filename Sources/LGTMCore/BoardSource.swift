import Foundation

/// Reads boards and issues. Separate from `PullSource`: What the list of pull requests loads is the same in the notifier, and none of this belongs there.
///
/// Errors are those of `FetchError`. A repository that was renamed answers `http(301)`, one that is gone `http(404)`.
public protocol BoardSource: Sendable {
    /// The user's repositories by name.
    func allRepos() async throws -> [RepoParts]
    func repo(_ name: String) async throws -> RepoParts
    /// The open ones, the oldest first. Empty if there is none, if boards are turned off, if the user may not see them or if Gitea is older than 28.0.
    func boards(_ r: RepoParts) async throws -> [Board]
    /// From left to right.
    func columns(_ b: Board) async throws -> [BoardColumn]
    /// From the top. `pages`: as many as were there before, when loading again.
    func cards(_ c: BoardColumn, pages: Int) async throws -> CardList
    /// With the next page. If the column has moved meanwhile, everything is read again.
    func moreCards(_ c: BoardColumn, after l: CardList) async throws -> CardList
    /// The open ones without pull requests. `nil`: The repository has no issues, or the user may not see them.
    func issues(_ r: RepoParts) async throws -> [Card]?
    /// Only those of the repository, not those of its organization.
    func labels(_ repo: String) async throws -> [CardLabel]
    /// Those with an open issue on an open board of their own, by name. Boards of people and organizations do not count, and neither do pull requests.
    func reposWithBoard(_ repos: [RepoParts]) async throws -> Set<String>
}

public extension BoardSource {
    func cards(_ c: BoardColumn) async throws -> CardList { try await cards(c, pages: 1) }
}

// MARK: What Gitea answers

/// Only what the app reads. What can be missing is optional, so that one strange card does not take the whole column with it.
struct RepoAnswer: Decodable, Identifiable, Sendable {
    struct Tracker: Decodable, Sendable {}
    let id: Int
    let fullName: String
    let hasIssues: Bool?, externalTracker: Tracker?, openIssuesCount: Int?
    /// `projectsMode`: "repo", "owner" or "all".
    let hasProjects: Bool?, projectsMode: String?
    let archived: Bool?
}
struct BoardAnswer: Decodable, Identifiable, Sendable { let id: Int, title: String, numOpenIssues: Int?, numClosedIssues: Int? }
struct ColumnAnswer: Decodable, Identifiable, Sendable { let id: Int, title: String, color: String? }
struct LabelAnswer: Decodable, Identifiable, Sendable { let id: Int, name: String, color: String? }
struct IssueAnswer: Decodable, Identifiable, Sendable {
    struct User: Decodable, Sendable { let login: String? }
    struct PullPart: Decodable, Sendable { let merged: Bool? }
    let id: Int, number: Int, title: String
    var body: String?
    let state: String?, htmlUrl: String?
    var labels: [LabelAnswer]?
    let user: User?
    let createdAt: Date?
    let pullRequest: PullPart?
    var contentVersion: Int?
}

extension RepoParts {
    init(_ a: RepoAnswer) {
        // With "owner" only the boards of the person or organization are on.
        let boards = a.hasProjects != false && a.projectsMode != "owner"
        // With another program for them, `has_issues` stays true.
        let issues = a.hasIssues != false && a.externalTracker == nil
        self.init(name: a.fullName, hasBoards: boards, hasIssues: issues, openIssues: issues ? a.openIssuesCount ?? 0 : 0, archived: a.archived ?? false)
    }
}
extension Board {
    init(_ a: BoardAnswer, repo: String) { self.init(repo: repo, id: a.id, title: a.title, openIssues: a.numOpenIssues ?? 0, closedIssues: a.numClosedIssues ?? 0) }
}
extension BoardColumn {
    init(_ a: ColumnAnswer, of b: Board) { self.init(repo: b.repo, board: b.id, id: a.id, title: a.title, color: hexColor(a.color)) }
}
extension CardLabel {
    init(_ a: LabelAnswer) { self.init(id: a.id, name: a.name, color: hexColor(a.color)) }
}
extension Card {
    init(_ a: IssueAnswer) {
        let text = a.body ?? ""
        self.init(id: a.id, number: a.number, title: a.title, text: text, labels: (a.labels ?? []).map(CardLabel.init), isPull: a.pullRequest != nil,
                  state: a.pullRequest?.merged == true ? .merged : a.state == "closed" ? .closed : .open, checklist: Checklist(text), contentVersion: a.contentVersion,
                  url: a.htmlUrl.flatMap { $0.isEmpty ? nil : URL(string: $0) }, author: a.user?.login, createdAt: a.createdAt)
    }
}

// MARK: From the network

extension Gitea: BoardSource {
    func allRepos() async throws -> [RepoParts] {
        struct Answer: Decodable { let data: [RepoAnswer]? }
        // With zero or less, Gitea would return all repositories on the server.
        guard account > 0 else { throw SignInError.signInAgain }
        return try await all("search", [.init(name: "uid", value: "\(account)"), .init(name: "sort", value: "alpha")]) { (a: Answer) in a.data }.map(RepoParts.init)
    }
    func repo(_ name: String) async throws -> RepoParts { RepoParts(try await fetch(name, as: RepoAnswer.self).0) }

    func boards(_ r: RepoParts) async throws -> [Board] {
        guard r.hasBoards else { return [] }
        let found = try await ifThere(r.name) {
            try await all("\(r.name)/projects", [.init(name: "state", value: "open")]) { (a: [BoardAnswer]?) in a }
        }
        return (found ?? []).map { Board($0, repo: r.name) }.sorted { $0.id < $1.id }
    }
    /// `sorting` is no good: On a board from a template it is 0 everywhere.
    func columns(_ b: Board) async throws -> [BoardColumn] {
        try await all("\(b.repo)/projects/\(b.id)/columns") { (a: [ColumnAnswer]?) in a }.map { BoardColumn($0, of: b) }
    }

    func cards(_ c: BoardColumn, pages: Int) async throws -> CardList {
        for _ in 1...3 {
            if let l = try await more(c, CardList(), upTo: max(pages, 1)) { return l }
        }
        throw FetchError.incomplete
    }
    func moreCards(_ c: BoardColumn, after l: CardList) async throws -> CardList {
        guard l.hasMore else { return l }
        if let m = try await more(c, l, upTo: l.pages + 1), !m.moved { return m }
        return try await cards(c, pages: l.pages + 1)
    }
    /// `nil` if the column got shorter meanwhile.
    private func more(_ c: BoardColumn, _ start: CardList, upTo pages: Int) async throws -> CardList? {
        var l = start
        while l.hasMore, l.pages < pages {
            let (page, total): ([IssueAnswer]?, Int?) = try await fetch("\(c.repo)/projects/\(c.board)/columns/\(c.id)/issues", [
                .init(name: "limit", value: "50"), .init(name: "page", value: "\(l.pages + 1)"),
            ])
            guard let next = l.adding((page ?? []).map(Card.init), total: total) else { return nil }
            l = next
        }
        return l
    }

    func issues(_ r: RepoParts) async throws -> [Card]? {
        guard r.hasIssues else { return nil }
        return try await ifThere(r.name) {
            try await all("\(r.name)/issues", [.init(name: "state", value: "open"), .init(name: "type", value: "issues")]) { (a: [IssueAnswer]?) in a }
        }?.map(Card.init)
    }
    func labels(_ repo: String) async throws -> [CardLabel] {
        try await all("\(repo)/labels") { (a: [LabelAnswer]?) in a }.map(CardLabel.init)
    }

    /// One search for each owner, because without one Gitea goes through all public repositories on the server. That still takes far fewer requests than asking
    /// for the boards of every repository and for the cards of every column.
    func reposWithBoard(_ repos: [RepoParts]) async throws -> Set<String> {
        struct Hit: Decodable, Identifiable, Sendable {
            struct OnBoard: Decodable, Sendable { let repoId: Int?, type: String?, isClosed: Bool? }
            struct Repo: Decodable, Sendable { let id: Int, fullName: String }
            let id: Int, projects: [OnBoard?]?, repository: Repo
            var onBoard: Bool { projects?.contains { $0?.type == "repository" && $0?.isClosed == false && $0?.repoId == repository.id } == true }
        }
        let asked = Set(repos.filter { $0.hasBoards && $0.openIssues > 0 }.map(\.name))
        var found = Set<String>()
        for owner in Set(asked.map { String($0.prefix { $0 != "/" }) }).sorted() where !owner.isEmpty {
            do {
                let hits = try await all("issues/search", [.init(name: "type", value: "issues"), .init(name: "state", value: "open"), .init(name: "owner", value: owner)]) { (a: [Hit]?) in a }
                found.formUnion(hits.filter(\.onBoard).map(\.repository.fullName))
            // The owner is gone by now.
            } catch FetchError.http(400) {}
        }
        return found.intersection(asked)
    }

    /// `nil`: This part of the repository is turned off, the user may not see it, or this Gitea does not know it. It says 403 or 404 for all of that.
    private func ifThere<T: Sendable>(_ repo: String, _ load: () async throws -> T) async throws -> T? {
        do { return try await load() } catch FetchError.http(403) {
            // The token lacks the scope. That says nothing about the repository.
            if await gap.seen { throw FetchError.http(403) }
            return nil
        } catch FetchError.http(404) {
            // The same comes if the repository itself is gone.
            _ = try await self.repo(repo)
            return nil
        }
    }
}

extension Session: BoardSource {
    /// All of this shares one gate, because the app asks for each column on its own.
    private func reading<T: Sendable>(_ work: @escaping @Sendable (Gitea) async throws -> T) async throws -> T {
        try await boardGate.pass { try await self.withGitea(work) }
    }
    public func allRepos() async throws -> [RepoParts] { try await reading { try await $0.allRepos() } }
    public func repo(_ name: String) async throws -> RepoParts { try await reading { try await $0.repo(name) } }
    public func boards(_ r: RepoParts) async throws -> [Board] { try await reading { try await $0.boards(r) } }
    public func columns(_ b: Board) async throws -> [BoardColumn] { try await reading { try await $0.columns(b) } }
    public func cards(_ c: BoardColumn, pages: Int) async throws -> CardList { try await reading { try await $0.cards(c, pages: pages) } }
    public func moreCards(_ c: BoardColumn, after l: CardList) async throws -> CardList { try await reading { try await $0.moreCards(c, after: l) } }
    public func issues(_ r: RepoParts) async throws -> [Card]? { try await reading { try await $0.issues(r) } }
    public func labels(_ repo: String) async throws -> [CardLabel] { try await reading { try await $0.labels(repo) } }
    public func reposWithBoard(_ repos: [RepoParts]) async throws -> Set<String> { try await reading { try await $0.reposWithBoard(repos) } }
}

// MARK: Sample

/// Invented boards and issues for the invented repositories, in a file of their own.
extension SampleSource: BoardSource {
    private struct BoardContents: Decodable {
        struct Column: Decodable { let id: Int, title: String, color: String?; var cards: [Int] }
        struct OneBoard: Decodable { let id: Int, title: String, numOpenIssues: Int, numClosedIssues: Int, columns: [Column] }
        struct Repo: Decodable { let about: RepoAnswer, boards: [OneBoard]; var issues: [IssueAnswer]; let labels: [LabelAnswer] }
        let repos: [String: Repo]
    }
    static var boardFile: URL { Bundle.module.url(forResource: "sample-boards", withExtension: "json")! }
    private func contents() throws -> [String: BoardContents.Repo] {
        try giteaDecoder().decode(BoardContents.self, from: Data(contentsOf: Self.boardFile)).repos
    }
    private func contents(_ repo: String) throws -> BoardContents.Repo {
        guard var r = try contents()[repo] else { throw FetchError.notInSample }
        let edited = edited.now
        for i in r.issues.indices {
            let id = "\(repo)#\(r.issues[i].number)", t = edited.texts[id]
            if let t { r.issues[i].body = t.text }
            r.issues[i].contentVersion = t?.version ?? 0
            if let l = edited.labels[id] { r.issues[i].labels = l }
        }
        return r
    }
    private func columns(_ repo: String, _ board: Board.ID) throws -> [BoardContents.Column] {
        guard let b = try contents(repo).boards.first(where: { $0.id == board }) else { throw FetchError.notInSample }
        let edited = edited.now.columns
        return b.columns.map { var c = $0; c.cards = edited[c.id] ?? c.cards; return c }
    }

    public func allRepos() async throws -> [RepoParts] { try contents().values.map { RepoParts($0.about) }.sorted { $0.name < $1.name } }
    public func repo(_ name: String) async throws -> RepoParts { RepoParts(try contents(name).about) }
    public func boards(_ r: RepoParts) async throws -> [Board] {
        try contents(r.name).boards.map { Board(repo: r.name, id: $0.id, title: $0.title, openIssues: $0.numOpenIssues, closedIssues: $0.numClosedIssues) }
    }
    public func columns(_ b: Board) async throws -> [BoardColumn] {
        try columns(b.repo, b.id).map { BoardColumn(repo: b.repo, board: b.id, id: $0.id, title: $0.title, color: hexColor($0.color)) }
    }
    public func cards(_ c: BoardColumn, pages _: Int) async throws -> CardList {
        guard let numbers = try columns(c.repo, c.board).first(where: { $0.id == c.id })?.cards else { throw FetchError.notInSample }
        let issues = try contents(c.repo).issues, cards = numbers.compactMap { n in issues.first { $0.number == n } }.map(Card.init)
        return CardList().adding(cards, total: cards.count) ?? CardList()
    }
    /// Everything is there from the start.
    public func moreCards(_: BoardColumn, after l: CardList) async throws -> CardList { l }
    public func issues(_ r: RepoParts) async throws -> [Card]? {
        r.hasIssues ? try contents(r.name).issues.map(Card.init).filter { !$0.isPull && $0.state == .open } : nil
    }
    public func labels(_ repo: String) async throws -> [CardLabel] { try contents(repo).labels.map(CardLabel.init) }
    public func reposWithBoard(_ repos: [RepoParts]) async throws -> Set<String> {
        Set(try repos.map(\.name).filter { name in
            let r = try contents(name), onBoard = Set(r.boards.flatMap(\.columns).flatMap(\.cards))
            return r.issues.map(Card.init).contains { onBoard.contains($0.number) && !$0.isPull && $0.state == .open }
        })
    }
}

/// Without a login there is nothing to consent to.
extension SampleSource: BoardEditor {
    public func tick(_ box: Checkbox, in c: Card, of repo: String, page _: any ConsentPage) async throws -> Card {
        try tick(box, "\(repo)#\(c.number)", shown: c.text, now: issue(repo, c.number))
        return try issue(repo, c.number)
    }
    private func issue(_ repo: String, _ number: Int) throws -> Card {
        guard let i = try contents(repo).issues.first(where: { $0.number == number }) else { throw FetchError.notInSample }
        return Card(i)
    }
    public func tick(_ box: Checkbox, in v: Pull, page _: any ConsentPage) async throws -> Pull {
        func now() throws -> Pull {
            guard let v = try overview().pulls.first(where: { $0.id == v.id }) else { throw FetchError.notInSample }
            return v
        }
        let p = try now().pr
        try tick(box, v.id, shown: v.pr.body ?? "", now: Card(id: p.number, number: p.number, title: p.title, text: p.body ?? "", labels: [], isPull: true, state: .open,
                                                              checklist: Checklist(p.body ?? ""), contentVersion: 0, url: p.htmlUrl, author: p.user.login, createdAt: p.createdAt))
        return try now()
    }
    private func tick(_ box: Checkbox, _ id: String, shown: String, now: Card) throws {
        guard now.text.utf8.elementsEqual(shown.utf8), let text = box.toggled(in: shown) else { throw EditError.textChanged(now) }
        edited.change { $0.texts[id] = (text, ($0.texts[id]?.version ?? 0) + 1) }
    }

    public func move(_ c: Card, from: BoardColumn, to: BoardColumn, _ place: CardPlace, pages _: [BoardColumn.ID: Int], page _: any ConsentPage) async throws -> [BoardColumn.ID: CardList] {
        let columns = try columns(to.repo, to.board)
        guard columns.contains(where: { $0.id == to.id }), columns.contains(where: { $0.cards.contains(c.number) }) else { throw EditError.boardChanged }
        edited.change { e in
            for column in columns {
                var cards = column.cards.filter { $0 != c.number }
                if column.id == to.id { cards.insert(c.number, at: place == .top ? 0 : cards.count) }
                e.columns[column.id] = cards
            }
        }
        var now = [to.id: try await cards(to)]
        if from.id != to.id { now[from.id] = try await cards(from) }
        return now
    }

    public func add(_ l: CardLabel, to c: Card, of repo: String, page _: any ConsentPage) async throws -> Card { try set(l, true, repo, c) }
    public func remove(_ l: CardLabel, from c: Card, of repo: String, page _: any ConsentPage) async throws -> Card { try set(l, false, repo, c) }
    private func set(_ l: CardLabel, _ on: Bool, _ repo: String, _ c: Card) throws -> Card {
        guard !c.isPull else { throw EditError.noLabelsOnPulls }
        let now = try issue(repo, c.number), all = try contents(repo).labels
        guard !on || all.contains(where: { $0.id == l.id }) else { throw EditError.labelGone(now) }
        // Here those with the same word before the "/" exclude each other. In Gitea each label has a switch for that.
        let scope = l.name.lastIndex(of: "/").map { l.name[...$0] }
        var ids = Set(now.labels.filter { $0.id != l.id && !(on && scope.map($0.name.hasPrefix) == true) }.map(\.id))
        if on { ids.insert(l.id) }
        edited.change { $0.labels["\(repo)#\(c.number)"] = all.filter { ids.contains($0.id) }.sorted { $0.name < $1.name } }
        return try issue(repo, c.number)
    }
    public func setUpEditing(page _: any ConsentPage) async throws {}
    public func forgetEditing(page _: any ConsentPage) async throws {}
}
