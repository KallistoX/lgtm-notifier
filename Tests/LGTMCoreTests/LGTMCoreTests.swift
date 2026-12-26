import Foundation
import Testing
@testable import LGTMCore

private func pr(_ addition: String = "") throws -> PullRequest {
    try giteaDecoder().decode(PullRequest.self, from: Data("""
    {"number":1,"title":"t","html_url":"https://x.test/1","created_at":"2026-12-20T10:00:00+01:00",
     "updated_at":"2026-12-20T10:00:00Z","user":{"login":"a"},"head":{"sha":"abc","ref":"b"},"base":{"ref":"main"}\(addition)}
    """.utf8))
}
private func checks(_ s: [(String, String)]) -> [Check] { s.map { Check(context: $0.0, status: $0.1, description: "") } }
private let protection = BranchProtection(enableStatusCheck: true, statusCheckContexts: ["result*"],
                                  protectedFilePatterns: "a/policy/**;a/lint.nix")
private let automerge = #","labels":[{"name":"automerge"}]"#
private let automatic: Set = ["automerge"]
private let sampleDay = SampleSource.recorded
private func pull(_ s: [(String, String)], _ addition: String = "", files: [ChangedFile]? = [],
                     protection: BranchProtection? = protection) throws -> Pull {
    try Pull(repo: "a/b", pr: pr(addition), checks: checks(s), files: files, protection: protection)
}

