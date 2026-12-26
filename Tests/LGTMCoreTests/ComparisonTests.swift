import Foundation
import Testing
@testable import LGTMCore

/// Swift decides about thousands of invented pull requests, and `notifier/tests/comparison.rs` has to decide the same. What they disagree about becomes a
/// case in `cases/`.
@Suite struct ComparisonTests {
    static let environment = ProcessInfo.processInfo.environment
    /// The commit, in the CI. The same one always gives the same pull requests.
    static let seed = environment["COMPARISON_SEED"] ?? "local"
    /// Before a new version the CI takes 20,000.
    private static let pulls = environment["COMPARISON_PULLS"].map { Int($0)! } ?? 5000
    private static let sequences = pulls / 20, settings = 300
    /// As often as this, everything that can come out has to come out, otherwise the comparison says nothing about it.
    private static let enough = pulls / 200

    private static func source(_ folder: String, _ suffix: String) throws -> String {
        let all = try FileManager.default.contentsOfDirectory(atPath: repoFolder.appending(path: folder).path).filter { $0.hasSuffix(suffix) }.sorted()
        try #require(all.count >= 5)
        return try all.map { try String(contentsOf: repoFolder.appending(path: "\(folder)/\($0)"), encoding: .utf8) }.joined(separator: "\n")
    }
    private static func inventor(_ purpose: String) throws -> Inventor {
        try Inventor(seed: "\(seed) \(purpose)", .init(source("Sources/LGTMCore/Rules", ".swift")), .init(source("notifier/src/rules", ".rs")))
    }
    /// Some at a time, each with its own chance, so that several processors can work on them.
    private static func answered(_ purpose: String, _ n: Int, by size: Int, _ make: @escaping @Sendable (inout Inventor, Int) -> [String: Any]) async throws -> [Data] {
        let blocks = (n + size - 1) / size
        return try await withThrowingTaskGroup(of: (Int, [Data]).self) { g in
            for b in 0..<blocks {
                g.addTask {
                    var i = try inventor("\(purpose) \(b)"), lines: [Data] = []
                    for k in b * size..<min(n, (b + 1) * size) { lines.append(try JSONSerialization.data(withJSONObject: await CaseFile.answered(make(&i, k)), options: .sortedKeys)) }
                    return (b, lines)
                }
            }
            return try await g.reduce(into: [:]) { $0[$1.0] = $1.1 }.sorted { $0.key < $1.key }.flatMap(\.value)
        }
    }
    private static func object(_ d: Data) throws -> [String: Any] { try #require(JSONSerialization.jsonObject(with: d) as? [String: Any]) }

    @Test func everythingIsWrittenDownForRust() async throws {
        async let a = Self.answered("pulls", Self.pulls, by: 500) { $0.pullRequest($1) }
        async let b = Self.answered("sequences", Self.sequences, by: 25) { $0.sequence($1) }
        let (pulls, sequences) = try await (a, b)
        var i = try Self.inventor("settings")
        let settings = try (0..<Self.settings).map { _ in
            let s = i.settings()
            #expect(Self.empty(s) == [], "Rust would not get to see this")
            return try JSONSerialization.data(withJSONObject: ["settings": JSONSerialization.jsonObject(with: JSONEncoder().encode(s))])
        }

        var often: [String: Int] = [:], fields: [String: Int] = [:]
        for d in pulls {
            let c = try Self.object(d), e = try #require(c["expect"] as? [String: Any])
            for r in Self.results(e) { often[r, default: 0] += 1 }
            for (k, v) in c where Self.roots.contains(k) { Self.present(v, k, &fields) }
        }
        for d in sequences {
            for look in try #require(try Self.object(d)["looks"] as? [[String: Any]]) {
                let e = try #require(look["expect"] as? [String: Any]), due = e["due"] as? [String] ?? []
                for r in due.isEmpty ? ["nothing is due"] : due.map({ "due: \($0.prefix { $0 != " " })" }) { often[r, default: 0] += 1 }
                if e["lookAgain"] != nil { often["look again", default: 0] += 1 }
            }
        }
        #expect(Set(often.keys) == Self.possible, "Is there something new that can come out?")
        for r in Self.possible.sorted() { #expect(often[r, default: 0] >= Self.enough, "\(r) comes out too rarely") }
        for f in try Self.asked().sorted() { #expect(fields[f, default: 0] >= Self.enough, "The rules ask for \(f), and the invented answers do not have it. That belongs in Inventor.swift") }
        print("COMPARISON seed \(Self.seed):", often.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))
        if let file = Self.environment["COMPARISON_FILE"] {
            try Data((pulls + sequences + settings).joined(separator: Data("\n".utf8))).write(to: URL(filePath: file))
        }
    }

    // MARK: What came out

    private static let possible: Set = ["step merge", "step protected", "step none", "ready", "red", "automatic", "unknown rules", "unknown files", "unreadable", "title of an update", "title of the pull request",
                                        "checks none", "checks green", "checks skipped", "checks one failed", "checks several failed", "checks not mentioned",
                                        "due: new", "due: ready", "due: red", "nothing is due", "look again"]
    private static func results(_ e: [String: Any]) -> [String] {
        if e["unreadable"] != nil { return ["unreadable"] }
        let checks = e["checks"] as? String ?? "?", title = e["title"] as? String ?? "?"
        let failed = checks.wholeMatch(of: /\d+ failed/) != nil ? "several failed" : checks.hasSuffix(" failed") ? "one failed" : checks
        return ["step \(e["step"] ?? "?")", "checks \(failed)", title.contains(" → ") ? "title of an update" : "title of the pull request"]
            + ["ready", "red", "automatic"].filter { e[$0] as? Bool == true } + (e["unknown"] as? [String] ?? []).map { "unknown \($0)" }
    }

    // MARK: Which fields

    private static let roots: Set = ["pull", "checks", "files", "reviews", "rules", "branch"]
    /// "pull.head.sha"
    private static func present(_ v: Any, _ path: String, _ found: inout [String: Int]) {
        if let a = v as? [Any] { a.forEach { present($0, path, &found) } }
        else if let o = v as? [String: Any] { for (k, v) in o where !(v is NSNull) { found["\(path).\(k)", default: 0] += 1; present(v, "\(path).\(k)", &found) } }
    }
    /// What the code really asks for while it reads an answer.
    static func asked() throws -> Set<String> {
        let log = AskedFields.Log(), pull = Inventor.raw.merging(["labels": [["name": "x"]], "merged_by": ["login": "x"], "merged_at": "2026-12-22T12:00:00Z",
                                                                 "base": ["ref": "main", "repo": ["full_name": "a/b"], "sha": "b"]] as [String: Any]) { $1 }
        try log.ask(PullRequest.self, "pull", pull)
        try log.ask(Check.self, "checks", ["id": 1, "context": "ci", "status": "success"])
        try log.ask(ChangedFile.self, "files", ["filename": "a", "status": "changed", "additions": 1, "deletions": 1])
        try log.ask(Review.self, "reviews", ["id": 1, "state": "APPROVED"])
        try log.ask(BranchProtection.self, "rules", [:])
        try log.ask(Branch.self, "branch", ["protected": true, "required_approvals": 1, "enable_status_check": true, "user_can_merge": true, "commit": ["id": "b"]])
        return log.fields
    }
    @Test func noticesWhatIsAsked() throws {
        let asked = try Self.asked()
        #expect(asked.isSuperset(of: ["pull.mergeable", "pull.base.repo.full_name", "pull.labels.name", "pull.created_at", "pull.html_url", "branch.commit.id", "rules.required_approvals", "reviews.stale"]))
        #expect(asked.count > 40)
    }

    // MARK: Settings

    /// Where there is nothing in it: `nil` and empty lists.
    private static func empty(_ v: Any, _ path: String = "settings") -> [String] {
        let m = Mirror(reflecting: v)
        if m.children.isEmpty { return m.displayStyle.map { [.optional, .collection, .set, .dictionary].contains($0) } == true ? [path] : [] }
        return m.children.flatMap { empty($0.value, "\(path).\($0.label ?? "")") }
    }
    @Test func noticesEmptySettings() {
        #expect(Self.empty(SenderSettings(number: 1, publicKey: Data([1]), choice: SenderChoice(NotificationChoice(), RepoLevels(server: ""), AutomaticLabels(server: "")), acceptedSender: nil)).count == 5)
    }
}

/// Reads like `JSONDecoder` and writes down every field that someone asks for, whether it is there or not.
enum AskedFields {
    final class Log: @unchecked Sendable {
        var fields: Set<String> = []
        func ask<T: Decodable>(_ t: T.Type, _ root: String, _ sample: [String: Any]) throws {
            let d = giteaDecoder()
            d.userInfo[key] = Purpose(log: self, root: root)
            _ = try d.decode(Reading<T>.self, from: JSONSerialization.data(withJSONObject: sample))
        }
    }
    struct Purpose: @unchecked Sendable { let log: Log, root: String }
    static let key = CodingUserInfoKey(rawValue: "asked")!

