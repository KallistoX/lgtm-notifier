import Foundation
import Testing
@testable import LGTMCore

private func pull(_ checks: [(String, String)] = [], _ fields: [String: Any] = [:], files: [ChangedFile]? = [],
                     protection: BranchProtection? = .unprotected) throws -> Pull {
    let pr: [String: Any] = [
        "number": 1, "title": "chore(deps): update x", "html_url": "https://x.test/1", "created_at": "2026-12-20T10:00:00Z",
        "updated_at": "2026-12-20T10:00:00Z", "user": ["login": "a"], "head": ["sha": "abc", "ref": "b"], "base": ["ref": "main"],
    ].merging(fields) { $1 }
    return Pull(repo: "a/b", pr: try giteaDecoder().decode(PullRequest.self, from: JSONSerialization.data(withJSONObject: pr)),
                   checks: checks.map { Check(context: $0.0, status: $0.1, description: nil) }, files: files, protection: protection)
}

@Suite struct PullViewTests {
    @Test func light() throws {
        let green = [("a", "success"), ("b", "success"), ("c", "skipped")]
        #expect(try pull(green).light == .init(color: .green, standing: .checksGreen(2)))
        #expect(try pull([("a", "success")]).light == .init(color: .green, standing: .checksGreen(1)))
        #expect(try pull().light == .init(color: .gray, standing: .noChecks(protected: false)))
        #expect(try pull([("c", "skipped")]).light == .init(color: .gray, standing: .allSkipped))
        #expect(try pull([("a", "failure"), ("b", "pending")]).light == .init(color: .red, standing: .checkFailed("a")))
        #expect(try pull([("a", "pending")]).light == .init(color: .orange, standing: .checkRunning("a")))
        #expect(try pull([("a", "odd")]).light.color == .orange)
        #expect(try pull(green, protection: nil).light == .init(color: .orange, standing: .requiredUnknown))
        #expect(try pull(green, ["draft": true, "mergeable": false]).light == .init(color: .gray, standing: .draft))
        // A conflict comes before running checks.
        #expect(try pull([("a", "pending")], ["mergeable": false]).light.color == .red)
        let required = BranchProtection(enableStatusCheck: true, statusCheckContexts: ["ci"])
        #expect(try pull([("a", "success")], protection: required).light == .init(color: .orange, standing: .checkMissing("ci")))
        // Protected files do not change the fact that the checks are green. That is what the notice is for.
        let guarded = try pull(green, files: [ChangedFile(filename: "x", status: "changed", additions: 1, deletions: 0)],
                             protection: .init(protectedFilePatterns: "x"))
        #expect(guarded.light == .init(color: .green, standing: .checksGreen(2)) && guarded.cautions == [.protected])
    }

    @Test func versionBump() throws {
        func s(_ body: String) throws -> [VersionBump] { try pull([], ["body": body]).bumps }
        #expect(try s("Text\r\n\r\n| Package | Type | Update | Change |\r\n|---|---|---|---|\r\n| [gitea/gitea](https://x.test) ([source](https://y.test)) | a | minor | `28.4.0` → `28.5.0` |\r\n\r\nmore")
            == [.init(package: "gitea/gitea", from: "28.4.0", to: "28.5.0", kind: "minor")])
        // The same package several times: The more precise one counts.
        #expect(try s("| Package | Change |\n|---|---|\n| hcloud | `~> 1.71` → `~> 1.72` |\n| hcloud | `= 1.71.0` → `= 1.72.0` |\n| x | pin |")
            == [.init(package: "hcloud", from: "1.71.0", to: "1.72.0", kind: nil)])
        #expect(try s("| A | B |\n|---|---|\n| x → y | z |").isEmpty)
        #expect(try s("nothing").isEmpty)
        #expect(VersionBump(package: "ghcr.io/a/b", from: "1", to: "2", kind: nil).name == "b")
    }

    @Test func cautions() throws {
        func h(_ body: String) throws -> [Caution] { try pull([], ["body": body]).cautions }
        #expect(try h("| Package | Update | Change |\n|---|---|---|\n| x | major | `1` → `2` |\n\n### BREAKING changes") == [.majorUpdate, .breaking])
        #expect(try h("a non-breaking fix, no breaking changes").isEmpty)
        #expect(try h("").isEmpty)
    }

    @Test func commit() throws {
        let c = try giteaDecoder().decode(Commit.self, from: Data(#"""
        {"sha":"0123456789abcdef","html_url":"https://x.test/c","author":null,"parents":[{"sha":"a"},{"sha":"b"}],
         "commit":{"message":"feat: x\n\nMore text\n","author":{"name":"A","email":"secret@x.test","date":"2026-12-23T14:36:42+01:00"}}}
        """#.utf8))
        #expect(c.title == "feat: x" && c.text == "More text" && c.short == "0123456789" && c.author == "A" && c.isMerge)
    }

    /// Commit texts are wrapped by hand at about 72 characters. On an iPhone that would give lines of a single word.
    @Test func commitTextFlows() throws {
        let long = String(repeating: "word ", count: 12) + "end"
        func t(_ s: String) throws -> String {
            let j: [String: Any] = ["sha": "a", "commit": ["message": "x\n\n" + s, "author": ["name": "A", "date": "2026-12-23T14:36:42Z"]]]
            return try giteaDecoder().decode(Commit.self, from: JSONSerialization.data(withJSONObject: j)).text
        }
        #expect(try t("\(long)\nnext\n\nnew") == "\(long) next\n\nnew")
        #expect(try t("\(long)\n- point\nshort\nshort") == "\(long)\n- point\nshort\nshort")
    }

    /// Someone who looks at the app without signing in should see every view filled.
    @Test func sampleHasEverything() async throws {
        let b = SampleSource(), all = try await b.load().pulls
        let v = try #require(all.first { $0.id == "example/weather-station#8" })
        #expect(v.bumps.first?.name == "airpressure")
        #expect(try await b.commits(v).count == 1)
        #expect(try await b.changes(v).map(\.path) == (try await b.files(v)).map(\.filename))
        for v in all {
            let a = try await b.changes(v), d = try await b.files(v)
            #expect(a.map(\.plus) == d.map(\.additions) && a.map(\.minus) == d.map(\.deletions), "\(v.id)")
            #expect(try await !b.commits(v).isEmpty)
        }
        let foreign = Pull(repo: "example/photo-archive", pr: v.pr, checks: [], files: nil, protection: .unprotected)
        await #expect(throws: FetchError.notInSample) { try await b.changes(foreign) }
        await #expect(throws: FetchError.notInSample) { try await b.commits(foreign) }
    }

    @Test(arguments: PullSection.allCases) func sectionStaysFromPullToPull(_ b: PullSection) { #expect(b.afterSwitching(to: "a/b#2") == b) }
    @Test(arguments: PullSection.allCases) func withoutAnOpenPullItStartsWithTheSummary(_ b: PullSection) { #expect(b.afterSwitching(to: nil) == .text) }
}
