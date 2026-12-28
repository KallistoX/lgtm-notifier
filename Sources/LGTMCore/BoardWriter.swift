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
    /// The connection broke and the text is still the old one.
    case notSaved
    /// The connection broke and Gitea does not answer any more, or it is saved but could not be read again. Loading shows it.
    case unclear
    /// The consent to editing. One stays signed in as before.
    case consent(SignInError)
    public var kind: ErrorKind { .edit(self) }
}

/// Changes issues. Separate from `BoardSource`, which only reads.
///
/// The first time, `page` shows Gitea's "Authorize" page. Whoever closes it stays signed in, and nothing has changed: That throws `SignInError.canceled` or
/// what the page throws. Errors are those of `EditError`, and those of `FetchError` if nothing was changed.
public protocol BoardEditor: Sendable {
    /// Ticks a checkbox in the text that is on the screen, or takes the tick away. `box` comes from `Block.parse` with this text. The answer is the issue as
    /// it is in Gitea now.
    func tick(_ box: Checkbox, in c: Card, of repo: String, page: any ConsentPage) async throws -> Card
    /// The same in the text of a pull request.
    func tick(_ box: Checkbox, in v: Pull, page: any ConsentPage) async throws -> Pull
    /// Asks for the consent right away instead of at the first change. Does not show the page if it was already given, on any device.
    func setUpEditing(page: any ConsentPage) async throws
    /// Signs in again, only for reading. Counts on every device. Does not show the page if the login can only read anyway.
    func forgetEditing(page: any ConsentPage) async throws
}

/// Can only change one checkbox in the text of an issue or a pull request, and only in the text that someone has seen.
struct BoardWriter: Sendable {
    enum Answer: Sendable { case saved(Card), scopeMissing }
    private struct Order: Encodable {
        let body: String, version: Int
        enum CodingKeys: String, CodingKey { case body, version = "content_version" }
    }
    /// Reads, and knows server and token.
    let gitea: Gitea

    /// For Gitea a pull request is an issue as well.
    func tick(_ box: Checkbox, _ repo: String, _ number: Int, shown: String) async throws -> Answer {
        guard Self.isName(repo) else { throw FetchError.unreadable }
        let current = try await gitea.issue(repo, number)
        // Byte by byte: For Swift, texts are also equal if they only look the same.
        guard Self.same(current.text, shown), let wanted = box.toggled(in: shown) else { throw EditError.textChanged(current) }
        guard let version = current.contentVersion else { throw EditError.notSupported }

        var a = URLRequest(url: gitea.base.appending(path: "api/v1/repos/\(repo)/issues/\(number)"))
        a.httpMethod = "PATCH"
        a.setValue("token \(gitea.token)", forHTTPHeaderField: "Authorization")
        a.setValue("application/json", forHTTPHeaderField: "Content-Type")
        a.httpBody = try JSONEncoder().encode(Order(body: wanted, version: version))
        let h: HTTPURLResponse, data: Data
        do { (h, data) = try await gitea.network.fetch(a) } catch let e as URLError where e.neverArrived { throw e }
        catch { return try await look(repo, number, old: shown, wanted: wanted) }
        switch h.statusCode {
        case 200..<300:
            if let i = try? giteaDecoder().decode(IssueAnswer.self, from: data), case let c = Card(i), Self.same(c.text, wanted) { return .saved(c) }
            return try await look(repo, number, old: shown, wanted: wanted)
        // Expired, moved or gone.
        case 300..<400, 401, 404: throw FetchError.http(h.statusCode)
        case 423: throw EditError.archived
        case 400..<500:
            struct Refusal: Decodable { let message: String? }
            let message = (try? JSONDecoder().decode(Refusal.self, from: data))?.message ?? ""
            if h.statusCode == 403 { if ScopeRefusal(message) != nil { return .scopeMissing } else { throw EditError.notAllowed } }
            // Someone else may have been faster. The text shows that, no matter how Gitea words it.
            if let c = try? await gitea.issue(repo, number), !Self.same(c.text, shown) { throw EditError.textChanged(c) }
            throw EditError.refused(message.isEmpty ? "HTTP \(h.statusCode)" : String(message.prefix(300)))
        // It may be saved even behind a 502.
        default: return try await look(repo, number, old: shown, wanted: wanted)
        }
    }

    /// After an unclear answer, what is in Gitea counts. The change is never repeated.
    private func look(_ repo: String, _ number: Int, old: String, wanted: String) async throws -> Answer {
        var error = EditError.unclear
        for round in 0..<3 {
            if round > 0 { try? await Task.sleep(for: gitea.pause) }
            guard let c = try? await gitea.issue(repo, number) else { continue }
            if Self.same(c.text, wanted) { return .saved(c) }
            guard Self.same(c.text, old) else { throw EditError.textChanged(c) }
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
        try await tick(box, repo, c.number, shown: c.text, page)
    }
    public func tick(_ box: Checkbox, in v: Pull, page: any ConsentPage) async throws -> Pull {
        _ = try await tick(box, v.repo, v.pr.number, shown: v.pr.body ?? "", page)
        do { return try await refresh(v) } catch let e as SignInError { throw e } catch {
            try Task.checkCancellation()
            throw EditError.unclear
        }
    }

    /// Nothing remembers whether the login may write, because every device can change that. Gitea says so, and then the page comes up once.
    private func tick(_ box: Checkbox, _ repo: String, _ number: Int, shown: String, _ page: any ConsentPage) async throws -> Card {
        for first in [true, false] {
            let answer = try await boardGate.pass {
                try await self.withGitea { try await BoardWriter(gitea: $0).tick(box, repo, number, shown: shown) }
            }
            if case .saved(let c) = answer { return c }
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
