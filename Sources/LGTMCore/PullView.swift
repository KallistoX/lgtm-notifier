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

/// One row of the table that Renovate puts into its pull requests.
public struct VersionBump: Hashable, Sendable {
    public let package: String
    public let from: String
    public let to: String
    /// "major", "minor", "patch", "digest" and whatever else Renovate knows.
    public let kind: String?
    public var isMajor: Bool { kind == ForeignText.Renovate.majorUpdate }
    public var name: String { package.split(separator: "/").last.map(String.init) ?? package }

    static func parse(_ text: String) -> [VersionBump] {
        // The table is right at the top. The rest can be 200,000 characters long.
        guard let table = text.range(of: "|"), text[..<table.lowerBound].utf8.count < 5000 else { return [] }
        let lines = text[table.lowerBound...].prefix(20_000).split(whereSeparator: \.isNewline).prefix { $0.hasPrefix("|") }.map(String.init)
        guard lines.count > 2, let header = MarkdownTable.header(lines[0], lines[1]),
              let packageColumn = header.firstIndex(of: ForeignText.Renovate.package), let changeColumn = header.firstIndex(of: ForeignText.Renovate.change) else { return [] }
        let kindColumn = header.firstIndex(of: ForeignText.Renovate.kind)
        var result: [VersionBump] = []
        for f in lines.dropFirst(2).map(MarkdownTable.fields) where f.count > max(packageColumn, changeColumn) {
            let parts = f[changeColumn].replacing("`", with: "").components(separatedBy: "→").map {
                $0.replacing(/\[([^\]]*)\]\([^)]*\)/) { $0.1 }.trimmingCharacters(in: CharacterSet(charactersIn: " =~>^"))
            }
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { continue }
            let name = f[packageColumn].replacing(/\[([^\]]*)\]\([^)]*\)/) { $0.1 }.components(separatedBy: " (")[0]
            let s = VersionBump(package: name, from: parts[0], to: parts[1], kind: kindColumn.flatMap { $0 < f.count && !f[$0].isEmpty ? f[$0] : nil })
            // The same package more than once: The more precise version counts.
            if let i = result.firstIndex(where: { $0.package == name }) {
                if s.from.count > result[i].from.count { result[i] = s }
            } else { result.append(s) }
        }
        return result
    }
}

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
