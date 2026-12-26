import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import LGTMCore

private func gitea(_ conflicts: ConflictList = ConflictList()) -> Gitea {
    Gitea(base: URL(string: "https://git.test")!, token: "secret", account: 7, configuration: fakeNetwork, conflicts: conflicts, pause: .zero)
}
private func paths() -> [String] { FakeServer.requests.map { $0.url!.path().replacingOccurrences(of: "/api/v1/repos/", with: "") } }
private func count(_ path: String) -> Int { paths().count { $0 == path } }

/// A branch, as everyone may read it.
private func branch(protected: Bool = true, checks: [String]? = ["ci"], approvals: Int = 0, canMerge: Bool = true) -> String {
    let names = (checks ?? []).map { "\"\($0)\"" }.joined(separator: ",")
    return #"{"name":"main","protected":\#(protected),"required_approvals":\#(approvals),"enable_status_check":\#(checks != nil),"status_check_contexts":[\#(names)],"user_can_push":false,"user_can_merge":\#(canMerge),"effective_branch_protection_name":""}"#
}
private func review(_ id: Int, _ state: String, isValid: Bool = true, stale: Bool = false, dismissed: Bool = false) -> String {
    #"{"id":\#(id),"user":{"login":"p\#(id)"},"state":"\#(state)","body":"","official":\#(isValid),"stale":\#(stale),"dismissed":\#(dismissed)}"#
}
/// The rule of a repository, as only someone who administers it may read it.
private func rules(_ fields: String) -> String { #"[{"rule_name":"main","enable_status_check":true,"status_check_contexts":["ci"],"protected_file_patterns":""\#(fields)}]"# }

/// The same repository from the point of view of someone who administers it and of someone who may only merge.
enum Perspective: CaseIterable { case administers, writes }
private func repo(_ perspective: Perspective, checks: [String]? = ["ci"], approvals: Int = 0, canMerge: Bool = true, reviews: [String] = [],
                  prs: [String] = [prJSON(1)], more: String = "") -> FakeGitea.Repo {
    var r = FakeGitea.Repo(prs: prs)
    r.reviews = reviews
    r.branches = ["main": branch(checks: checks, approvals: approvals, canMerge: canMerge)]
    let names = (checks ?? []).map { "\"\($0)\"" }.joined(separator: ",")
    switch perspective {
    case .writes: r.broken = ["branch_protections": 403]
    case .administers:
        r.rules = #"[{"rule_name":"main","enable_status_check":\#(checks != nil),"status_check_contexts":[\#(names)],"protected_file_patterns":"","required_approvals":\#(approvals),"enable_merge_whitelist":\#(!canMerge)\#(more)}]"#
    }
    return r
}

extension NetworkTests { @Suite struct PermissionTests {
    private func load(_ r: FakeGitea.Repo) async throws -> Pull {
        install(["a/b": r])
        return try #require(try await gitea().load().pulls.first)
    }

    // MARK: Without admin rights on the repository

    @Test(arguments: Perspective.allCases) func readyWithAndWithoutAdmin(_ s: Perspective) async throws {
        let v = try await load(repo(s))
        #expect(v.obstacle == nil && v.route == .normal && v.group == .waitingForYou)
        // Only whoever administers the repository learns which files are protected.
        #expect(v.filesUnknown == (s == .writes))
        #expect(v.standing == .green(s == .writes ? .filesUnknown : .ready))
        #expect(!v.changesProtected && v.files == nil)
        #expect(count("a/b/branches/main") == (s == .writes ? 1 : 0))
        #expect(!paths().contains { $0.hasSuffix("/reviews") })
    }

    @Test(arguments: Perspective.allCases) func missingRequiredCheck(_ s: Perspective) async throws {
        let v = try await load(repo(s, checks: ["missing"]))
        #expect(v.obstacle == .checkMissing("missing") && v.group == .waitingForChecks)
    }

    /// The rule only lets certain people merge, or the user may only read in the repository.
    @Test(arguments: Perspective.allCases) func notAllowedToMerge(_ s: Perspective) async throws {
        let v = try await load(repo(s, canMerge: false))
        #expect(v.obstacle == .notAllowedToMerge && v.standing == .notAllowedToMerge && v.group == .waitingForChecks && v.step() == nil && v.reason == nil)
        // That does not change the fact that others can merge it.
        let auto = prJSON(1, addition: #","labels":[{"name":"auto"}]"#).replacingOccurrences(of: #""labels":null,"#, with: "")
        let w = try await load(repo(s, canMerge: false, prs: [auto]))
        #expect(w.group(automatic: ["auto"]) == .automatic && w.standing(automatic: ["auto"]) == .green(.automatic) && w.obstacle == .notAllowedToMerge)
    }

    /// Without a rule it is also known that no file is protected.
    @Test func branchWithoutRule() async throws {
        var r = repo(.writes)
        r.branches = ["main": branch(protected: false, checks: nil)]
        let v = try await load(r)
        #expect(v.standing == .green(.ready) && !v.filesUnknown && v.obstacle == nil)
        r.branches = ["main": branch(protected: false, checks: nil, canMerge: false)]
        #expect(try await load(r).obstacle == .notAllowedToMerge)
    }

    /// Every target has its own rule, and each target is asked about only once.
    @Test func eachTargetOnce() async throws {
        func into(_ n: Int, _ target: String) -> String { prJSON(n).replacingOccurrences(of: #""base":{"ref":"main"}"#, with: #""base":{"ref":"\#(target)"}"#) }
        var r = repo(.writes, prs: [prJSON(1), prJSON(2), into(3, "release/1"), into(4, "gone")])
        r.branches["release/1"] = branch(checks: ["missing"])
        install(["a/b": r])
        let v = Dictionary(uniqueKeysWithValues: try await gitea().load().pulls.map { ($0.pr.number, $0) })
        #expect(v[1]?.obstacle == nil && v[2]?.obstacle == nil && v[3]?.obstacle == .checkMissing("missing"))
        #expect(v[4]?.obstacle == .requiredUnknown)
        #expect(paths().filter { $0.contains("/branches/") }.sorted() == ["a/b/branches/gone", "a/b/branches/main", "a/b/branches/release/1"])
    }

    /// Only Gitea's clear no leads to the other way. In an outage the app would otherwise know nothing about protected files.
    @Test(arguments: [404, 500, 502]) func outageIsNotANo(_ code: Int) async throws {
        var r = repo(.writes)
        r.broken = ["branch_protections": code]
        #expect(try await load(r).obstacle == .requiredUnknown)
        #expect(count("a/b/branches/main") == 0)
    }

    /// If something is missing in the answer, none of it counts.
    @Test(arguments: ["protected", "required_approvals", "enable_status_check", "user_can_merge"])
    func incompleteBranch(_ field: String) async throws {
        var r = repo(.writes)
        r.branches = ["main": branch().replacingOccurrences(of: "\"\(field)\"", with: "\"x\"")]
        #expect(try await load(r).obstacle == .requiredUnknown)
        r.broken["branches/main"] = 500
        #expect(try await load(r).obstacle == .requiredUnknown)
    }

    /// Someone who administers but is not on the list of those who may merge: Only the branch says that.
    @Test func mergeListAsksTheBranch() async throws {
        var r = repo(.administers, canMerge: true, more: "")
        r.rules = rules(#","enable_merge_whitelist":true"#)
        #expect(try await load(r).obstacle == nil)
        #expect(count("a/b/branches/main") == 1)
        r.branches = [:]
        #expect(try await load(r).obstacle == .requiredUnknown)
    }

    /// Also a single pull request from a notification, and refreshing the open one.
    @Test func singleAndRefreshed() async throws {
        var r = repo(.writes, approvals: 1, reviews: [review(1, "APPROVED")])
        r.foreign = true
        install(["a/b": r])
        let g = gitea()
        let v = try #require(try await g.load(RepoLevels(server: ""), including: ["a/b#1"]).pulls.first)
        #expect(v.obstacle == nil)
        // Dismissed by now: The approvals come anew with every refresh, the rule does not.
        r.reviews = [review(1, "APPROVED", dismissed: true)]
        install(["a/b": r])
        let w = try await g.refresh(v)
        #expect(w.obstacle == .approvalsMissing(1) && w.filesUnknown)
        #expect(!paths().contains { $0.contains("branch") })
    }

    // MARK: Approvals

    @Test(arguments: Perspective.allCases) func approvalsAreMissing(_ s: Perspective) async throws {
        let none = try await load(repo(s, approvals: 2))
        #expect(none.obstacle == .approvalsMissing(2) && none.standing == .approvalsMissing(2) && none.group == .waitingForChecks)
        #expect(none.light == .init(color: .orange, standing: .approvalsMissing(2)) && none.reason == nil && none.step() == nil)
        // Comments, dismissed ones and those without weight do not count.
        let one = try await load(repo(s, approvals: 2, reviews: [
            review(1, "APPROVED"), review(2, "APPROVED", isValid: false), review(3, "APPROVED", dismissed: true), review(4, "COMMENT"),
            review(5, "REQUEST_REVIEW"), review(6, "SOMETHING_NEW"),
        ]))
        #expect(one.obstacle == .approvalsMissing(1))
        let enough = try await load(repo(s, approvals: 2, reviews: [review(1, "APPROVED"), review(2, "APPROVED", stale: true)]))
        #expect(enough.obstacle == nil && enough.group == .waitingForYou)
    }

    /// What depends on the checks comes first.
    @Test(arguments: Perspective.allCases) func checksComeFirst(_ s: Perspective) async throws {
        var r = repo(s, checks: ["missing"], approvals: 1)
        #expect(try await load(r).obstacle == .checkMissing("missing"))
        r.checks = [#"{"id":1,"context":"ci","status":"failure","description":null}"#]
        #expect(try await load(r).obstacle == .checkFailed("ci"))
    }

    /// The label does not help as long as a human still has to approve.
    @Test(arguments: Perspective.allCases) func labelDoesNotReplaceApproval(_ s: Perspective) async throws {
        let auto = prJSON(1, addition: #","labels":[{"name":"auto"}]"#).replacingOccurrences(of: #""labels":null,"#, with: "")
        #expect(try await load(repo(s, approvals: 1, prs: [auto])).group(automatic: ["auto"]) == .waitingForChecks)
        #expect(try await load(repo(s, approvals: 1, reviews: [review(1, "APPROVED")], prs: [auto])).group(automatic: ["auto"]) == .automatic)
    }

    /// Stale only stops counting if the rule says so. Without admin rights that cannot be seen.
    @Test func staleApproval() async throws {
        let old = [review(1, "APPROVED", stale: true)]
        #expect(try await load(repo(.administers, approvals: 1, reviews: old, more: #","ignore_stale_approvals":true"#)).obstacle == .approvalsMissing(1))
        #expect(try await load(repo(.administers, approvals: 1, reviews: old, more: #","ignore_stale_approvals":false"#)).obstacle == nil)
        #expect(try await load(repo(.writes, approvals: 1, reviews: old)).obstacle == nil)
    }

    @Test(arguments: Perspective.allCases) func changesRequested(_ s: Perspective) async throws {
        let locks = #","block_on_rejected_reviews":true"#
        let v = try await load(repo(s, approvals: 1, reviews: [review(1, "APPROVED"), review(2, "REQUEST_CHANGES")], more: locks))
        #expect(v.obstacle == .changesRequested && v.standing == .changesRequested && v.group == .needsWork)
        #expect(v.light == .init(color: .red, standing: .changesRequested) && v.reason == nil)
        for dropped in [review(2, "REQUEST_CHANGES", isValid: false), review(2, "REQUEST_CHANGES", dismissed: true)] {
            #expect(try await load(repo(s, approvals: 1, reviews: [review(1, "APPROVED"), dropped], more: locks)).obstacle == nil)
        }
    }
    /// If the rule explicitly says that this does not block, it does not block in the app either.
    @Test func requestedChangesWithoutConsequences() async throws {
        let p = [review(1, "APPROVED"), review(2, "REQUEST_CHANGES")]
        #expect(try await load(repo(.administers, approvals: 1, reviews: p, more: #","block_on_rejected_reviews":false"#)).obstacle == nil)
    }

    /// An override bypasses every rule. So there never is one as long as an approval is missing.
    @Test func noOverrideWithoutApproval() async throws {
        var r = repo(.administers)
        r.rules = #"[{"rule_name":"main","protected_file_patterns":"secret/**","block_admin_merge_override":false,"required_approvals":1}]"#
        #expect(try await load(r).route == .blocked(.approvalsMissing(1)))
        r.reviews = [review(1, "APPROVED")]
        #expect(try await load(r).route == .withOverride)
        r.reviews.append(review(2, "REQUEST_CHANGES"))
        #expect(try await load(r).route == .blocked(.changesRequested))
    }

    /// Gitea counts pending reviews of others, but does not show them.
    @Test func hiddenReviewsAreNoOutage() async throws {
        let n = FakeGitea(repos: ["a/b": repo(.writes, approvals: 1, reviews: [review(1, "APPROVED")])])
        FakeServer.install { r in
            var (code, header, data) = n.answer(r)
            if r.url!.path().hasSuffix("/reviews") { header["X-Total-Count"] = "2" }
            return (code, header, data)
        }
        let e = try await gitea().load()
        #expect(e.notLoaded.isEmpty && e.pulls.first?.obstacle == nil)
    }
    @Test func reviewsFail() async throws {
        var r = repo(.writes, approvals: 1, prs: [prJSON(1), prJSON(2)])
        r.broken["1/reviews"] = 500
        install(["a/b": r])
        let e = try await gitea().load()
        #expect(e.notLoaded == ["a/b#1"] && e.pulls.map(\.id) == ["a/b#2"])
    }

    // MARK: Conflict, or just not checked for a long time

    private static func pr(_ n: Int = 1, conflict: Bool, base: String = "m1", addition: String = "") -> String {
        prJSON(n, addition: addition).replacingOccurrences(of: #""mergeable":true"#, with: #""mergeable":\#(!conflict)"#)
            .replacingOccurrences(of: #""base":{"ref":"main"}"#, with: #""base":{"ref":"main","sha":"\#(base)"}"#)
    }
    /// Like Gitea: Only fetching the single pull request triggers the check. From the `from`-th fetch on the result is there, in the list as well.
    private func makeOld(ab: Int, base: String = "m1", addition: String = "") {
        let old = FakeGitea(repos: ["a/b": .init(prs: [Self.pr(conflict: true, base: base, addition: addition), Self.pr(2, conflict: false, base: base)])])
        let new = FakeGitea(repos: ["a/b": .init(prs: [Self.pr(conflict: false, base: base, addition: addition), Self.pr(2, conflict: false, base: base)])])
        FakeServer.install { r in (count("a/b/pulls/1") >= ab ? new : old).answer(r) }
    }

    @Test(arguments: [1, 2]) func oldPullIsCheckedAgain(ab: Int) async throws {
        makeOld(ab: ab)
        let v = try await gitea().load().pulls
        #expect(v.count == 2 && v.allSatisfy { $0.obstacle == nil })
        #expect(count("a/b/pulls/1") == ab && count("a/b/pulls/2") == 0)
    }

    /// A real conflict stays one and costs only once, until something happens on one of the two branches.
    @Test func realConflictCostsOnlyOnce() async throws {
        let k = ConflictList()
        for (base, fetches) in [("m1", 2), ("m1", 0), ("m2", 2), ("m2", 0)] {
            makeOld(ab: .max, base: base)
            let v = try #require(try await gitea(k).load().pulls.first { $0.pr.number == 1 })
            #expect(v.standing == .conflict && v.group == .needsWork)
            #expect(count("a/b/pulls/1") == fetches, "\(base)")
        }
    }

    /// For a draft it always says `false` there.
    @Test func draftIsNotAskedAgain() async throws {
        makeOld(ab: .max, addition: #","draft":true"#)
        #expect(try await gitea().load().pulls.first { $0.pr.number == 1 }?.standing == .draft)
        #expect(count("a/b/pulls/1") == 0)
    }

    /// A recheck that fails costs no pull request, and the next time it loads, the app asks again.
    @Test func failedRecheck() async throws {
        let n = FakeGitea(repos: ["a/b": .init(prs: [Self.pr(conflict: true)], broken: ["pulls/1": 502])]), k = ConflictList()
        for _ in 1...2 {
            FakeServer.install { n.answer($0) }
            let e = try await gitea(k).load()
            #expect(e.pulls.first?.standing == .conflict && e.notLoaded.isEmpty && count("a/b/pulls/1") == 1)
        }
    }

    /// Someone can close it between the list and the recheck.
    @Test func closedMeanwhile() async throws {
        let open = FakeGitea(repos: ["a/b": .init(prs: [Self.pr(conflict: true), prJSON(2)])])
        let closed = Self.pr(conflict: true, addition: #","state":"closed""#)
        FakeServer.install { r in r.url!.path().hasSuffix("/pulls/1") ? (200, [:], Data(closed.utf8)) : open.answer(r) }
        let e = try await gitea().load()
        #expect(e.pulls.map(\.id) == ["a/b#2"] && e.closed == ["a/b#1"] && e.notLoaded.isEmpty)
    }

    /// Pull requests loaded on their own and reading before a merge go the same way, without one fetch too many.
    @Test func singleAndBeforeMerging() async throws {
        makeOld(ab: 2)
        var s = RepoLevels(server: "")
        s.set("a/b", .hidden)
        let v = try #require(try await gitea().load(s, including: ["a/b#1"]).pulls.first)
        #expect(v.obstacle == nil && count("a/b/pulls/1") == 2)
        makeOld(ab: 2)
        #expect(try await gitea().fresh(v).obstacle == nil)
        #expect(count("a/b/pulls/1") == 2)
    }
} }
