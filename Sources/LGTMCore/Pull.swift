import Foundation

public extension Check {
    /// For "running" and "waiting" Gitea only has `pending`, its text makes the difference (Gitea 28.4.0).
    var isRunning: Bool { status == ForeignText.Status.pending && description == ForeignText.Gitea.running }
    /// "warning" does not change any more, and a date only comes on its day.
    internal func stillWaiting(_ now: Date) -> Bool { state == .open && status != ForeignText.Status.warning && !isDormant(now) }
}

extension PullGroup: Identifiable { public var id: Int { rawValue } }

/// How the app shows it. What decides is in `Rules/`.
public extension Pull {
    var repoName: String { lastPart(repo) }
    /// For a merged pull request, the commit that the checks belong to is missing.
    var checksUnknown: Bool { isMerged && protectionUnknown }

    /// How far the checks are. Required checks that have not reported yet are counted as well.
    var progress: (finished: Int, total: Int) {
        (checks.count - openChecks.count, checks.count + missingRequired.count)
    }
    /// Is it worth looking again soon?
    func stillWaiting(_ now: Date = .now) -> Bool {
        !isMerged && (requiredPending || openChecks.contains { $0.stillWaiting(now) })
    }

    /// Why is the pull request where it is?
    func standing(automatic: Set<String>, now: Date = .now) -> Standing {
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
    internal var standing: Standing { standing(automatic: []) }

    enum Step: Hashable, Sendable { case look, protected, merge }
    /// Which button the pull request shows. `nil`: none. `unseen`: Something was added since it was read, and nobody should merge that without looking.
    func step(merged: Bool = false, unseen: Bool = false, mergingOff: Bool = false) -> Step? {
        if merged { return nil }
        if unseen { return .look }
        if mergingOff { return nil }
        return button
    }

    /// What the pull request changes in the protected files. `nil`: One of them is missing in the diff.
    func protectedChanges(in diff: [FileChange]) -> [FileChange]? {
        let names = Set(protectedFiles.map(\.filename)), hits = diff.filter { names.contains($0.path) }
        return Set(hits.map(\.path)) == names ? hits : nil
    }
}
