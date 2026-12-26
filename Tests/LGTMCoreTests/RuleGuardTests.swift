import Foundation
import Testing
@testable import LGTMCore

/// What decides stays in `Rules/`, and for Rust in `notifier/src/rules/`, because only there the cases and the comparison look.
@Suite struct RuleGuardTests {
    /// Every field of Gitea's answers that `Rules/` declares, in Swift's spelling.
    static func fields() throws -> Set<String> {
        var found = Set<String>()
        for file in ["GiteaAnswers", "Protection"] {
            for line in try source("Sources/LGTMCore/Rules/\(file).swift").split(separator: "\n") {
                for m in line.matches(of: /\b(?:let|var) ((?:\w+: [^,;{}=()]+(?:, )?)+)(?: *[;}]| *$)/) { found.formUnion(m.1.matches(of: /(\w+):/).map { String($0.1) }) }
            }
        }
        return found
    }
    /// These name and describe something, or say what already happened. Everything else may only be read in `Rules/`, so a new field is locked at first.
    static let harmless: Set = [
        "additions", "deletions", "base", "body", "commit", "context", "createdAt", "description", "filename", "fullName", "head", "htmlUrl", "id", "labels", "login", "merged",
        "mergedAt", "mergedBy", "name", "number", "ref", "repo", "repository", "sha", "state", "status", "statuses", "targetUrl", "title", "updatedAt", "user",
    ]

    private static func source(_ path: String) throws -> String { try String(contentsOf: repoFolder.appending(path: path), encoding: .utf8) }
    static func snake(_ s: String) -> String { s.reduce(into: "") { $0 += $1.isUppercase ? "_" + $1.lowercased() : String($1) } }

    /// Where `text` reads one of these fields: `x.draft`, `\.draft`, `let draft:` or the name in Gitea's JSON. `return .draft` is something else.
    static func uses(_ text: String, of fields: Set<String>) throws -> [String] {
        let any = fields.sorted().joined(separator: "|"), json = fields.map(snake).sorted().joined(separator: "|")
        let use = try Regex(#"[\w)\]?!$\\]\.(\#(any))\b|\b(let|var) (\#(any)):|"(\#(any)|\#(json))""#)
        return text.split(separator: "\n", omittingEmptySubsequences: false).enumerated().compactMap { i, line in
            let code = line.firstRange(of: "// ").map { line[..<$0.lowerBound] } ?? line.firstRange(of: "///").map { line[..<$0.lowerBound] } ?? line
            return code.firstMatch(of: use).map { "\(i + 1): \(code[$0.range])" }
        }
    }

    @Test func rulesOnlyInTheirFolder() throws {
        let locked = try Self.fields().subtracting(Self.harmless)
        #expect(locked.isSuperset(of: ["mergeable", "draft", "requiredApprovals", "protectedFilePatterns", "userCanMerge", "dismissed", "permissions"]))
        let all = try #require(FileManager.default.enumerator(atPath: repoFolder.appending(path: "Sources").path)).compactMap { $0 as? String }
            .filter { $0.hasSuffix(".swift") && !$0.contains("/Rules/") }
        #expect(all.count > 40)
        for path in all.sorted() {
            for u in try Self.uses(Self.source("Sources/\(path)"), of: locked) { Issue.record("Sources/\(path):\(u) decides something. That belongs in Sources/LGTMCore/Rules/, with a case in cases/") }
        }
    }
    /// The same for the notifier in Rust.
    static func rustFields() throws -> Set<String> { Set(try source("notifier/src/rules/answers.rs").matches(of: /(?m)^    pub (\w+):/).map { String($0.1) }) }
    static func rustUses(_ text: String, of fields: Set<String>) throws -> [String] {
        let any = fields.sorted().joined(separator: "|")
        let use = try Regex(#"[\w)\]?]\.(\#(any))\b(?!\()|"(\#(any))""#)
        return text.split(separator: "\n", omittingEmptySubsequences: false).enumerated().compactMap { i, line in
            let code = line.firstRange(of: "//").map { line[..<$0.lowerBound] } ?? line
            return code.firstMatch(of: use).map { "\(i + 1): \(code[$0.range])" }
        }
    }
    @Test func rulesOnlyInTheirFolderInRust() throws {
        let locked = try Self.rustFields().subtracting(Self.harmless.map(Self.snake)).subtracting(["branch"])
        #expect(locked.isSuperset(of: ["mergeable", "draft", "required_approvals", "protected_file_patterns", "user_can_merge", "dismissed", "permissions"]))
        let all = try FileManager.default.subpathsOfDirectory(atPath: repoFolder.appending(path: "notifier/src").path).filter { $0.hasSuffix(".rs") && !$0.hasPrefix("rules/") }
        #expect(all.count > 10)
        for path in all.sorted() {
            for u in try Self.rustUses(Self.source("notifier/src/\(path)"), of: locked) { Issue.record("notifier/src/\(path):\(u) decides something. That belongs in notifier/src/rules/, with a case in cases/") }
        }
    }
    @Test func noticesARuleElsewhereInRust() throws {
        for line in ["if pr.draft == Some(true) {", "pull()?.mergeable", #"v["required_approvals"]"#] { #expect(try Self.rustUses(line, of: ["draft", "mergeable", "required_approvals"]).count == 1, "\(line)") }
        for line in ["let draft = 1;", "// x.draft", "s.mergeable_repos", "x.draft()"] { #expect(try Self.rustUses(line, of: ["draft", "mergeable"]).isEmpty, "\(line)") }
    }

    @Test func noticesARuleElsewhere() throws {
        for line in ["if pr.draft == true {", "v.filter(\\.mergeable)", "let requiredApprovals: Int?", #"o["required_approvals"]"#, "p?.draft", "x!.mergeable"] {
            #expect(try Self.uses(line, of: ["draft", "mergeable", "requiredApprovals"]).count == 1, "\(line)")
        }
        for line in ["return .draft", "case draft", "/// `x.draft`", "mergeableRepos", "s.mergeableRepos"] { #expect(try Self.uses(line, of: ["draft", "mergeable"]).isEmpty, "\(line)") }
    }

    /// A misspelled field in a case would never be noticed: it just is not there then.
    @Test func casesOnlyUseKnownFields() throws {
        let known = Set(try Self.fields().map(Self.snake)).union(["data", "@"])
        func keys(_ v: Any) -> Set<String> {
            if let a = v as? [Any] { return a.reduce(into: []) { $0.formUnion(keys($1)) } }
            guard let o = v as? [String: Any] else { return [] }
            return o.values.reduce(into: Set(o.keys)) { $0.formUnion(keys($1)) }
        }
        for file in CaseTests.files {
            let o = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: repoFolder.appending(path: "cases/\(file)"))) as? [String: Any])
            for c in try #require(o["cases"] as? [[String: Any]]) + [o["common"] as? [String: Any] ?? [:]] {
                if file.hasPrefix("notifying/") {
                    // Here, the answers are inside of the pull requests of each look.
                    let pulls = (c["looks"] as? [[String: Any]] ?? []).flatMap { $0["pulls"] as? [Any] ?? [] }.compactMap { $0 as? [String: Any] } + (c["bodies"] as? [String: [String: Any]] ?? [:]).values
                    let raw = pulls.flatMap { p in ["change", "checks", "files", "rules", "branch", "reviews"].compactMap { p[$0] } } + [c["pull"]].compactMap(\.self)
                    #expect(keys(raw).subtracting(known) == [], "cases/\(file), \(c["name"] ?? "common")")
                    continue
                }
                let answers = (c["looks"] as? [[String: Any]] ?? []).flatMap { $0["answers"] as? [[String: Any]] ?? [] } + (c["usual"] as? [[String: Any]] ?? [])
                let raw = ["pull", "change", "checks", "files", "rules", "branch", "reviews"].compactMap { c[$0] } + answers.compactMap { $0["body"] } + Array((c["bodies"] as? [String: Any] ?? [:]).values)
                #expect(keys(raw).subtracting(known) == [], "cases/\(file), \(c["name"] ?? "common")")
            }
        }
    }
}
