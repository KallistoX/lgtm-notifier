import Foundation

/// The part of a pull request that is on the screen.
public enum PullSection: CaseIterable, Sendable {
    case text, checks, changes, commits

    /// Whoever goes from one pull request to the next is comparing and stays in the same section. If none is open any more, the next one starts with the summary.
    public func afterSwitching(to choice: Pull.ID?) -> PullSection { choice == nil ? .text : self }
}

/// The checks in one line.
public struct TrafficLight: Hashable, Sendable {
    public enum Color: Sendable { case green, red, orange, gray }
    public let color: Color
    public let standing: Standing
}

/// What should make someone pause for a moment before merging. A text search, not a verdict.
public enum Caution: Hashable, Sendable { case majorUpdate, breaking, protected }

public extension VersionBump { var isMajor: Bool { kind == ForeignText.Renovate.majorUpdate } }

public extension Pull {
    var light: TrafficLight {
        if conflict && !stillChecking || !redChecks.isEmpty { return TrafficLight(color: .red, standing: standing) }
        if conflict { return TrafficLight(color: .orange, standing: standing) }
        if isDraft { return TrafficLight(color: .gray, standing: standing) }
        if changesRequested { return TrafficLight(color: .red, standing: standing) }
        if protectionUnknown || !openChecks.isEmpty || requiredPending || missingApprovals > 0 { return TrafficLight(color: .orange, standing: standing) }
        if checks.isEmpty { return TrafficLight(color: .gray, standing: .noChecks(protected: false)) }
        let n = checks.count { $0.state == .green }
        if n == 0 { return TrafficLight(color: .gray, standing: .allSkipped) }
        return TrafficLight(color: .green, standing: .checksGreen(n))
    }

    var cautions: [Caution] {
        var h: [Caution] = []
        if bumps.contains(where: \.isMajor) { h.append(.majorUpdate) }
        if (pr.body ?? "").range(of: ForeignText.breaking, options: [.regularExpression, .caseInsensitive]) != nil { h.append(.breaking) }
        if changesProtected { h.append(.protected) }
        return h
    }
}
