import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum EditError: CoreError {
    /// The text in Gitea is no longer the one that someone has seen, and nothing of it was overwritten. With the issue as it is now. For a pull request, only
    /// text, title and number are certain to be there.
    case textChanged(Card)
    /// This Gitea does not count the changes of a text, so nobody would notice that someone else was faster.
    case notSupported
    /// The user may not write in this repository.
    case notAllowed
    case archived
    /// The reason as Gitea sends it.
    case refused(String)
    /// Gitea has closed the board. Nobody can move anything there.
    case boardClosed
    /// The card, its column or the whole board is gone. Loading shows what is there now.
    case boardChanged
    /// The repository no longer has this label, so nothing happened. With the issue as it is now.
    case labelGone(Card)
    /// At a pull request a label can start something, for example a merge without anyone.
    case noLabelsOnPulls
    /// The connection broke, and the change is not in Gitea.
    case notSaved
    /// The connection broke and Gitea does not answer any more, or it is saved but could not be read again. Loading shows it.
    case unclear
    /// The consent to editing. One stays signed in as before.
    case consent(SignInError)
    public var kind: ErrorKind { .edit(self) }
}

public enum CardPlace: Hashable, Sendable { case top, bottom }

/// Changes issues and boards. Separate from `BoardSource`, which only reads.
///
/// The first time, `page` shows Gitea's "Authorize" page. Once is enough for everything here. Whoever closes it stays signed in, and nothing has changed: That
/// throws `SignInError.canceled` or what the page throws. Errors are those of `EditError`, and those of `FetchError` if nothing was changed.
public protocol BoardEditor: Sendable {
    /// Ticks a checkbox in the text that is on the screen, or takes the tick away. `box` comes from `Block.parse` with this text. The answer is the issue as
    /// it is in Gitea now.
    func tick(_ box: Checkbox, in c: Card, of repo: String, page: any ConsentPage) async throws -> Card
    /// The same in the text of a pull request.
    func tick(_ box: Checkbox, in v: Pull, page: any ConsentPage) async throws -> Pull
    /// Puts a card at the top or the bottom of a column, which may be the one it is in. `pages`: how much of each column is loaded, by its id. The answer is
    /// what is in both columns now, or in the one. If someone else moved the card right after, it can be elsewhere.
    func move(_ c: Card, from: BoardColumn, to: BoardColumn, _ place: CardPlace, pages: [BoardColumn.ID: Int], page: any ConsentPage) async throws -> [BoardColumn.ID: CardList]
    /// Puts a label on an issue, never on a pull request. `l` comes from `BoardSource.labels`. If labels exclude each other, Gitea takes the other one away. The
    /// answer is the issue as it is in Gitea now.
    func add(_ l: CardLabel, to c: Card, of repo: String, page: any ConsentPage) async throws -> Card
    func remove(_ l: CardLabel, from c: Card, of repo: String, page: any ConsentPage) async throws -> Card
    /// Asks for the consent right away instead of at the first change. Does not show the page if it was already given, on any device.
    func setUpEditing(page: any ConsentPage) async throws
    /// Signs in again, only for reading. Counts on every device. Does not show the page if the login can only read anyway.
    func forgetEditing(page: any ConsentPage) async throws
}

/// Can do exactly four things: change one checkbox in the text that someone has seen, move a card, put a label on an issue and take one away.
struct BoardWriter: Sendable {
    enum Answer<T: Sendable>: Sendable { case saved(T), scopeMissing }
    private struct NewText: Encodable {
        let body: String, version: Int
        enum CodingKeys: String, CodingKey { case body, version = "content_version" }
    }
    private struct Move: Encodable {
        let column: Int, sorting: Int?
        enum CodingKeys: String, CodingKey { case column = "column_id", sorting }
    }
    private struct NewLabels: Encodable { let labels: [Int] }
    /// Reads, and knows server and token.
    let gitea: Gitea

