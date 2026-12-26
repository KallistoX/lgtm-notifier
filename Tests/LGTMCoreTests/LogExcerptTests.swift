import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import LGTMCore

private func step(_ name: String, _ result: String, _ from: String, _ until: String) -> String {
    #"{"name":"\#(name)","number":0,"status":"completed","conclusion":"\#(result)","started_at":"2026-12-23T\#(from)Z","completed_at":"2026-12-23T\#(until)Z"}"#
}
/// A red job whose step "Tests" ran from 09:00:10 to 09:00:20.
private func job(_ allSteps: [String]? = nil) throws -> Job {
    let s = allSteps ?? [step("Fetch", "success", "09:00:00", "09:00:10"), step("Tests", "failure", "09:00:10", "09:00:20")]
    return try giteaDecoder().decode(Job.self, from: Data(#"{"id":9,"html_url":"x","status":"completed","conclusion":"failure","steps":[\#(s.joined(separator: ","))]}"#.utf8))
}
private func log(_ lines: [(String, String)]) -> Data { Data(lines.map { "2026-12-23T\($0.0).1234567Z \($0.1)\n" }.joined().utf8) }
private func read(_ d: Data, cutOff: Bool = false, _ j: Job? = nil) throws -> LogExcerpt { LogExcerpt(d, cutOff: cutOff, job: try j ?? job()) }
private func texts(_ s: LogExcerpt) -> [String] { s.lines.map(\.text) }

@Suite struct LogExcerptTests {
    /// After the error message the runner still cleans up. So the end of the log is not the place.
    @Test func oneErrorMessage() throws {
        let s = try read(log([("09:00:11", "test_a PASSED"), ("09:00:12", "test_b FAILED"), ("09:00:13", "##[error]Process completed with exit code 1."),
                               ("09:00:14", "Cleaning up container"), ("09:00:15", "Job failed")]))
        #expect(s.kind == .error && !s.isTruncated)
        #expect(texts(s) == ["test_a PASSED", "test_b FAILED", "Process completed with exit code 1."])
        #expect(s.lines.map(\.isRed) == [false, false, true])
    }

    /// If there is only one, the clock does not count. The runner's may be wrong.
    @Test func wrongClockDoesNoHarm() throws {
        #expect(try read(log([("04:00:00", "a"), ("04:00:01", "##[error]b"), ("04:00:02", "c")])).kind == .error)
    }

    /// A step with `continue-on-error` also reports an error, but counts as successful.
    @Test func severalErrorMessages() throws {
        let before = try read(log([("09:00:05", "##[error]whatever"), ("09:00:15", "x"), ("09:00:16", "##[error]real"), ("09:00:40", "##[error]whatever again")]))
        #expect(before.kind == .error && texts(before) == ["whatever", "x", "real"])
        #expect(before.lines.map(\.isRed) == [false, false, true])
        // Two seconds of tolerance: Gitea names no fractions, and the clocks never agree completely.
        #expect(try texts(read(log([("09:00:05", "##[error]whatever"), ("09:00:21", "##[error]real")]))).last == "real")
    }

    @Test func uncertainPlaceMeansTheLastOne() throws {
        let two = try read(log([("09:00:12", "##[error]a"), ("09:00:13", "##[error]b")]))
        #expect(two.kind == .lastError && texts(two).last == "b")
        let none = try read(log([("04:00:12", "##[error]a"), ("04:00:13", "##[error]b"), ("04:00:14", "c")]))
        #expect(none.kind == .lastError && texts(none).last == "b")
        // Preparing already failed, no step is red.
        let without = try read(log([("09:00:12", "##[error]a"), ("09:00:13", "##[error]b")]), job([step("Tests", "cancelled", "09:00:10", "09:00:20")]))
        #expect(without.kind == .lastError && texts(without).last == "b")
    }

    @Test func theEndIfThereIsNoErrorMessage() throws {
        let s = try read(log([("09:00:11", "a"), ("09:00:12", "Job failed"), ("09:00:12", "")]))
        #expect(s.kind == .end && texts(s) == ["a", "Job failed"] && !s.lines.contains(where: \.isRed))
        #expect(try read(Data()).lines.isEmpty)
        // In the middle of the line it is not a message.
        #expect(try read(log([("09:00:11", "echo ##[error]x")])).kind == .end)
    }

    /// Loaded from the end: The first line is half, and nobody knows whether there is another message before it.
    @Test func cutOff() throws {
        let half = Data("lf a line\n".utf8)
        let certain = try read(half + log([("09:00:12", "a"), ("09:00:13", "##[error]b")]), cutOff: true)
        #expect(certain.kind == .error && texts(certain) == ["a", "b"] && certain.isTruncated)
        #expect(try read(half + log([("09:05:13", "##[error]b")]), cutOff: true).kind == .lastError)
    }

    @Test(arguments: [
        ("\u{1B}[31mred\u{1B}[0m and \u{1B}[1;32mgreen\u{1B}[m", "red and green"), ("\u{1B}]8;;https://x.test\u{7}Link\u{1B}]8;;\u{1B}\\", "Link"),
        ("10%\r50%\r100%", "100%"), ("Windows\r", "Windows"), ("a\tb", "a    b"), ("a\u{0}\u{8}b", "ab"),
        // Reverses the writing direction and would make text look different from what it is.
        ("a\u{202E}b\u{2066}c\u{200F}", "abc"), ("Zero\u{200B}width", "Zerowidth"), ("👩‍💻 ü 日本", "👩‍💻 ü 日本"),
        ("<b>[x](https://y.test)</b>", "<b>[x](https://y.test)</b>"),
        ("::group::Run make", "Run make"), ("##[group]Run make", "Run make"),
    ]) func cleanText(raw: String, wanted: String) throws {
        #expect(try texts(read(log([("09:00:11", raw)]))) == [wanted])
    }

    @Test func endOfGroupIsDropped() throws {
        #expect(try texts(read(log([("09:00:11", "a"), ("09:00:11", "::endgroup::"), ("09:00:11", "##[endgroup]"), ("09:00:12", "b")]))) == ["a", "b"])
    }

    @Test func withoutTimestampsAndWithBrokenCharacters() throws {
        #expect(try texts(read(Data("just text\n".utf8))) == ["just text"])
        #expect(try texts(read(Data([0x61, 0xFF, 0x62, 0x0A]))) == ["a\u{FFFD}b"])
    }

    @Test func hugeLine() throws {
        let t = try #require(try texts(read(log([("09:00:11", String(repeating: "x", count: 60_000))]))).first)
        #expect(t.count == 501 && t.hasSuffix("…"))
    }

    @Test func manyLines() throws {
        let s = try read(log((1...5000).map { ("09:00:11", "z\($0)") } + [("09:00:12", "##[error]b")]))
        #expect(s.lines.count == LogExcerpt.maxLines && s.isTruncated && s.lines.last?.text == "b" && s.lines.first?.text != "z1")
    }

    @Test func shortLeavesOutBlankLines() throws {
        let s = try read(log([("09:00:11", "a"), ("09:00:11", "b"), ("09:00:11", ""), ("09:00:11", "c"), ("09:00:11", " "), ("09:00:12", "##[error]d")]))
        #expect(s.short.map(\.text) == ["b", "c", "d"])
    }

    @Test func sampleHasAnExcerptForEveryRedOne() async throws {
        let b = SampleSource()
        var seen = 0
        for v in try await b.load().pulls {
            for k in v.cards where k.check.state == .red {
                guard let l = k.link else { continue }
                let j = try await b.job(v, l), s = try await b.excerpt(v, l, j)
                #expect(j.needsLog && s.kind == .error && s.lines.count > 5, "\(v.id) \(k.check.context)")
                seen += 1
            }
        }
        #expect(seen > 1)
    }
}

extension NetworkTests { @Suite struct LogTests {
    private let link = JobLink(run: 7, job: 9)
    private func fetch() async throws -> LogExcerpt {
        let pr = try giteaDecoder().decode(PullRequest.self, from: Data("""
        {"number":1,"title":"t","html_url":"https://git.test/a/b/pulls/1","created_at":"2026-12-20T10:00:00Z","updated_at":"2026-12-20T10:00:00Z",
         "user":{"login":"a"},"head":{"sha":"s","ref":"b"},"base":{"ref":"main"}}
        """.utf8))
        return try await Gitea(base: URL(string: "https://git.test")!, token: "secret", account: 7, configuration: fakeNetwork)
            .excerpt(Pull(repo: "a/b", pr: pr, checks: [], files: nil, protection: .unprotected), link, job())
    }
    private func ranges() -> [String?] { FakeServer.requests.map { $0.value(forHTTPHeaderField: "Range") } }

    @Test func onlyTheEnd() async throws {
        FakeServer.install { _ in (206, ["Content-Range": "bytes 100-299/300"], Data("lb\n".utf8) + log([("09:00:12", "a"), ("09:00:13", "##[error]b")])) }
        let s = try await fetch()
        #expect(s.kind == .error && s.isTruncated && s.lines.map(\.text) == ["a", "b"])
        #expect(ranges() == ["bytes=-262144"])
        let r = try #require(FakeServer.requests.first)
        #expect(r.httpMethod == "GET" && r.url?.host() == "git.test" && r.url?.path() == "/api/v1/repos/a/b/actions/jobs/9/logs")
    }

    @Test func smallLogIsComplete() async throws {
        FakeServer.install { _ in (206, ["Content-Range": "bytes 0-99/100"], log([("09:00:12", "a"), ("09:00:13", "##[error]b")])) }
        let s = try await fetch()
        #expect(!s.isTruncated && s.lines.count == 2)
    }

    /// If cleaning up writes a lot, the message is further up. Then once more, but only once.
    @Test func loadOnceMore() async throws {
        FakeServer.install { r in
            let far = r.value(forHTTPHeaderField: "Range") == "bytes=-4194304"
            return (206, ["Content-Range": "bytes 9-99/100"], Data("x\n".utf8) + log((far ? [("09:00:13", "##[error]b")] : []) + [("09:00:14", "End")]))
        }
        #expect(try await fetch().lines.last?.text == "b")
        #expect(ranges() == ["bytes=-262144", "bytes=-4194304"])
        FakeServer.install { _ in (206, ["Content-Range": "bytes 9-99/100"], Data("x\n".utf8) + log([("09:00:14", "End")])) }
        #expect(try await fetch().kind == .end)
        #expect(ranges().count == 2)
    }

    /// Not every server in front of Gitea knows `Range`. Then everything comes, and the first line is complete.
    @Test func rangeIgnored() async throws {
        FakeServer.install { _ in (200, [:], log([("09:00:12", "a"), ("09:00:14", "End")])) }
        let s = try await fetch()
        #expect(s.kind == .end && !s.isTruncated && s.lines.map(\.text) == ["a", "End"])
        #expect(ranges().count == 1)
    }

    @Test(arguments: [(403, FetchError.noActions), (404, .noLog), (500, .http(500))])
    func events(code: Int, wanted: FetchError) async throws {
        FakeServer.install { _ in (code, [:], Data()) }
        await #expect(throws: wanted) { try await fetch() }
    }

    /// Only the log comes in parts. Half a list would be a gap.
    @Test func partsOnlyForTheLog() async throws {
        FakeServer.install { _ in (206, [:], Data("[]".utf8)) }
        await #expect(throws: FetchError.http(206)) { try await Gitea(base: URL(string: "https://git.test")!, token: "x", account: 7, configuration: fakeNetwork).load() }
    }
} }
