import Foundation

/// What a repository has besides its pull requests.
public struct RepoParts: Identifiable, Hashable, Sendable {
    /// "owner/repo"
    public let name: String
    /// `false`: There is no board for certain, so nobody has to ask. Otherwise `BoardSource.boards` shows it.
    public let hasBoards: Bool
    /// `false`: turned off, or in another program.
    public let hasIssues: Bool
    /// Without pull requests.
    public let openIssues: Int
    public let archived: Bool
    public var id: String { name }
    public init(name: String, hasBoards: Bool, hasIssues: Bool, openIssues: Int, archived: Bool) {
        self.name = name; self.hasBoards = hasBoards; self.hasIssues = hasIssues; self.openIssues = openIssues; self.archived = archived
    }
}

/// An open board of a repository. Gitea calls it a project.
public struct Board: Identifiable, Hashable, Sendable {
    public let repo: String
    public let id: Int
    public let title: String
    /// How many cards are open and how many are done, pull requests included.
    public let openIssues: Int, closedIssues: Int
    public init(repo: String, id: Int, title: String, openIssues: Int, closedIssues: Int) {
        self.repo = repo; self.id = id; self.title = title; self.openIssues = openIssues; self.closedIssues = closedIssues
    }
}

public extension [Board] {
    /// The one that was open last, otherwise the oldest.
    func choice(last: Board.ID?) -> Board? { first { $0.id == last } ?? self.min { $0.id < $1.id } }
}

public struct BoardColumn: Identifiable, Hashable, Sendable {
    public let repo: String, board: Board.ID
    public let id: Int
    public let title: String
    /// Six hex digits.
    public let color: String?
    public init(repo: String, board: Board.ID, id: Int, title: String, color: String?) {
        self.repo = repo; self.board = board; self.id = id; self.title = title; self.color = color
    }
}

public struct CardLabel: Identifiable, Hashable, Sendable {
    public let id: Int
    public let name: String
    /// Six hex digits.
    public let color: String?
    public init(id: Int, name: String, color: String?) { self.id = id; self.name = name; self.color = color }
}

/// An issue or a pull request, on a board or in the list of issues.
public struct Card: Identifiable, Hashable, Sendable {
    public enum State: Hashable, Sendable { case open, closed, merged }
    /// Unique on the server, unlike `number`.
    public let id: Int
    public let number: Int
    public let title: String
    /// Markdown.
    public let text: String
    public let labels: [CardLabel]
    public let isPull: Bool
    /// Gitea leaves a card in its column when it is done.
    public let state: State
    public let checklist: Checklist?
    public let url: URL?
    public let author: String?
    public let createdAt: Date?
}

/// How far the checkboxes in a text are.
public struct Checklist: Hashable, Sendable {
    public let done: Int, total: Int
    public init(done: Int, total: Int) { self.done = done; self.total = total }

    /// `nil`: There are none. Counts what the app shows as a checkbox.
    init?(_ text: String) {
        // Most texts have none, and taking a long one apart takes a while.
        guard text.contains(/\[[ xX]\]\s/) else { return nil }
        let boxes = Self.boxes(Block.parse(text, .init(more: "", image: "")))
        guard !boxes.isEmpty else { return nil }
        self.init(done: boxes.count { $0 }, total: boxes.count)
    }
    private static func boxes(_ blocks: [Block]) -> [Bool] {
        blocks.flatMap { b -> [Bool] in
            switch b {
            case .item(_, _, .checkbox(let done)): [done]
            case .quote(let inner), .details(_, let inner): boxes(inner)
            default: []
            }
        }
    }
}

/// The cards of a column that are loaded so far, from the top.
public struct CardList: Hashable, Sendable {
    public private(set) var cards: [Card] = []
    /// How many the column has.
    public var total: Int { max(counted ?? 0, cards.count) }
    public private(set) var hasMore = true
    /// To load just as much again, see `BoardSource.cards`.
    public private(set) var pages = 0
    /// As Gitea says. `nil`: It does not.
    private var counted: Int?
    /// Including those that came twice.
    private var received = 0
    /// A card came twice, so the column has moved while paging.
    var moved: Bool { received > cards.count }

    init() {}
    /// Together with the next page. `nil`: The column got shorter meanwhile, so a card has slipped to a page that was already read.
    func adding(_ page: [Card], total: Int?) -> CardList? {
        if let total, let counted, total < counted { return nil }
        var l = self
        l.cards = (cards + page).unique()
        l.received += page.count
        l.counted = total ?? counted
        l.pages += 1
        l.hasMore = !page.isEmpty && l.received < total ?? .max
        return l
    }
}

/// `nil` if it is not a color. Gitea writes "#" in front of it for columns, but not for labels.
func hexColor(_ s: String?) -> String? {
    guard let s, let m = s.wholeMatch(of: /#?([0-9A-Fa-f]{6})/) else { return nil }
    return m.1.lowercased()
}
