import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import LGTMCore

/// Listens during loading the way the app does.
actor Transcript {
    private(set) var events: [ProgressEvent] = []
    private(set) var state = LoadProgress()
    func take(_ m: ProgressEvent) { events.append(m); state.take(m) }
    /// Short, and in the order in which it arrived.
    var short: [String] {
        events.map {
            switch $0 {
            case .expected(let v): "expected \(v.map(\.id).joined(separator: " "))"
            case .loaded(let v): "loaded \(v.id)"
            case .finished(let repo): "done \(repo)"
            }
        }
    }
}

private func preview(_ repo: String, _ n: Int) -> PullPreview { PullPreview(repo: repo, number: n, title: "t\(n)", text: nil) }
private func pull(_ repo: String, _ n: Int) throws -> Pull {
    Pull(repo: repo, pr: try giteaDecoder().decode(PullRequest.self, from: Data(prJSON(n).utf8)), checks: [], files: nil, protection: .unprotected)
}

@Suite struct LoadProgressTests {
    @Test func fillsInAtItsPlace() throws {
        var z = LoadProgress()
        #expect(z.rows == nil && z.total == 0)
        z.take(.expected([preview("a/b", 2), preview("a/b", 1), preview("c/d", 1)]))
        #expect(z.total == 3 && z.loaded == 0 && z.isLoading("a/b#1"))
        z.take(.loaded(try pull("a/b", 1)))
        #expect(!z.isLoading("a/b#1") && z.isLoading("a/b#2") && z.loaded == 1)
        // Reported twice or never expected does not count.
        z.take(.loaded(try pull("a/b", 1)))
        z.take(.loaded(try pull("a/b", 9)))
        #expect(z.loaded == 1 && z.rows?.map(\.id) == ["a/b#2", "a/b#1", "c/d#1"])
        // Once the repository is done, whatever did not arrive is dropped. It does not count as loaded.
        z.take(.finished("a/b"))
        #expect(z.rows?.map(\.id) == ["a/b#1", "c/d#1"] && !z.isLoading("a/b#2") && z.isLoading("c/d#1") && z.loaded == 1)
    }

    /// After a refreshed login everything loads once more.
    @Test func startsOver() throws {
        var z = LoadProgress()
        z.take(.expected([preview("a/b", 1), preview("a/b", 2)]))
        z.take(.loaded(try pull("a/b", 1)))
        z.take(.expected([preview("a/b", 1)]))
        #expect(z.total == 1 && z.loaded == 0 && z.isLoading("a/b#1") && !z.isLoading("a/b#2"))
    }

    @Test func previewNamesTheSameAsThePull() {
        let v = PullPreview(repo: "a/b", number: 3, title: "chore(deps): update x", text: nil)
        #expect(v.id == "a/b#3" && v.repoName == "b" && v.shortTitle == "update x" && v.bump == nil)
    }
}

extension NetworkTests { @Suite struct ProgressEventTests {
    private func gitea() -> Gitea { Gitea(base: URL(string: "https://git.test")!, token: "secret", account: 7, configuration: fakeNetwork) }
    private func levels(_ s: [String: RepoLevel]) -> RepoLevels {
        var a = RepoLevels(server: "")
        for (repo, level) in s { a.set(repo, level) }
        return a
    }

    @Test func titlesFirstThenEveryPullOnce() async throws {
        install(["b/x": .init(prs: [prJSON(1), prJSON(2)]), "A/y": .init()])
        let m = Transcript()
        let e = try await gitea().load(RepoLevels(server: ""), including: []) { await m.take($0) }
        let k = await m.short
        // By repository, the newest first within it.
        #expect(k.first == "expected A/y#1 b/x#2 b/x#1")
        #expect(k.dropFirst().sorted() == ["done A/y", "done b/x", "loaded A/y#1", "loaded b/x#1", "loaded b/x#2"])
        #expect(try #require(k.firstIndex(of: "done b/x")) > #require(k.firstIndex(of: "loaded b/x#1")))
        #expect(await m.state.loaded == e.pulls.count)
        #expect(await m.state.rows?.first?.shortTitle == "t1")
    }

    @Test func onlyWhatBelongsInTheList() async throws {
        install(["a/b": .init(prs: [prJSON(1), prJSON(2)], concerning: [2: ["assigned"]]), "c/d": .init(), "e/f": .init()])
        let m = Transcript()
        _ = try await gitea().load(levels(["a/b": .mine, "c/d": .hidden, "e/f": .hidden]), including: ["c/d#1"]) { await m.take($0) }
        let k = await m.short
        #expect(k.first == "expected a/b#2")
        // The one from the notification comes along, but without a place in the list.
        #expect(Set(k.dropFirst()) == ["loaded a/b#2", "done a/b", "loaded c/d#1"])
    }

    /// No placeholder stays behind, whatever goes wrong.
    @Test func failureCleansUp() async throws {
        let before = FakeGitea(repos: ["a/b": .init(broken: ["pulls": 500]), "c/d": .init(prs: [prJSON(1), prJSON(2)], broken: ["s2/status": 500]),
                                   "e/f": .init(prs: [prJSON(1), prJSON(2)])])
        // In e/f one was closed after the search.
        let later = FakeGitea(repos: ["e/f": .init()])
        FakeServer.install { r in r.url!.path().hasSuffix("e/f/pulls") ? later.answer(r) : before.answer(r) }
        let m = Transcript()
        let e = try await gitea().load(levels(["a/b": .all, "c/d": .all, "e/f": .all]), including: []) { await m.take($0) }
        #expect(e.notLoaded == ["a/b", "c/d#2"])
        let s = await m.state
        #expect(s.rows?.map(\.id) == ["c/d#1", "e/f#1"] && s.loaded == 2)
        #expect(Set(await m.short.filter { $0.hasPrefix("loaded") }) == ["loaded c/d#1", "loaded e/f#1"])

        install(["a/b": .init(broken: ["pulls": 502])])
        let n = Transcript()
        await #expect(throws: FetchError.http(502)) { try await gitea().load(RepoLevels(server: ""), including: []) { await n.take($0) } }
        #expect(await n.state.rows == [])
    }

    @Test func nothingOpen() async throws {
        install([:])
        let m = Transcript()
        _ = try await gitea().load(RepoLevels(server: ""), including: []) { await m.take($0) }
        #expect(await m.short == ["expected "])
    }
} }