@Test func greenWaitsForYou() throws {
    #expect(try pull([("result (pull_request)", "success"), ("x", "skipped")]).group(automatic: automatic) == .waitingForYou)
}
@Test func missingRequiredCheckIsNotReady() throws {
    #expect(try pull([("x", "success")]).group(automatic: automatic) == .waitingForChecks)
    #expect(try pull([]).group(automatic: automatic) == .waitingForChecks)
}
@Test func unknownStatusIsNeverGreen() throws {
    #expect(try pull([("result", "success"), ("x", "warning")]).group(automatic: automatic) == .waitingForChecks)
}
@Test func redBeatsAutomerge() throws {
    #expect(try pull([("result", "failure")], automerge).group(automatic: automatic) == .needsWork)
    #expect(try pull([("result", "pending")], automerge).group(automatic: automatic) == .automatic)
}
/// Only whoever uses a label knows what it means.
@Test func withoutAChoiceALabelIsJustALabel() throws {
    for choice: Set<String> in [[], ["Automerge"], ["auto"]] {
        #expect(try pull([("result", "pending")], automerge).group(automatic: choice) == .waitingForChecks)
        let v = try pull([("result", "success")], automerge)
        #expect(v.group(automatic: choice) == .waitingForYou)
        #expect(v.standing(automatic: choice) == .green(.ready))
    }
    #expect(try pull([("result", "success")], automerge).standing(automatic: ["x", "automerge"]) == .green(.automatic))
}
/// Automation cannot merge protected files, the label alone is not enough.
@Test func automergeWithAProtectedFileWaitsForYou() throws {
    let d = [ChangedFile(filename: "a/policy/x.rego", status: "changed", additions: 1, deletions: 1)]
    #expect(try pull([("result", "success"), ("waiting-period", "pending")], automerge, files: d).group(automatic: automatic) == .waitingForChecks)
    let mature = try pull([("result", "success"), ("waiting-period", "success")], automerge, files: d)
    #expect(mature.group(automatic: automatic) == .waitingForYou)
    #expect(mature.standing(automatic: automatic) == .green(.protected))
    #expect(try pull([("result", "failure")], automerge, files: d).group(automatic: automatic) == .needsWork)
}
@Test func protectedPinInTheSampleDoesNotMergeOnItsOwn() async throws {
    let v = try #require(try await SampleSource(now: sampleDay).load().pulls.first { $0.id == "example/toolshed#305" })
    #expect(v.changesProtected && v.pr.carries(automatic))
    #expect(v.group(automatic: automatic, now: sampleDay) == .scheduled)
    // Otherwise it looks like one that was forgotten: The label is there, after all.
    let timeout = try #require(v.waitsUntil(sampleDay))
    #expect(v.standing(automatic: automatic, now: sampleDay) == .waitsUntil(timeout, protected: true))
}
@Test func unprotectedScheduledOneOnlyNamesTheDate() async throws {
    let v = try #require(try await SampleSource(now: sampleDay).load().pulls.first { !$0.changesProtected && $0.group(automatic: [], now: sampleDay) == .scheduled })
    switch v.standing(automatic: [], now: sampleDay) {
    case .waitsUntil(_, protected: false), .minimumAge(protected: false): break
    case let others: Issue.record("\(others)")
    }
}
@Test func conflictOrStillChecking() throws {
    let v = try pull([("result", "success")], #","mergeable":false"#)
    #expect(v.group(automatic: automatic) == .needsWork)
    #expect(v.standing(automatic: automatic) == .conflict)
}
/// Gitea also reports `mergeable: false` for every draft.
@Test func draftIsNoConflict() throws {
    let v = try pull([("result", "success")], #","mergeable":false,"draft":true"#)
    #expect(v.group(automatic: automatic) == .waitingForChecks)
    #expect(v.standing(automatic: automatic) == .draft)
    #expect(try pull([("result", "success")], automerge + #","draft":true"#).group(automatic: automatic) == .waitingForChecks)
}
@Test func unknownProtectionIsNeverReady() throws {
    for addition in ["", automerge] {
        for s in [[("result", "success")], []] {
            let v = try pull(s, addition, files: nil, protection: nil)
            #expect(v.group(automatic: automatic) == .waitingForChecks)
            #expect(v.standing(automatic: automatic) == .requiredUnknown)
        }
        #expect(try pull([("result", "failure")], addition, protection: nil).group(automatic: automatic) == .needsWork)
    }
}
/// Otherwise a pull request without checks would be listed under "Waiting for you" although an approval is missing.
@Test func withoutChecksTheApprovalStillCounts() throws {
    let s = BranchProtection(requiredApprovals: 1)
    let v = try pull([], protection: s)
    #expect(v.group(automatic: automatic) == .waitingForChecks && v.standing(automatic: automatic) == .approvalsMissing(1))
    let only = try pull([], protection: BranchProtection(userCanMerge: false))
    #expect(only.group(automatic: automatic) == .waitingForChecks && only.standing(automatic: automatic) == .notAllowedToMerge)
    // Nobody asks for the date as long as the approval is missing.
    let scheduled = try Pull(repo: "a/b", pr: pr(), checks: [Check(context: "x", status: "pending", description: "until 2030-01-01")], files: nil, protection: s)
    #expect(scheduled.group(automatic: automatic) == .waitingForChecks && scheduled.standing(automatic: automatic) == .approvalsMissing(1))
}
@Test func noChecksIsNotAllGreen() throws {
    for addition in ["", automerge] {
        let v = try pull([], addition, protection: .unprotected)
        #expect(v.group(automatic: automatic) == .waitingForYou)
        #expect(v.standing(automatic: automatic) == .noChecks(protected: false))
    }
}
@Test func requiredOnlyCountsWhenTurnedOn() throws {
    let turnedOff = BranchProtection(enableStatusCheck: false, statusCheckContexts: ["ci"])
    #expect(try pull([("x", "success")], protection: turnedOff).group(automatic: automatic) == .waitingForYou)
    // Turned on without names: Gitea refuses the merge as long as not a single check has reported.
    let withoutNames = BranchProtection(enableStatusCheck: true, statusCheckContexts: nil)
    #expect(try pull([], protection: withoutNames).group(automatic: automatic) == .waitingForChecks)
    #expect(try pull([("x", "success")], protection: withoutNames).group(automatic: automatic) == .waitingForYou)
}
@Test func requiredPatternMatchesAcrossSlashes() throws {
    let s = BranchProtection(enableStatusCheck: true, statusCheckContexts: ["pre*"])
    #expect(try pull([("pre-deploy / result", "success")], protection: s).group(automatic: automatic) == .waitingForYou)
}
@Test func firstRuleCounts() {
    func rule(_ n: String) -> BranchProtection { BranchProtection(ruleName: n) }
    let rules = [rule("release/*"), rule("Main"), rule("**")]
    #expect(rules.rule(for: "main").ruleName == "Main")
    #expect(rules.rule(for: "release/1").ruleName == "release/*")
    #expect(rules.rule(for: "release/1/x").ruleName == "**")
    #expect([rule("main")].rule(for: "other") == .unprotected)
    #expect([rule("{main,dev}")].rule(for: "dev").ruleName == "{main,dev}")
}
@Test func pullKnowsItsRepo() throws {
    #expect(try pull([]).id == "a/b#1")
    #expect(try pull([]).repoName == "b")
}
@Test func protectedPaths() throws {
    #expect(protection.protects("a/policy/x/y.rego"))
    #expect(protection.protects("a/lint.nix"))
    #expect(!protection.protects("a/lintXnix"))
    #expect(!protection.protects("b/a/policy/x"))
    // For files, Gitea stops `*` at the dot, too.
    let star = BranchProtection(protectedFilePatterns: "a/*")
    #expect(star.protects("a/b"))
    #expect(!star.protects("a/b/c"))
    #expect(!star.protects("a/b.nix"))
}
@Test func pattern() {
    #expect(Glob.matches("abc", "a[a-c]?"))
    #expect(!Glob.matches("abc", "a[!b]c"))
    #expect(Glob.matches("a*c", #"a\*c"#) && !Glob.matches("abc", #"a\*c"#))
    #expect(Glob.matches("x.b", "x.{a,b}") && !Glob.matches("x.c", "x.{a,b}"))
    #expect(!Glob.matches("a", "[") && !Glob.matches("a", ""))
}
/// The sample data shows every state the list knows, and several repositories.
@Test func sampleLoadsCompletely() async throws {
    let e = try await SampleSource(now: sampleDay).load()
    let v = e.pulls
    #expect(Set(v.map(\.id)).count == v.count)
    #expect(Set(v.map(\.repo)).count > 1)
    #expect(Set(v.map { $0.group(automatic: automatic, now: sampleDay) }) == Set(PullGroup.allCases))
    for standing: Standing in [.noChecks(protected: false), .draft, .requiredUnknown, .conflict] {
        #expect(v.contains { $0.standing(automatic: automatic) == standing })
    }
    #expect(!e.notLoaded.isEmpty)
    for x in v { #expect(try await !SampleSource().files(x).isEmpty) }
}
@Test func shortTitle() async throws {
    let v = try await SampleSource().load().pulls
    #expect(v.first { $0.id == "example/toolshed#317" }?.pr.shortTitle == "update terraform cloudbuilder to v1.9.0")
}
@Test func sampleChecksCanBeToldApart() async throws {
    for v in try await SampleSource().load().pulls { #expect(Set(v.checks.map(\.id)).count == v.checks.count, "\(v.id)") }
}
