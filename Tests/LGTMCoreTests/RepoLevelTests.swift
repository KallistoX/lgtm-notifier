import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import LGTMCore

private func pull(_ repo: String, _ number: Int = 1) throws -> Pull {
    let json = """
    {"number":\(number),"title":"fix: x","html_url":"https://git.test/\(repo)/pulls/\(number)","created_at":"2026-12-20T10:00:00Z",
     "updated_at":"2026-12-20T10:00:00Z","user":{"login":"a"},"head":{"sha":"s","ref":"b"},"base":{"ref":"main"}}
    """
    return Pull(repo: repo, pr: try giteaDecoder().decode(PullRequest.self, from: Data(json.utf8)), checks: [], files: nil, protection: .unprotected)
}
private func state(_ v: [Pull], leftOut: Set<Pull.ID> = [], onRequest: Set<Pull.ID> = [], readOnlyRepos: Set<String> = [],
                   completeRepos: Set<String> = []) -> Overview {
    Overview(pulls: v, notLoaded: [], leftOut: leftOut, onRequest: onRequest, readOnlyRepos: readOnlyRepos, completeRepos: completeRepos,
          mergeableRepos: completeRepos.union(v.map(\.repo)).union(leftOut.map { String($0.prefix { $0 != "#" }) }).subtracting(readOnlyRepos))
}

@Suite struct RepoLevelTests {
    @Test func everythingIsVisibleAtFirst() throws {
        let v = [try pull("a/b"), try pull("a/c")]
        #expect(RepoLevels(server: "git.test").visible(state(v)) == v)
    }

    @Test func hideAndShowAgain() throws {
        let v = [try pull("a/b"), try pull("a/b", 2), try pull("a/c")]
        var a = RepoLevels(server: "git.test")
        a.set("a/b", .hidden)
        #expect(a.visible(state(v)).map(\.id) == ["a/c#1"])
        for s in [RepoLevel.all, .mine] {
            a.set("a/b", s)
            #expect(a.visible(state(v)) == v)
        }
    }

    /// The same name with someone else is another repository.
    @Test func onlyTheExactRepo() throws {
        var a = RepoLevels(server: "git.test")
        a.set("a/b", .hidden)
        #expect(a.visible(state([try pull("x/b"), try pull("a/bc")])).count == 2)
    }

    /// A pull request from a notification or the one that is open right now is loaded, but does not belong in the list.
    @Test func whatCameAlongIsNotInTheList() throws {
        let s = state([try pull("a/b"), try pull("a/b", 2)], onRequest: ["a/b#2"])
        #expect(RepoLevels(server: "").visible(s).map(\.id) == ["a/b#1"])
    }

    /// Where someone may not merge, only their own things concern them. Whoever chooses something gets exactly that.
    @Test func defaultDependsOnTheMergeRight() {
        var a = RepoLevels(server: "")
        #expect(a.level("a/b", canMerge: true) == .all)
        #expect(a.level("a/b", canMerge: false) == .mine)
        #expect(a.level("a/b", canMerge: nil) == .all)
        for s in RepoLevel.allCases {
            a.set("a/b", s)
            #expect(a.level("a/b", canMerge: false) == s && a.level("a/b", canMerge: true) == s)
        }
    }

    /// Otherwise there would be no way back as soon as nothing is open in the repository anymore.
    @Test func changedOnesCanBeChosenEvenWithoutAPull() throws {
        var a = RepoLevels(server: "git.test")
        a.set("z/empty", .hidden)
        a.set("a/b", .hidden)
        a.set("y/empty", .all)
        let s = state([try pull("a/c"), try pull("B/a"), try pull("B/a", 2)], leftOut: ["a/b#1", "a/b#2", "B/a#3", "f/f#1"],
                      onRequest: ["B/a#2"], readOnlyRepos: ["B/a", "f/f"], completeRepos: ["a/b", "a/c", "B/a", "f/f", "z/empty"])
        let z = a.rows(s)
        #expect(z.map(\.repo) == ["a/b", "a/c", "B/a", "f/f", "z/empty"])
        #expect(z.map(\.open) == [2, 1, 3, 1, 0])
        #expect(z.map(\.shown) == [0, 1, 1, 0, 0])
        #expect(z.map(\.level) == [.hidden, .all, .mine, .mine, .hidden])
        a.set("z/empty", .all)
        #expect(!a.rows(state([])).contains { $0.repo == "z/empty" })
        #expect(a.rows(state([], completeRepos: ["z/empty"]), including: ["z/empty"]).last == .init(repo: "z/empty", open: 0, shown: 0, level: .all))
    }

