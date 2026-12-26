import Foundation

// What a notification says about a pull request.

extension Subject {
    init(_ reason: Reason, for v: Pull) {
        // If the pull request updates several things, naming one of them would be misleading.
        let bump = v.bumps.count == 1 ? v.bumps.first : nil
        let checks: ChecksSummary? = switch (reason, v.reason) {
        case (.ready, .ready): v.checks.isEmpty ? .noChecks : v.checks.contains { $0.state == .green } ? .green : .allSkipped
        case (.red, .red): v.redChecks.count == 1 ? .checkFailed(v.redChecks[0].name) : .checksFailed(v.redChecks.count)
        default: nil
        }
        self.init(repo: v.repo, number: v.pr.number, title: bump.map { "\($0.name) \($0.from) → \($0.to)" } ?? v.pr.shortTitle, checks: checks)
    }
}

public extension PullRequest {
    /// Title without the prefix of a conventional commit: "chore(deps): update x" -> "update x"
    var shortTitle: String { withoutPrefix(title) }
}

public extension Check {
    /// "build / config (pull_request)" -> "build / config"
    var name: String { context.replacingOccurrences(of: #" \([a-z_]+\)\z"#, with: "", options: .regularExpression) }
}

func withoutPrefix(_ title: String) -> String {
    title.replacingOccurrences(of: #"^[a-z]+(\([^)]*\))?!?: +"#, with: "", options: .regularExpression)
}

/// One row of the table that Renovate puts into its pull requests.
public struct VersionBump: Hashable, Sendable {
    public let package: String
    public let from: String
    public let to: String
    /// "major", "minor", "patch", "digest" and whatever else Renovate knows.
    public let kind: String?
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

/// A table in a text. It is here because Renovate's tables make the titles.
enum MarkdownTable {
    /// The header row, if there really is a separator row below it.
    static func header(_ line: String, _ below: String) -> [String]? {
        let t = below.trimmingCharacters(in: .whitespaces)
        guard t.hasPrefix("|"), t.contains("-"), t.allSatisfy({ "|-: ".contains($0) }) else { return nil }
        return fields(line)
    }

    static func fields(_ line: String) -> [String] {
        var fields = [""], escaped = false
        for c in line.trimmingCharacters(in: .whitespaces) {
            if escaped { fields[fields.count - 1] += c == "|" ? "|" : "\\\(c)"; escaped = false }
            else if c == "\\" { escaped = true }
            else if c == "|" { fields.append("") }
            else { fields[fields.count - 1].append(c) }
        }
        if escaped { fields[fields.count - 1] += "\\" }
        fields.removeFirst()
        if fields.last?.allSatisfy(\.isWhitespace) == true { fields.removeLast() }
        return fields.map { $0.trimmingCharacters(in: .whitespaces) }
    }
}