    /// For Gitea a pull request is an issue as well.
    func tick(_ box: Checkbox, _ repo: String, _ number: Int, shown: String) async throws -> Answer<Card> {
        guard Self.isName(repo) else { throw FetchError.unreadable }
        let current = try await gitea.issue(repo, number)
        // Byte by byte: For Swift, texts are also equal if they only look the same.
        guard Self.same(current.text, shown), let wanted = box.toggled(in: shown) else { throw EditError.textChanged(current) }
        guard let version = current.contentVersion else { throw EditError.notSupported }

        switch try await send("PATCH", repo, "issues/\(number)", NewText(body: wanted, version: version)) {
        case .scopeMissing: return .scopeMissing
        case .done(let data):
            if let i = try? giteaDecoder().decode(IssueAnswer.self, from: data), case let c = Card(i), Self.same(c.text, wanted) { return .saved(c) }
        case .refused(404, _): throw FetchError.http(404)
        case .refused(let code, let message):
            // Someone else may have been faster. The text shows that, no matter how Gitea words it.
            if let c = try? await gitea.issue(repo, number), !Self.same(c.text, shown) { throw EditError.textChanged(c) }
            throw Self.refusal(code, message)
        case .unclear: break
        }
        return .saved(try await look { try await gitea.issue(repo, number) } saved: { c in
            if Self.same(c.text, wanted) { return true }
            guard Self.same(c.text, shown) else { throw EditError.textChanged(c) }
            return false
        })
    }

    /// `sorting`: The smallest number in a column is at the top. `nil`: to the bottom.
    func move(_ card: Card.ID, from: BoardColumn, to: BoardColumn, sorting: Int?, pages: [BoardColumn.ID: Int]) async throws -> Answer<[BoardColumn.ID: CardList]> {
        guard Self.isName(to.repo) else { throw FetchError.unreadable }
        var unclear = false
        switch try await send("POST", to.repo, "projects/\(to.board)/issues/\(card)/move", Move(column: to.id, sorting: sorting)) {
        case .scopeMissing: return .scopeMissing
        case .done: break
        case .refused(403, _): throw EditError.boardClosed
        case .refused(404, _), .refused(422, _): throw EditError.boardChanged
        case .refused(let code, let message): throw Self.refusal(code, message)
        case .unclear: unclear = true
        }
        // Whether it is at the bottom only shows with the whole column.
        let there = unclear && sorting == nil ? Int.max : pages[to.id] ?? 1
        return .saved(try await look {
            async let new = gitea.cards(to, pages: there)
            guard from.id != to.id else { return [to.id: try await new] }
            async let old = gitea.cards(from, pages: pages[from.id] ?? 1)
            return [to.id: try await new, from.id: try await old]
        } saved: { lists in
            // After a clear yes, what is there now counts, even if someone else was here in between.
            guard unclear, let cards = lists[to.id]?.cards else { return true }
            if from.id != to.id { return cards.contains { $0.id == card } }
            return (sorting == nil ? cards.last : cards.first)?.id == card
        })
    }

    func set(_ label: CardLabel.ID, _ on: Bool, _ repo: String, _ c: Card) async throws -> Answer<Card> {
        guard !c.isPull else { throw EditError.noLabelsOnPulls }
        guard Self.isName(repo) else { throw FetchError.unreadable }
        func has(_ c: Card) -> Bool { c.labels.contains { $0.id == label } }
        let path = "issues/\(c.number)/labels"
        var unclear = false, ignored = false
        switch on ? try await send("POST", repo, path, NewLabels(labels: [label])) : try await send("DELETE", repo, "\(path)/\(label)") {
        case .scopeMissing: return .scopeMissing
        // Gitea also says yes to a label it does not know, and does nothing. Its answer lists what the issue has afterwards.
        case .done(let data): if on { ignored = (try? giteaDecoder().decode([LabelAnswer].self, from: data))?.contains { $0.id == label } != true }
        case .refused(404, _):
            // The label is gone from the repository, and with that from the issue. Or the issue is gone.
            let now = try await gitea.issue(repo, c.number)
            if !on, !has(now) { return .saved(now) }
            throw FetchError.http(404)
        case .refused(let code, let message): throw Self.refusal(code, message)
        case .unclear: unclear = true
        }
        let now = try await look { try await gitea.issue(repo, c.number) } saved: { !unclear || has($0) == on }
        if ignored, !has(now) { throw EditError.labelGone(now) }
        return .saved(now)
    }

    // MARK: One request

