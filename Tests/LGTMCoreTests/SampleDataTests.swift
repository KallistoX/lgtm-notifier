import Foundation
import Testing
@testable import LGTMCore

/// "View sample" shows this file to everyone who has the app. So nothing real may be in it.
@Suite struct SampleDataTests {
    private static let automatic: Set = ["automerge"]
    private static let day = SampleSource.recorded

    private func raw() throws -> String {
        try String(decoding: Data(contentsOf: SampleSource.file), as: UTF8.self)
    }
    private func content() throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: SampleSource.file)) as? [String: Any])
    }
    /// Every text in the file, including the names of the fields.
    private func texts(_ x: Any) -> [String] {
        switch x {
        case let d as [String: Any]: d.flatMap { [$0.key] + texts($0.value) }
        case let a as [Any]: a.flatMap(texts)
        case let s as String: [s]
        default: []
        }
    }

    @Test func allReposAreInvented() throws {
        let d = try content()
        let repos = try #require(d["repos"] as? [String: Any])
        #expect(repos.count > 1)
        for name in repos.keys { #expect(name.hasPrefix("example/")) }
        for name in try #require(d["not_loaded"] as? [String]) { #expect(name.hasPrefix("example/")) }
    }

    /// It exists in English only, whatever language the app speaks.
    @Test func nothingIsGerman() throws {
        for t in try texts(content()) {
            #expect(!t.contains(/[ÄÖÜäöüß]|\b(der|das|und|oder|nicht|ist|wird|wartet|eine?|auf|zum|vom|beispiel)\b/.ignoresCase()), "\(t.prefix(80))")
        }
    }

    /// `.example` is reserved for examples, the address cannot belong to anyone.
    @Test func allLinksPointToTheExampleDomain() throws {
        var counts = 0
        for t in try texts(content()) {
            for m in t.matches(of: /[A-Za-z][A-Za-z0-9+.\-]*:\/\/([^\/\s"'<>()\[\]?#]*)/) {
                counts += 1
                #expect(m.1 == "git.example" || m.1.hasSuffix(".example"), "\(m.0)")
            }
        }
        #expect(counts > 50)
        for (name, r) in try #require(try content()["repos"] as? [String: [String: Any]]) {
            for p in ["pulls", "merged"].flatMap({ r[$0] as? [[String: Any]] ?? [] }) {
                let number = try #require(p["number"] as? Int)
                #expect(p["html_url"] as? String == "https://git.example/\(name)/pulls/\(number)")
            }
        }
    }

    @Test(arguments: ["kallisto", "homelab", "internal"]) func noRealTerms(_ isWord: String) throws {
        #expect(try !raw().localizedCaseInsensitiveContains(isWord))
        #expect(try texts(content()).allSatisfy { !$0.localizedCaseInsensitiveContains(isWord) })
    }

    @Test func noAddressesOfMachinesOrPeople() throws {
        for t in try texts(content()) {
            #expect(!t.contains(/\b\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}\b/), "IP address")
            #expect(!t.contains(/[\w.+\-]+@[\w\-]+\.[A-Za-z]{2,}/), "email address")
        }
    }

    /// Whatever the interface tells apart should also be visible without signing in.
    @Test func showsEveryStanding() async throws {
        let v = try await SampleSource(now: Self.day).load().pulls
        #expect(Set(v.map { $0.group(automatic: Self.automatic, now: Self.day) }) == Set(PullGroup.allCases))
        #expect(Set(v.flatMap(\.bumps).compactMap(\.kind)).isSuperset(of: ["major", "minor", "patch", "digest"]))
        #expect(v.contains { $0.bumps.count > 1 })
        #expect(v.contains { $0.standing(automatic: Self.automatic, now: Self.day) == .green(.protected) && $0.route == .withOverride })
        #expect(v.contains { $0.changesProtected && $0.waitsUntil(Self.day) != nil })
        #expect(v.contains { $0.standing(automatic: Self.automatic, now: Self.day) == .minimumAge(protected: false) })
        #expect(v.contains { $0.conflict } && v.contains { $0.redChecks.count > 1 })
        #expect(v.contains { $0.checks.count > 10 } && v.contains { $0.checks.contains { $0.state == .skipped } })
        #expect(v.contains { ($0.pr.body ?? "").count > 1500 })
        for l in [Standing.changesRequested, .approvalsMissing(1), .notAllowedToMerge, .green(.filesUnknown)] {
            #expect(v.contains { $0.standing(automatic: Self.automatic, now: Self.day) == l }, "\(l)")
        }
        for h in [Caution.majorUpdate, .breaking, .protected] { #expect(v.contains { $0.cautions.contains(h) }) }
    }
}
