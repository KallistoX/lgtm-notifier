import Foundation
import Testing
@testable import LGTMCore

/// Most tests need no choice.
extension Pull { var group: PullGroup { group(automatic: []) } }

private func pull(_ number: Int, _ labels: [String]) throws -> Pull {
    let l = labels.map { #"{"name":"\#($0)"}"# }.joined(separator: ",")
    let json = """
    {"number":\(number),"title":"x","html_url":"https://git.test/a/b/pulls/\(number)","created_at":"2026-12-20T10:00:00Z","labels":[\(l)],
     "updated_at":"2026-12-20T10:00:00Z","user":{"login":"a"},"head":{"sha":"s","ref":"b"},"base":{"ref":"main"}}
    """
    return Pull(repo: "a/b", pr: try giteaDecoder().decode(PullRequest.self, from: Data(json.utf8)), checks: [], files: nil, protection: .unprotected)
}

@Suite struct AutomaticLabelsTests {
    @Test func nothingIsChosenAtFirst() { #expect(AutomaticLabels(server: "git.test").labels.isEmpty) }

    @Test func survivesARestartOnlyOnItsServer() throws {
        var s = AutomaticLabels(server: "git.test")
        s.labels = ["automerge", "bot/ok"]
        let data = try JSONEncoder().encode(s)
        #expect(AutomaticLabels.read(data, server: "git.test") == s)
        #expect(AutomaticLabels.read(data, server: "other.test").labels.isEmpty)
        #expect(AutomaticLabels.read(Data("broken".utf8), server: "git.test").labels.isEmpty)
        #expect(AutomaticLabels.read(nil, server: "git.test").labels.isEmpty)
    }

    /// Also chosen labels without an open pull request, otherwise there would be no way to get rid of them.
    @Test func labelsOfOpenPullsAndChosenOnesCanBeChosen() throws {
        var s = AutomaticLabels(server: "git.test")
        s.labels = ["gone"]
        let v = [try pull(1, ["b", "A"]), try pull(2, ["b"]), try pull(3, [])]
        #expect(s.selectable(v) == ["A", "b", "gone"])
        s.labels = []
        #expect(s.selectable(v, including: ["gone"]) == ["A", "b", "gone"])
        #expect(s.selectable([]).isEmpty)
    }
}