    private enum Reply { case done(Data), scopeMissing, refused(Int, String), unclear }
    private func send(_ method: String, _ repo: String, _ path: String, _ body: (any Encodable)? = nil) async throws -> Reply {
        var a = URLRequest(url: gitea.base.appending(path: "api/v1/repos/\(repo)/\(path)"))
        a.httpMethod = method
        a.setValue("token \(gitea.token)", forHTTPHeaderField: "Authorization")
        if let body {
            a.setValue("application/json", forHTTPHeaderField: "Content-Type")
            a.httpBody = try JSONEncoder().encode(body)
        }
        let h: HTTPURLResponse, data: Data
        do { (h, data) = try await gitea.network.fetch(a) } catch let e as URLError where e.neverArrived { throw e } catch { return .unclear }
        switch h.statusCode {
        case 200..<300: return .done(data)
        // Expired or moved.
        case 300..<400, 401: throw FetchError.http(h.statusCode)
        case 423: throw EditError.archived
        case 400..<500:
            struct Refusal: Decodable { let message: String? }
            let message = (try? JSONDecoder().decode(Refusal.self, from: data))?.message ?? ""
            guard h.statusCode == 403 else { return .refused(h.statusCode, message) }
            // Three reasons: the token, the board or the person.
            if ScopeRefusal(message) != nil { return .scopeMissing }
            guard message.contains(ForeignText.Gitea.boardClosed) else { throw EditError.notAllowed }
            return .refused(403, message)
        // It may be saved even behind a 502.
        default: return .unclear
        }
    }
    private static func refusal(_ code: Int, _ message: String) -> EditError { .refused(message.isEmpty ? "HTTP \(code)" : String(message.prefix(300))) }

    /// Afterwards, what is in Gitea counts. The change is never repeated.
    private func look<T: Sendable>(_ read: () async throws -> T, saved: (T) throws -> Bool) async throws -> T {
        var error = EditError.unclear
        for round in 0..<3 {
            if round > 0 { try? await Task.sleep(for: gitea.pause) }
            guard let now = try? await read() else { continue }
            if try saved(now) { return now }
            // It may still be on its way.
            error = .notSaved
        }
        throw error
    }

    private static func same(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }
    /// "owner/repo" and nothing that leads elsewhere.
    private static func isName(_ repo: String) -> Bool {
        let parts = repo.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count == 2 && parts.allSatisfy { $0 != "." && $0 != ".." && $0.wholeMatch(of: /[A-Za-z0-9._-]+/) != nil }
    }
}

extension Gitea {
    /// Also a pull request, but then only what it has in common with an issue.
    func issue(_ repo: String, _ number: Int) async throws -> Card { Card(try await fetch("\(repo)/issues/\(number)", as: IssueAnswer.self).0) }
}

extension Session: BoardEditor {
    public func tick(_ box: Checkbox, in c: Card, of repo: String, page: any ConsentPage) async throws -> Card {
        try await edit(page) { try await $0.tick(box, repo, c.number, shown: c.text) }
    }
    public func tick(_ box: Checkbox, in v: Pull, page: any ConsentPage) async throws -> Pull {
        _ = try await edit(page) { try await $0.tick(box, v.repo, v.pr.number, shown: v.pr.body ?? "") }
        do { return try await refresh(v) } catch let e as SignInError { throw e } catch {
            try Task.checkCancellation()
            throw EditError.unclear
        }
    }

    public func move(_ c: Card, from: BoardColumn, to: BoardColumn, _ place: CardPlace, pages: [BoardColumn.ID: Int], page: any ConsentPage) async throws -> [BoardColumn.ID: CardList] {
        let sorting = place == .top ? nextTop() : nil
        return try await edit(page) { try await $0.move(c.id, from: from, to: to, sorting: sorting, pages: pages) }
    }
    public func add(_ l: CardLabel, to c: Card, of repo: String, page: any ConsentPage) async throws -> Card { try await edit(page) { try await $0.set(l.id, true, repo, c) } }
    public func remove(_ l: CardLabel, from c: Card, of repo: String, page: any ConsentPage) async throws -> Card { try await edit(page) { try await $0.set(l.id, false, repo, c) } }

    /// Nothing remembers whether the login may write, because every device can change that. Gitea says so, and then the page comes up once.
    private func edit<T: Sendable>(_ page: any ConsentPage, _ change: @escaping @Sendable (BoardWriter) async throws -> BoardWriter.Answer<T>) async throws -> T {
        for first in [true, false] {
            let answer = try await boardGate.pass { try await self.withGitea { try await change(BoardWriter(gitea: $0)) } }
            if case .saved(let now) = answer { return now }
            if first { try await consent(editing: true, page) }
        }
        throw EditError.consent(.missingScopes)
    }

    public func setUpEditing(page: any ConsentPage) async throws {
        if try await mayEdit() != true { try await consent(editing: true, page) }
    }
    public func forgetEditing(page: any ConsentPage) async throws {
        if try await mayEdit() != false { try await consent(editing: false, page) }
    }
    private func consent(editing: Bool, _ page: any ConsentPage) async throws {
        do { try await consentAgain(editing: editing, page: page) }
        catch let e as SignInError where e != .canceled { throw EditError.consent(e) }
    }
}
