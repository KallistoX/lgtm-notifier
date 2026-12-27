import Foundation
import Testing
@testable import LGTMCore

/// The top folder of this repository.
let repoFolder = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// Every case in `cases/` that is about the app as well.
@Suite struct CaseTests {
    /// When to notify and what can be kept from one look to the next is only decided in the notifier.
    static let files = all.filter { !$0.hasPrefix("notifying/") && $0 != "reading/frugal.json" }
    static let all = ["rules", "reading", "notifying"].flatMap { folder in
        ((try? FileManager.default.contentsOfDirectory(atPath: repoFolder.appending(path: "cases/\(folder)").path)) ?? []).filter { $0.hasSuffix(".json") }.sorted().map { "\(folder)/\($0)" }
    }

    @Test(arguments: files) func everyCase(file: String) async throws {
        let f = try CaseFile(Data(contentsOf: repoFolder.appending(path: "cases/\(file)")))
        for d in try await f.differences() { Issue.record("cases/\(file): \(d)") }
        print("CASES \(file) \(try f.names.count)")
    }
    /// The invented pull requests do not contain what is only needed to find them. So these fields have to be in a case.
    @Test func everyFieldForFindingThemHasACase() throws {
        let log = AskedFields.Log()
        try log.ask(Hit.self, "hit", ["id": 1, "number": 1, "title": "", "repository": ["full_name": "a/b"]])
        try log.ask(RepoInfo.self, "repo", ["id": 1, "full_name": "a/b", "permissions": [:] as [String: Any]])
        try log.ask(CombinedStatus.self, "status", ["statuses": [["id": 1, "context": "ci", "status": "success"]]])
        #expect(log.fields.isSuperset(of: ["hit.repository.full_name", "repo.permissions.push", "status.statuses"]))
        var known = Set<String>()
        func collect(_ v: Any) {
            if let a = v as? [Any] { a.forEach(collect) }
            if let o = v as? [String: Any] { for (k, v) in o where !(v is NSNull) { known.insert(k); collect(v) } }
        }
        for file in Self.files where file.hasPrefix("reading/") { try collect(JSONSerialization.jsonObject(with: Data(contentsOf: repoFolder.appending(path: "cases/\(file)")))) }
        // The checks themselves are part of the comparison.
        let unknown = log.fields.filter { !$0.hasPrefix("status.statuses.") && !known.contains(String($0.split(separator: ".").last!)) }.sorted()
        #expect(unknown == [], "The loading asks for these, and no case in cases/reading has them")
    }
    @Test func thereAreCases() { #expect(Self.files.contains { $0.hasPrefix("rules/") } && Self.files.contains { $0.hasPrefix("reading/") }) }
}
