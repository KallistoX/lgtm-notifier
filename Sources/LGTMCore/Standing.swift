import Foundation

/// Why a pull request is where it is. The app words the sentence.
public enum Standing: Hashable, Sendable {
    /// Gitea cannot merge it, or it is still checking. There is no way to tell the two apart.
    case conflict
    /// Became unmergeable only just now, which is usually just Gitea checking.
    case beingChecked
    case draft
    case checkFailed(String), checksFailed(Int)
    case checkRunning(String), checksRunning(Int)
    /// Required, but has not reported at all yet. `checksMissing`: The rule demands some without naming them.
    case checkMissing(String), checksMissing
    /// `requiredUnknown`: The rules cannot be read. `checksUnknown`: the same after the merge.
    case requiredUnknown, checksUnknown
    /// Someone whose review matters requests changes. Or this many approvals are still missing.
    case changesRequested, approvalsMissing(Int)
    /// Others may be allowed to.
    case notAllowedToMerge
    case waitsUntil(DueDate, protected: Bool), minimumAge(protected: Bool)
    case noChecks(protected: Bool)
    case green(Green)
    case merged, closed
    /// Changes protected files, and the rule forbids overriding even to those who administer the repository.
    case noOverride
    /// Only in `TrafficLight`: how many are green, no matter whether something else is in the way.
    case checksGreen(Int), allSkipped

    /// No check is red or open. And then? `filesUnknown`: Gitea only tells those who administer the repository whether the pull request changes protected files.
    public enum Green: Hashable, Sendable { case ready, automatic, protected, filesUnknown }
}
