import Foundation

// Only the fields of the Gitea API that the app reads.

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
    /// Title without the prefix of a conventional commit: "chore(deps): update x" -> "update x"
    public var shortTitle: String { withoutPrefix(title) }
    var isOpen: Bool { merged != true && state != "closed" }
    func carries(_ names: Set<String>) -> Bool { (labels ?? []).contains { names.contains($0.name) } }
}

func withoutPrefix(_ title: String) -> String {
    title.replacingOccurrences(of: #"^[a-z]+(\([^)]*\))?!?: +"#, with: "", options: .regularExpression)
}

public struct Check: Decodable, Hashable, Identifiable, Sendable {
    /// Exists per commit and changes with every new report. The `context` is no good: Two workflows can have the same name.
    public let id: Int
    public let context: String
    public let status: String
    public let description: String?
    /// For Gitea Actions a path without the server, otherwise whatever the other service gives.
    public let targetUrl: String?

    public init(id: Int = 0, context: String, status: String, description: String?, targetUrl: String? = nil) {
        self.id = id; self.context = context; self.status = status; self.description = description; self.targetUrl = targetUrl
    }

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
    /// "build / config (pull_request)" -> "build / config"
    public var name: String { context.replacingOccurrences(of: #" \([a-z_]+\)$"#, with: "", options: .regularExpression) }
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

/// A review of a pull request.
public struct Review: Decodable, Hashable, Identifiable, Sendable {
    public let id: Int
    let state: String
    let official: Bool?, stale: Bool?, dismissed: Bool?
    /// Only the latest opinion of someone who matters to the rule. Gitea decides which one that is.
    private var counts: Bool { official == true && dismissed != true }
    var approves: Bool { counts && state == ForeignText.Review.approved }
    var requestsChanges: Bool { counts && state == ForeignText.Review.changesRequested }
}

/// A branch the way everyone who sees the repository may read it. If a field is missing, none of it counts.
struct Branch: Decodable, Sendable {
    let protected: Bool
    let requiredApprovals: Int
    let enableStatusCheck: Bool
    let statusCheckContexts: [String]?
    /// Whether the user may merge here, also according to the list in the rule.
    let userCanMerge: Bool
    struct Commit: Decodable, Sendable { let id: String }
    /// The latest one.
    var commit: Commit?
    /// Gitea does not mention protected files and some other things here (28.5.0).
    var protection: BranchProtection {
        BranchProtection(enableStatusCheck: enableStatusCheck, statusCheckContexts: statusCheckContexts, requiredApprovals: requiredApprovals,
                     userCanMerge: userCanMerge, fromBranchOnly: protected)
    }
}

/// A protection rule. Compared the way Gitea 28.4.0 does it (`protected_branch.go`, `commit_status.go`).
public struct BranchProtection: Decodable, Hashable, Sendable {
    public let ruleName: String?
    public let enableStatusCheck: Bool?
    public let statusCheckContexts: [String]?
    public let protectedFilePatterns: String?
    /// Forbids bypassing the rule even to those who administer the repository.
    let blockAdminMergeOverride: Bool?
    let requiredApprovals: Int?
    let ignoreStaleApprovals: Bool?
    let blockOnRejectedReviews: Bool?
    /// Only those on a list may merge. Only `Branch` says whether the user is one of them.
    let enableMergeWhitelist: Bool?
    /// Only known from `Branch`.
    var userCanMerge: Bool?
    /// The rule exists, but only what `Branch` says about it could be read.
    let fromBranchOnly: Bool?

    /// No protection: It is known that no rule applies. Protection that cannot be read is `nil` instead.
    public static let unprotected = BranchProtection()

    public init(ruleName: String? = nil, enableStatusCheck: Bool? = nil, statusCheckContexts: [String]? = nil,
                protectedFilePatterns: String? = nil, blockAdminMergeOverride: Bool? = nil, requiredApprovals: Int? = nil,
                ignoreStaleApprovals: Bool? = nil, blockOnRejectedReviews: Bool? = nil, enableMergeWhitelist: Bool? = nil,
                userCanMerge: Bool? = nil, fromBranchOnly: Bool? = nil) {
        self.ruleName = ruleName
        self.enableStatusCheck = enableStatusCheck
        self.statusCheckContexts = statusCheckContexts
        self.protectedFilePatterns = protectedFilePatterns
        self.blockAdminMergeOverride = blockAdminMergeOverride
        self.requiredApprovals = requiredApprovals
        self.ignoreStaleApprovals = ignoreStaleApprovals
        self.blockOnRejectedReviews = blockOnRejectedReviews
        self.enableMergeWhitelist = enableMergeWhitelist
        self.userCanMerge = userCanMerge
        self.fromBranchOnly = fromBranchOnly
    }

    public var requiresChecks: Bool { enableStatusCheck == true }
    public var required: [String] { requiresChecks ? statusCheckContexts ?? [] : [] }
    private var filePatterns: [String] {
        (protectedFilePatterns ?? "").lowercased().split(separator: ";")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
    /// If Gitea does not say anything about it, it counts as forbidden.
    var allowsOverride: Bool { blockAdminMergeOverride == false }
    public var knowsFiles: Bool { !filePatterns.isEmpty }
    /// There may be protected files, but which ones could not be read.
    var filesUnknown: Bool { fromBranchOnly == true }
    var approvals: Int { max(0, requiredApprovals ?? 0) }
    /// Unless the rule says that stale approvals expire, they count.
    func missingApprovals(_ p: [Review]) -> Int { max(0, approvals - p.count { $0.approves && !(ignoreStaleApprovals == true && $0.stale == true) }) }
    /// If it cannot be read whether requested changes block, they do.
    func isRejected(_ p: [Review]) -> Bool { blockOnRejectedReviews != false && p.contains(where: \.requestsChanges) }
    /// Whoever renames a protected file changes it, too.
    func protects(_ d: ChangedFile) -> Bool { protects(d.filename) || d.previousFilename.map(protects) ?? false }
    public func protects(_ path: String) -> Bool {
        filePatterns.contains { Glob.matches(path.lowercased(), $0, separators: "./") }
    }

    func isValid(for branch: String) -> Bool {
        guard let ruleName else { return false }
        return Glob.isPattern(ruleName) ? Glob.matches(branch, ruleName, separators: "/")
            : ruleName.caseInsensitiveCompare(branch) == .orderedSame
    }
}

public extension [BranchProtection] {
    /// Gitea already sends the rules in its own order, the first one that matches applies.
    func rule(for branch: String) -> BranchProtection { first { $0.isValid(for: branch) } ?? .unprotected }
}

/// Glob like in Gitea (`modules/glob`): `*` and `?` stop at the separators, `**` does not.
enum Glob {
    static func isPattern(_ s: String) -> Bool { s.contains { #"*?\[]{}"#.contains($0) } }

    static func matches(_ text: String, _ pattern: String, separators: String = "") -> Bool {
        guard !pattern.isEmpty, let re = regex(pattern, separators) else { return false }
        return text.range(of: re, options: .regularExpression) != nil
    }

    /// `nil` if the pattern is incomplete.
    private static func regex(_ pattern: String, _ separators: String) -> String? {
        func literal(_ c: Character) -> String { NSRegularExpression.escapedPattern(for: String(c)) }
        let one = separators.isEmpty ? "." : "[^\(separators)]"
        var re = "", rest = Substring(pattern), braces = 0
        while let c = rest.popFirst() {
            switch c {
            case "*" where rest.first == "*": rest.removeFirst(); re += ".*"
            case "*": re += one + "*"
            case "?": re += one
            case "\\":
                guard let n = rest.popFirst() else { return nil }
                re += literal(n)
            case "[":
                guard let end = rest.firstIndex(of: "]") else { return nil }
                let set = rest[..<end]
                re += "[" + (set.hasPrefix("!") ? "^" + set.dropFirst() : set) + "]"
                rest = rest[rest.index(after: end)...]
            case "{": braces += 1; re += "(?:"
            case "}" where braces > 0: braces -= 1; re += ")"
            case "," where braces > 0: re += "|"
            default: re += literal(c)
            }
        }
        return braces == 0 ? #"\A(?:"# + re + #")\z"# : nil
    }
}
