import Foundation

// What the rules and the loading read from Gitea. A new field may only be used in this folder, see `RuleGuardTests`.

public struct PullRequest: Decodable, Identifiable, Hashable, Sendable {
    public struct Label: Decodable, Hashable, Sendable { public let name: String }
    public struct User: Decodable, Hashable, Sendable { public let login: String }
    public struct Head: Decodable, Hashable, Sendable { public let sha: String; public let ref: String }
    /// The branch that is merged into. It decides which protection rule applies.
    public struct Base: Decodable, Hashable, Sendable { public let ref: String; var repo: Hit.Repo?
        /// The latest commit of this branch.
        var sha: String?
    }

    public let number: Int
    public let title: String
    public let body: String?
    public let htmlUrl: URL
    public let createdAt: Date
    public let updatedAt: Date
    public let draft: Bool?
    public let mergeable: Bool?
    let state: String?
    public let merged: Bool?
    public let mergedAt: Date?
    /// Missing if the account no longer exists.
    public let mergedBy: User?
    public let labels: [Label]?
    public let user: User
    public let head: Head
    public let base: Base

    /// Unique only within a repository, across repositories `Pull.id` applies.
    public var id: Int { number }
    var isOpen: Bool { merged != true && state != "closed" }
    func carries(_ names: Set<String>) -> Bool { (labels ?? []).contains { names.contains($0.name) } }
}

public struct Check: Decodable, Hashable, Identifiable, Sendable {
    /// Exists per commit and changes with every new report. The `context` is no good: Two workflows can have the same name.
    public let id: Int
    public let context: String
    public let status: String
    public let description: String?
    /// For Gitea Actions a path without the server, otherwise whatever the other service gives.
    public let targetUrl: String?

    public enum State: Int, Sendable { case red, open, green, skipped }
    public var state: State {
        switch status {
        case ForeignText.Status.success: .green
        case ForeignText.Status.skipped: .skipped
        case ForeignText.Status.failure, ForeignText.Status.error: .red
        // "warning" and anything unknown, too: never silently show it as green.
        default: .open
        }
    }
}

struct CombinedStatus: Decodable, Sendable { let statuses: [Check]? }

protocol RepoHit: Decodable, Identifiable, Sendable where ID == Int { var repository: Hit.Repo { get } }

/// A hit in the search for pull requests. Title and text are there before the pull request itself is loaded.
struct Hit: RepoHit {
    struct Repo: Decodable, Hashable, Sendable { let fullName: String }
    let id: Int
    let number: Int
    let title: String
    let body: String?
    let repository: Repo
    var state: String?
    var isOpen: Bool { state != "closed" }
}

/// A repository the user is involved in, and what they may do there.
struct RepoInfo: Decodable, Identifiable, Sendable {
    let id: Int
    let fullName: String
    /// Can be out of date in Gitea. Only used to decide whether a repository is listed in the settings.
    let openPrCounter: Int?
    struct Permissions: Decodable, Sendable { let admin: Bool?; let push: Bool? }
    let permissions: Permissions?
    var canMerge: Bool? { permissions.flatMap { $0.admin == true ? true : $0.push } }
}

public struct ChangedFile: Decodable, Hashable, Identifiable, Sendable {
    public let filename: String
    public let status: String
    public let additions: Int
    public let deletions: Int
    /// The old name if the pull request renames the file.
    var previousFilename: String?
    public var id: String { filename }
}

/// The words the rules go by. They are here and not with the others, because the comparison with the other language takes every word from this folder.
extension ForeignText {
    /// The state of a check.
    enum Status {
        static let success = "success", failure = "failure", error = "error", skipped = "skipped", pending = "pending", warning = "warning"
    }

    /// What someone says in a review.
    enum Review { static let approved = "APPROVED", changesRequested = "REQUEST_CHANGES" }
}

extension ForeignText.Renovate {
    /// The columns of the table in its pull requests.
    static let package = "Package", change = "Change", kind = "Update"
}
