import Foundation

// Only the fields of the Gitea API that the app reads. Those that decide something are in `Rules/`.

extension Check {
    init(context: String, status: String, description: String?) { self.init(id: 0, context: context, status: status, description: description, targetUrl: nil) }
}

public struct Commit: Decodable, Hashable, Identifiable, Sendable {
    struct Content: Decodable, Hashable, Sendable {
        /// The app does not read the email address.
        struct Person: Decodable, Hashable, Sendable { let name: String; let date: Date }
        let message: String
        let author: Person
    }
    struct Parent: Decodable, Hashable, Sendable { let sha: String }
    public let sha: String
    let commit: Content
    let parents: [Parent]?

    public var id: String { sha }
    public var short: String { String(sha.prefix(10)) }
    public var author: String { commit.author.name }
    public var date: Date { commit.author.date }
    public var isMerge: Bool { (parents ?? []).count > 1 }
    private var parts: [Substring] { commit.message.split(maxSplits: 1, omittingEmptySubsequences: false, whereSeparator: \.isNewline) }
    public var title: String { parts.first.map(String.init) ?? "" }
    /// Paragraphs that were wrapped by hand flow again, lists and short lines stay.
    public var text: String {
        guard parts.count > 1 else { return "" }
        return parts[1].trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: #"(?<=[^\n]{50})\n(?=\p{L})"#, with: " ", options: .regularExpression)
    }
}
