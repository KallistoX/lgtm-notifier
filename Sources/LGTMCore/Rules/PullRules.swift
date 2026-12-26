import Foundation

public enum PullGroup: Int, CaseIterable, Sendable { case waitingForYou, needsWork, waitingForChecks, scheduled, automatic }

/// A pull request with everything that is needed to decide where it belongs.
public struct Pull: Identifiable, Hashable, Sendable {
    /// "owner/repo"
    public let repo: String
    public let pr: PullRequest
    public let checks: [Check]
    /// `nil`: not loaded yet, because it is not needed to decide where the pull request belongs.
    public let files: [ChangedFile]?
    /// `nil` if the rules could not be read, and `.unprotected` if none applies.
    let protection: BranchProtection?
    /// Required checks that have not reported anything for this head yet.
    public let missingRequired: [String]
    /// Then only those who administer the repository can merge the pull request, and only by overriding. A rule can forbid even that (Gitea 28.4.0).
    public let protectedFiles: [ChangedFile]
    public var changesProtected: Bool { !protectedFiles.isEmpty }
    /// There was no way to find out whether the pull request changes protected files. If so, Gitea may refuse to merge it.
    public var filesUnknown: Bool { protection?.filesUnknown ?? false }
    /// How many more approvals the rule demands.
    let missingApprovals: Int
    let changesRequested: Bool
    /// What Renovate updates, from the table in its text.
    public let bumps: [VersionBump]
    /// Became unmergeable only just now: Then Gitea is usually still checking. Only set by `PullWatch`.
    var stillChecking = false

    /// The number of the pull request alone exists in every repository.
    public var id: String { "\(repo)#\(pr.number)" }

    /// `reviews` are only needed if the rule demands approvals.
    public init(repo: String, pr: PullRequest, checks: [Check], files: [ChangedFile]?, protection: BranchProtection?, reviews: [Review] = []) {
        self.repo = repo
        self.pr = pr
        self.checks = checks.sorted { ($0.state.rawValue, $0.name) < ($1.state.rawValue, $1.name) }
        self.files = files
        self.protection = protection
        bumps = VersionBump.parse(pr.body ?? "")
        missingRequired = (protection?.required ?? []).filter { pattern in
            !checks.contains { Glob.matches($0.context, pattern) }
        }
        missingApprovals = protection?.missingApprovals(reviews) ?? 0
        changesRequested = protection?.isRejected(reviews) ?? false
        protectedFiles = (files ?? []).filter { protection?.protects($0) == true }
    }

    /// Then the app does not know which checks are required.
    public var protectionUnknown: Bool { protection == nil }
    private var requiresChecks: Bool { protection?.requiresChecks == true }

    public var redChecks: [Check] { checks.filter { $0.state == .red } }
    public var openChecks: [Check] { checks.filter { $0.state == .open } }

    /// After the merge `draft` and `mergeable` no longer mean anything.
    var isMerged: Bool { pr.merged == true }
    var isDraft: Bool { pr.draft == true && !isMerged }
    /// `mergeable` is also false for drafts, and while Gitea is checking again after a merge.
    public var conflict: Bool { pr.mergeable == false && !isDraft && !isMerged }
    /// If the rule demands checks without naming them, Gitea refuses a pull request that has none at all.
    var requiredPending: Bool { !missingRequired.isEmpty || (requiresChecks && checks.isEmpty) }

    var notAllowed: Bool { protection?.userCanMerge == false }
    /// It is not the checks, but it still cannot be merged yet.
    private var isBlocked: Bool { missingApprovals > 0 || notAllowed }

    /// `automatic`: labels with which a pull request is merged automatically, see `AutomaticLabels`.
    public func group(automatic: Set<String>, now: Date = .now) -> PullGroup {
        if !redChecks.isEmpty || conflict && !stillChecking { return .needsWork }
        if conflict { return .waitingForChecks }
        if isDraft || protectionUnknown { return .waitingForChecks }
        if changesRequested { return .needsWork }
        if checks.isEmpty, !requiredPending { return isBlocked ? .waitingForChecks : .waitingForYou }
        // The label only shows the intention. Gitea only accepts protected files from those who are allowed to.
        if pr.carries(automatic), !changesProtected, missingApprovals == 0 { return .automatic }
        if openChecks.isEmpty && !requiredPending { return isBlocked ? .waitingForChecks : .waitingForYou }
        return isDormant(now) && missingApprovals == 0 ? .scheduled : .waitingForChecks
    }

    public enum Route: Hashable, Sendable { case normal, withOverride, blocked(Standing) }
    /// How the pull request can be merged. `withOverride` means: Nothing is missing, it only changes protected files.
    public var route: Route {
        if !pr.isOpen { return .blocked(pr.merged == true ? .merged : .closed) }
        if conflict || !redChecks.isEmpty || isDraft || protectionUnknown || changesRequested || !openChecks.isEmpty || requiredPending || isBlocked { return .blocked(standing) }
        if !changesProtected { return .normal }
        return protection?.allowsOverride == true ? .withOverride : .blocked(.noOverride)
    }
    /// Why the pull request cannot be merged. `nil`: It can be, perhaps only by overriding.
    public var obstacle: Standing? { if case .blocked(let cause) = route { cause } else { nil } }

    /// The button for merging. `nil`: none.
    var button: Step? {
        switch route { case .normal: .merge; case .withOverride: .protected; case .blocked: nil }
    }
}

public extension Pull {
    /// "Ready" means: The button to merge is there in the app.
    var reason: Reason? {
        if obstacle == nil { return .ready }
        return pr.isOpen && !redChecks.isEmpty ? .red : nil
    }
}
