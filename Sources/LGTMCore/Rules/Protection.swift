import Foundation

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
        guard Glob.isPattern(ruleName) else { return ruleName.caseInsensitiveCompare(branch) == .orderedSame }
        // Gitea takes an incomplete pattern literally.
        return Glob(ruleName, separators: "/")?.matches(branch) ?? ruleName.unicodeScalars.elementsEqual(branch.unicodeScalars)
    }
}

public extension [BranchProtection] {
    /// Gitea already sends the rules in its own order, the first one that matches applies.
    func rule(for branch: String) -> BranchProtection { first { $0.isValid(for: branch) } ?? .unprotected }
}