    /// If the last pull request of a foreign repository closes while it is shown, it must not jump to "All pull requests".
    @Test func keptForeignRepoStaysAtMine() throws {
        let z = RepoLevels(server: "git.test").rows(state([try pull("a/c")], completeRepos: ["a/c"]), including: ["x/foreign"])
        #expect(z.map(\.repo) == ["a/c", "x/foreign"] && z.map(\.level) == [.all, .mine] && z.last?.open == nil)
    }

    /// Only counted where the app asked for everything. The pull request from a notification is not a hidden one.
    @Test func hiddenCountOnlyCountsWhatIsKnown() throws {
        var a = RepoLevels(server: "git.test")
        a.set("a/gone", .hidden)
        let s = state([try pull("a/c"), try pull("a/gone"), try pull("x/foreign")], leftOut: ["a/b#1", "a/b#2", "y/z#3"], onRequest: ["x/foreign#1"],
                      completeRepos: ["a/b", "a/c", "a/gone"])
        #expect(a.hiddenCount(s) == 3)
    }

    /// Where the app does not know all pull requests, it claims no number. Repositories someone can only read stay selectable.
    @Test func noNumberWithoutKnowing() throws {
        var a = RepoLevels(server: "git.test")
        a.set("a/gone", .hidden)
        let z = a.rows(state([try pull("a/c"), try pull("x/foreign")], readOnlyRepos: ["x/foreign", "x/reading"], completeRepos: ["a/c"]))
        #expect(z.map(\.repo) == ["a/c", "a/gone", "x/foreign", "x/reading"])
        #expect(z.map(\.open) == [1, nil, nil, nil] && z.map(\.shown) == [1, 0, 1, 0])
        #expect(z.map(\.level) == [.all, .hidden, .mine, .mine])
    }

    /// The list names repositories and single pull requests, "a/b" and "a/b#3".
    @Test func hiddenOnesAreMissingWithoutAWarning() {
        var a = RepoLevels(server: "git.test")
        a.set("a/b", .hidden)
        #expect(a.missing(["a/b", "a/b#3", "a/bc", "a/c#1"]) == ["a/bc", "a/c#1"])
    }

    @Test func storedOnlyCountsForTheSameServer() throws {
        var a = RepoLevels(server: "git.test")
        a.set("a/b", .hidden)
        a.set("a/c", .mine)
        let data = try JSONEncoder().encode(a)
        #expect(RepoLevels.read(data, server: "git.test") == a)
        #expect(RepoLevels.read(data, server: "git.other") == RepoLevels(server: "git.other"))
        #expect(RepoLevels.read(nil, server: "git.test") == RepoLevels(server: "git.test"))
        #expect(RepoLevels.read(Data("broken".utf8), server: "git.test") == RepoLevels(server: "git.test"))
    }

    /// This is how version 126 stored it. A level that this version does not know does not discard the others.
    @Test func oldAndForeignChoices() {
        var a = RepoLevels(server: "git.test")
        a.set("a/b", .hidden)
        #expect(RepoLevels.read(Data(#"{"server":"git.test","repos":["a/b"]}"#.utf8), server: "git.test") == a)
        #expect(RepoLevels.read(Data(#"{"server":"git.test","levels":{"a/b":"hidden","a/c":"novel"}}"#.utf8), server: "git.test") == a)
    }

    /// Everything can be tried out in the sample.
    @Test func levelsInTheSample() async throws {
        let b = SampleSource(), repo = "example/weather-station"
        let complete = try await b.load(RepoLevels(server: ""), including: [])
        #expect(complete.leftOut.isEmpty && complete.onRequest.isEmpty)
        var a = RepoLevels(server: "")
        a.set(repo, .mine)
        let mine = try await b.load(a, including: [])
        let missing = complete.pulls.filter { $0.repo == repo && $0.pr.user.login != "example" }.map(\.id)
        #expect(!missing.isEmpty && mine.leftOut == Set(missing))
        #expect(mine.pulls.count + missing.count == complete.pulls.count)
        a.set(repo, .hidden)
        let hidden = try await b.load(a, including: ["\(repo)#7"])
        #expect(hidden.pulls.filter { $0.repo == repo }.map(\.id) == ["\(repo)#7"] && hidden.onRequest == ["\(repo)#7"])
        #expect(hidden.leftOut.count == complete.pulls.count { $0.repo == repo } - 1)
    }
}