    struct Reading<T: Decodable>: Decodable {
        init(from d: any Decoder) throws { _ = try T(from: Recorder(inner: d, purpose: d.userInfo[key] as! Purpose)) }
    }
    private struct Recorder: Decoder {
        let inner: any Decoder, purpose: Purpose
        var codingPath: [any CodingKey] { inner.codingPath }
        var userInfo: [CodingUserInfoKey: Any] { inner.userInfo }
        func container<K: CodingKey>(keyedBy: K.Type) throws -> KeyedDecodingContainer<K> { KeyedDecodingContainer(Container(c: try inner.container(keyedBy: K.self), purpose: purpose)) }
        func unkeyedContainer() throws -> any UnkeyedDecodingContainer { try inner.unkeyedContainer() }
        func singleValueContainer() throws -> any SingleValueDecodingContainer { try inner.singleValueContainer() }
    }
    private struct Container<K: CodingKey>: KeyedDecodingContainerProtocol {
        let c: KeyedDecodingContainer<K>, purpose: Purpose
        var codingPath: [any CodingKey] { c.codingPath }
        var allKeys: [K] { c.allKeys }
        private func path(_ k: K) -> String { ([purpose.root] + (codingPath + [k]).filter { $0.intValue == nil }.map { RuleGuardTests.snake($0.stringValue) }).joined(separator: ".") }
        private func note(_ k: K) -> K { purpose.log.fields.insert(path(k)); return k }
        func contains(_ k: K) -> Bool { c.contains(note(k)) }
        func decodeNil(forKey k: K) throws -> Bool { try c.decodeNil(forKey: note(k)) }
        func decode(_ t: Bool.Type, forKey k: K) throws -> Bool { try c.decode(t, forKey: note(k)) }
        func decode(_ t: String.Type, forKey k: K) throws -> String { try c.decode(t, forKey: note(k)) }
        func decode(_ t: Double.Type, forKey k: K) throws -> Double { try c.decode(t, forKey: note(k)) }
        func decode(_ t: Float.Type, forKey k: K) throws -> Float { try c.decode(t, forKey: note(k)) }
        func decode(_ t: Int.Type, forKey k: K) throws -> Int { try c.decode(t, forKey: note(k)) }
        func decode(_ t: Int8.Type, forKey k: K) throws -> Int8 { try c.decode(t, forKey: note(k)) }
        func decode(_ t: Int16.Type, forKey k: K) throws -> Int16 { try c.decode(t, forKey: note(k)) }
        func decode(_ t: Int32.Type, forKey k: K) throws -> Int32 { try c.decode(t, forKey: note(k)) }
        func decode(_ t: Int64.Type, forKey k: K) throws -> Int64 { try c.decode(t, forKey: note(k)) }
        func decode(_ t: UInt.Type, forKey k: K) throws -> UInt { try c.decode(t, forKey: note(k)) }
        func decode(_ t: UInt8.Type, forKey k: K) throws -> UInt8 { try c.decode(t, forKey: note(k)) }
        func decode(_ t: UInt16.Type, forKey k: K) throws -> UInt16 { try c.decode(t, forKey: note(k)) }
        func decode(_ t: UInt32.Type, forKey k: K) throws -> UInt32 { try c.decode(t, forKey: note(k)) }
        func decode(_ t: UInt64.Type, forKey k: K) throws -> UInt64 { try c.decode(t, forKey: note(k)) }
        func decode<T: Decodable>(_ t: T.Type, forKey k: K) throws -> T {
            // The decoder has its own way for these two.
            if t == Date.self || t == URL.self { return try c.decode(t, forKey: note(k)) }
            if let list = t as? any List.Type {
                var u = try c.nestedUnkeyedContainer(forKey: note(k))
                return try list.read { u.isAtEnd ? nil : Recorder(inner: try u.superDecoder(), purpose: purpose) } as! T
            }
            return try T(from: Recorder(inner: c.superDecoder(forKey: note(k)), purpose: purpose))
        }
        func nestedContainer<N: CodingKey>(keyedBy t: N.Type, forKey k: K) throws -> KeyedDecodingContainer<N> { try c.nestedContainer(keyedBy: t, forKey: note(k)) }
        func nestedUnkeyedContainer(forKey k: K) throws -> any UnkeyedDecodingContainer { try c.nestedUnkeyedContainer(forKey: note(k)) }
        func superDecoder() throws -> any Decoder { try c.superDecoder() }
        func superDecoder(forKey k: K) throws -> any Decoder { try c.superDecoder(forKey: note(k)) }
    }
}
private protocol List { static func read(_ next: () throws -> (any Decoder)?) throws -> Self }
extension Array: List where Element: Decodable {
    fileprivate static func read(_ next: () throws -> (any Decoder)?) throws -> Self {
        var all: Self = []
        while let d = try next() { all.append(try Element(from: d)) }
        return all
    }
}
