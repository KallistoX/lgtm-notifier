import Foundation

public enum PullGroup: Int, CaseIterable, Identifiable, Sendable {
    case waitingForYou, needsWork, waitingForChecks, scheduled, automatic
    public var id: Int { rawValue }
}

public extension Check {
    /// For "running" and "waiting" Gitea only has `pending`, its text makes the difference (Gitea 28.4.0).
    var isRunning: Bool { status == ForeignText.Status.pending && description == ForeignText.Gitea.running }
    /// "warning" does not change any more, and a date only comes on its day.
    internal func stillWaiting(_ now: Date) -> Bool { state == .open && status != ForeignText.Status.warning && !isDormant(now) }
}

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
    public var repoName: String { lastPart(repo) }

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
        protectedFiles = (files ?? []).filter { protection?.protects($0) ?? false }
    }

    /// Then the app does not know which checks are required.
    public var protectionUnknown: Bool { protection == nil }
    private var requiresChecks: Bool { protection?.requiresChecks ?? false }

    public var redChecks: [Check] { checks.filter { $0.state == .red } }
    public var openChecks: [Check] { checks.filter { $0.state == .open } }

    /// After the merge `draft` and `mergeable` no longer mean anything.
    private var isMerged: Bool { pr.merged == true }
    var isDraft: Bool { pr.draft == true && !isMerged }
    /// `mergeable` is also false for drafts, and while Gitea is checking again after a merge.
    public var conflict: Bool { pr.mergeable == false && !isDraft && !isMerged }
    /// For a merged pull request, the commit that the checks belong to is missing.
    public var checksUnknown: Bool { isMerged && protectionUnknown }
    /// If the rule demands checks without naming them, Gitea refuses a pull request that has none at all.
    var requiredPending: Bool { !missingRequired.isEmpty || (requiresChecks && checks.isEmpty) }

    private var notAllowed: Bool { protection?.userCanMerge == false }
    /// It is not the checks, but it still cannot be merged yet.
    private var isBlocked: Bool { missingApprovals > 0 || notAllowed }

    /// How far the checks are. Required checks that have not reported yet are counted as well.
    public var progress: (finished: Int, total: Int) {
        (checks.count - openChecks.count, checks.count + missingRequired.count)
    }
    /// Is it worth looking again soon?
    public func stillWaiting(_ now: Date = .now) -> Bool {
        !isMerged && (requiredPending || openChecks.contains { $0.stillWaiting(now) })
    }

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

    /// Why is the pull request where it is?
    public func standing(automatic: Set<String>, now: Date = .now) -> Standing {
        if conflict, !stillChecking { return .conflict }
        if let r = redChecks.first { return redChecks.count == 1 ? .checkFailed(r.name) : .checksFailed(redChecks.count) }
        if conflict { return .beingChecked }
        if isDraft { return .draft }
        if protectionUnknown { return isMerged ? .checksUnknown : .requiredUnknown }
        if changesRequested { return .changesRequested }
        let running = openChecks.filter { !$0.isDormant(now) }
        if let o = running.first { return running.count == 1 ? .checkRunning(o.name) : .checksRunning(running.count) }
        if let f = missingRequired.first { return .checkMissing(f) }
        if requiredPending { return .checksMissing }
        if missingApprovals > 0 { return .approvalsMissing(missingApprovals) }
        if isDormant(now) {
            return waitsUntil(now).map { .waitsUntil($0, protected: changesProtected) } ?? .minimumAge(protected: changesProtected)
        }
        let automatic = group(automatic: automatic, now: now) == .automatic
        if notAllowed, !automatic { return .notAllowedToMerge }
        if checks.isEmpty { return .noChecks(protected: changesProtected) }
        if changesProtected { return .green(.protected) }
        return .green(automatic ? .automatic : filesUnknown ? .filesUnknown : .ready)
    }

    /// For everything where the label does not matter.
    var standing: Standing { standing(automatic: []) }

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

    public enum Step: Hashable, Sendable { case look, protected, merge }
    /// Which button the pull request shows. `nil`: none. `unseen`: Something was added since it was read, and nobody should merge that without looking.
    public func step(merged: Bool = false, unseen: Bool = false, mergingOff: Bool = false) -> Step? {
        if merged { return nil }
        if unseen { return .look }
        if mergingOff { return nil }
        switch route { case .normal: return .merge; case .withOverride: return .protected; case .blocked: return nil }
    }

    /// What the pull request changes in the protected files. `nil`: One of them is missing in the diff.
    public func protectedChanges(in diff: [FileChange]) -> [FileChange]? {
        let names = Set(protectedFiles.map(\.filename)), hits = diff.filter { names.contains($0.path) }
        return Set(hits.map(\.path)) == names ? hits : nil
    }
}
