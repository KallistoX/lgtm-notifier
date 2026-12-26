import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A file from `cases/`: what Gitea answers and what has to come out of it. Whatever decides like the app has to pass every case, also a notifier in another
/// language. The format is described in `cases/README.md`. It lives here and not in the tests, so that the app's own tests can check the version it uses.
public struct CaseFile {
    public struct Problem: Error, CustomStringConvertible { public let description: String }
    private typealias Object = [String: Any]
    private let about: String, common: Object, cases: [Object]

    public init(_ data: Data) throws {
        let o = try Self.object(JSONSerialization.jsonObject(with: data), "the file", ["about", "common", "cases"])
        about = try Self.value(o, "about"); common = o["common"] as? Object ?? [:]; cases = try Self.value(o, "cases")
        guard !cases.isEmpty, Set(try names).count == cases.count else { throw Problem(description: "\(about): no cases, or two with the same name") }
    }
    public var names: [String] { get throws { try cases.map { try Self.value($0, "name") } } }

    /// What came out differently, one line each. Empty: everything as expected.
    public func differences() async throws -> [String] {
        var result: [String] = []
        for c in cases {
            // `null` takes back what is in `common`.
            let name: String = try Self.value(c, "name"), c = common.merging(c) { $1 }.filter { !($0.value is NSNull) }
            do { result += try await (c["looks"] == nil ? Self.rules(c) : c["pull"] == nil ? Self.reading(c) : Self.notifying(c)).map { "\(about), \(name): \($0)" } }
            catch let p as Problem { throw Problem(description: "\(about), \(name): \(p)") }
        }
        return result
    }

    // MARK: The rules

    private static func rules(_ c: Object) async throws -> [String] {
        _ = try object(c, "the case", ["name", "pull", "change", "checks", "files", "rules", "branch", "reviews", "automatic", "now", "stillChecking", "expect", "app"])
        let v = try await pull(c), labels = Set(c["automatic"] as? [String] ?? [])
        var found = compare(answer(v, automatic: labels), try value(c, "expect"))
        if let v, let app = c["app"] as? Object {
            let now = (c["now"] as? String).flatMap { try? Date($0, strategy: .iso8601) } ?? .distantPast
            found += compare(["group": "\(v.group(automatic: labels, now: now))"], app)
        }
        return found
    }

    /// `nil`: One of Gitea's answers cannot be read.
    private static func pull(_ c: Object, repo: String = "a/b") async throws -> Pull? {
        do {
            let pr: PullRequest = try read((c["pull"] as? Object ?? [:]).merging(c["change"] as? Object ?? [:]) { $1 })
            // Without rules and without a branch it is not known what applies.
            let branch: Branch? = try c["branch"].map(read)
            let protection = if let rules = c["rules"] {
                try await (read(rules) as [BranchProtection]).rule(for: pr.base.ref) {
                    guard let branch else { throw Problem(description: "asks for the branch, and the case has none") }
                    return branch
                }
            } else { branch?.protection }
            var v = Pull(repo: repo, pr: pr, checks: try c["checks"].map(read) ?? [], files: try c["files"].map(read), protection: protection,
                         reviews: try c["reviews"].map(read) ?? [])
            v.stillChecking = c["stillChecking"] as? Bool ?? false
            return v
        } catch is Unreadable { return nil }
    }

    /// What counts in the end. Everything else is only how the app shows it.
    private static func answer(_ v: Pull?, automatic: Set<String> = []) -> Object {
        guard let v else { return ["unreadable": true] }
        let subject = Subject(v.reason ?? .ready, for: v)
        return ["step": v.step().map { "\($0)" } ?? "none", "red": v.reason == .red, "ready": v.reason == .ready, "automatic": v.group(automatic: automatic) == .automatic,
                "unknown": (v.protectionUnknown ? ["rules"] : []) + (v.filesUnknown ? ["files"] : []), "title": subject.title, "checks": word(subject.checks)]
    }
    private static func word(_ c: ChecksSummary?) -> String {
        switch c {
        case .noChecks: "none"
        case .green: "green"
        case .allSkipped: "skipped"
        case .checkFailed(let name): "\(name) failed"
        case .checksFailed(let n): "\(n) failed"
        case nil: "not mentioned"
        }
    }

    // MARK: When to notify

    private static func notifying(_ c: Object) async throws -> [String] {
        try await zip(lookByLook(c), value(c, "looks") as [Object]).enumerated().flatMap { i, look in try compare(look.0, value(look.1, "expect")).map { "look \(i + 1): \($0)" } }
    }
    /// One look after the other. In between, the state gets stored and read again like after a restart.
    private static func lookByLook(_ c: Object) async throws -> [Object] {
        _ = try object(c, "the case", ["name", "bodies", "pull", "rules", "settings", "looks"])
        let bodies = c["bodies"] as? Object ?? [:], catalog = Catalog(reasons: [.init(key: "ready", name: "", onByDefault: true)], labels: [])
        // 2026-12-23, 12:00 UTC
        var state = NotificationState(), now = Date(timeIntervalSince1970: 1_798_027_200), settings: SenderChoice = try read(c["settings"] ?? Object(), JSONDecoder())
        var open: [DueNotification] = [], results: [Object] = []
        for (i, look) in (try value(c, "looks") as [Object]).enumerated() {
            _ = try object(look, "look \(i + 1)", ["after", "pulls", "settings", "off", "notLoaded", "leftOut", "onRequest", "closed", "completeRepos", "mergeableRepos", "answer", "earlier", "expect"])
            now += look["after"] as? Double ?? 60
            if let s = look["settings"] { settings = try read(s, JSONDecoder()) }
            var pulls: [Pull] = []
            for p in try filled(look["pulls"] ?? [Any](), bodies) as? [Any] ?? [] {
                // Here, too, `null` takes back what is there for all.
                let own = try object(p, "a pull request", ["repo", "change", "checks", "files", "rules", "branch", "reviews"])
                let all = ["pull": c["pull"]!, "rules": c["rules"] ?? [Any]()].merging(own) { $1 }.filter { !($0.value is NSNull) }
                guard let v = try await pull(all, repo: own["repo"] as? String ?? "a/b") else { throw Problem(description: "look \(i + 1): a pull request is not readable") }
                pulls.append(v)
            }
            func names(_ key: String) -> [String] { look[key] as? [String] ?? [] }
            let complete = Set(look["completeRepos"] as? [String] ?? ["a/b"])
            let overview = Overview(pulls: pulls, notLoaded: names("notLoaded"), leftOut: Set(names("leftOut")), onRequest: Set(names("onRequest")), completeRepos: complete,
                                    mergeableRepos: (look["mergeableRepos"] as? [String]).map(Set.init) ?? complete, closed: Set(names("closed")))
            var outcome = NotificationState.Outcome(due: [], lookAgain: nil)
            if look["off"] as? Bool == true { state.mute() } else { outcome = state.compare(overview, settings, catalog, now: now) }
            for (key, list) in [("earlier", open), ("answer", outcome.due)] {
                switch look[key] as? String ?? (key == "answer" ? "accepted" : "none") {
                case "accepted": list.forEach { state.accepted($0) }
                case "dropped": list.forEach { state.dropped($0) }
                case "none": if key == "answer" { open += list }
                case let word: throw Problem(description: "look \(i + 1): \(key) is \(word)")
                }
            }
            state = NotificationState.read(try state.encoded())
            var result: Object = ["due": outcome.due.map { "\($0.reason.rawValue) \($0.id)" }.sorted(), "remembered": state.pulls.keys.sorted()]
            if let d = outcome.lookAgain { result["lookAgain"] = d.timeIntervalSince(now) }
            result["memory"] = try JSONSerialization.jsonObject(with: state.encoded())
            results.append(result)
        }
        return results
    }

    /// The same case with everything that comes out here, for another language to compare with.
    static func answered(_ c: [String: Any]) async throws -> [String: Any] {
        guard let looks = c["looks"] as? [Object] else {
            let v = try await pull(c.filter { !($0.value is NSNull) })
            return c.merging(["expect": answer(v, automatic: Set(c["automatic"] as? [String] ?? []))]) { $1 }
        }
        return c.merging(["looks": try await zip(looks, lookByLook(c)).map { $0.merging(["expect": $1]) { $1 } }]) { $1 }
    }

    // MARK: The reading

    /// Hands out the prepared answers, each one once, and remembers what was asked in vain.
    private actor Server {
        struct Answer: Sendable { let request: String, status: Int, total: Int?, date: String?, body: Data, failure: Bool, always: Bool, optional: Bool }
        private var answers: [Answer] = []
        private(set) var unknown: [String] = []
        func prepare(_ a: [Answer]) { answers = a; unknown = [] }
        var unused: [String] { answers.filter { !$0.always && !$0.optional }.map(\.request) }

        func answer(_ r: URLRequest) throws -> (HTTPURLResponse, Data) {
            let url = r.url!, name = Self.name(url)
            guard let i = answers.firstIndex(where: { $0.request == name || $0.always && name.hasPrefix($0.request) }) else {
                unknown.append(name)
                throw URLError(.badServerResponse)
            }
            let a = answers[i].always ? answers[i] : answers.remove(at: i)
            if a.failure { throw URLError(.timedOut) }
            var headers = ["Date": a.date ?? "Sat, 26 Dec 2026 12:00:00 GMT"]
            if let t = a.total { headers["X-Total-Count"] = "\(t)" }
            return (HTTPURLResponse(url: url, statusCode: a.status, httpVersion: "HTTP/1.1", headerFields: headers)!, a.body)
        }
        /// The path below `/api/v1/repos/` and the sorted query, without the parts that are the same every time.
        private static func name(_ url: URL) -> String {
            let query = (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { "\($0.name)=\($0.value ?? "")" }
            let kept = query.filter { !["limit=50", "page=1"].contains($0) }.sorted()
            return url.path().replacing("/api/v1/repos/", with: "", maxReplacements: 1) + (kept.isEmpty ? "" : "?" + kept.joined(separator: "&"))
        }
    }

    private static func reading(_ c: Object) async throws -> [String] {
        _ = try object(c, "the case", ["name", "bodies", "usual", "account", "levels", "including", "frugal", "looks"])
        let server = Server(), bodies = c["bodies"] as? Object ?? [:], frugal = c["frugal"] as? Bool ?? false
        var levels = RepoLevels(server: "git.test")
        for (repo, l) in c["levels"] as? [String: String] ?? [:] {
            guard let l = RepoLevel(rawValue: l) else { throw Problem(description: "unknown level \(l)") }
            levels.set(repo, l)
        }
        // The app loads everything every time. The notifier keeps what cannot have changed.
        let gitea = Gitea(base: URL(string: "https://git.test")!, token: "secret", account: c["account"] as? Int ?? 7,
                          network: HTTPClient { try await server.answer($0) }, pause: .zero, ruleCache: frugal ? RuleCache(maxAge: 600) : nil,
                          cache: frugal ? LoadCache(maxAge: 1800, overlap: 30) : nil, repoListAge: frugal ? 600 : 0)
        var found: [String] = []
        for (i, look) in (try value(c, "looks") as [Object]).enumerated() {
            _ = try object(look, "look \(i + 1)", ["answers", "expect"])
            let own = try (value(look, "answers") as [Object]).map { try answer($0, bodies) }, named = Set(own.map(\.request))
            let usual = try (c["usual"] as? [Object] ?? []).map { try answer($0, bodies, optional: true) }.filter { !named.contains($0.request) }
            await server.prepare(own + usual)
            let result: Object
            do {
                let o = try await gitea.load(levels, including: Set(c["including"] as? [String] ?? [])) { _ in }
                result = ["pulls": Dictionary(uniqueKeysWithValues: o.pulls.map { ($0.id, answer($0)) }), "notLoaded": o.notLoaded.sorted(), "leftOut": o.leftOut.sorted(),
                          "onRequest": o.onRequest.sorted(), "closed": o.closed.sorted(), "readOnlyRepos": o.readOnlyRepos.sorted(),
                          "completeRepos": o.completeRepos.sorted(), "mergeableRepos": o.mergeableRepos.sorted()]
            } catch { result = ["error": word(error)] }
            var lines = compare(result, try value(look, "expect"))
            lines += await server.unknown.map { "asked for \($0), and the case has no answer" }
            lines += await server.unused.map { "did not ask for \($0)" }
            found += lines.map { "look \(i + 1): \($0)" }
        }
        return found
    }
    private static func answer(_ a: Object, _ bodies: Object, optional: Bool = false) throws -> Server.Answer {
        _ = try object(a, "an answer", ["get", "status", "total", "date", "body", "text", "failure", "always"])
        var body = Data((a["text"] as? String ?? "").utf8), total: Int?
        if let b = a["body"] {
            let all = try filled(b, bodies)
            body = try JSONSerialization.data(withJSONObject: all, options: .fragmentsAllowed)
            // Like Gitea, unless the case says something else. `null`: no total.
            total = (all as? [Any] ?? (all as? Object)?.values.lazy.compactMap { $0 as? [Any] }.first)?.count
        }
        if let t = a["total"] { total = t as? Int }
        return .init(request: try value(a, "get"), status: a["status"] as? Int ?? 200, total: total, date: a["date"] as? String, body: body,
                     failure: a["failure"] as? Bool ?? false, always: a["always"] as? Bool ?? false, optional: optional)
    }
    /// "@name" stands for an entry in `bodies`, and an object with "@": "name" for a changed one.
    private static func filled(_ b: Any, _ bodies: Object) throws -> Any {
        func entry(_ name: String) throws -> Any {
            guard let e = bodies[name] else { throw Problem(description: "no body is called \(name)") }
            return try filled(e, bodies)
        }
        if let s = b as? String { return s.hasPrefix("@") ? try entry(String(s.dropFirst())) : s }
        if let a = b as? [Any] { return try a.map { try filled($0, bodies) } }
        guard var o = b as? Object else { return b }
        let base = try (o.removeValue(forKey: "@") as? String).map(entry) as? Object ?? [:]
        return base.merging(try o.mapValues { try filled($0, bodies) }) { $1 }
    }
    private static func word(_ e: any Error) -> String {
        if case FetchError.http(let code) = e { return "http \(code)" }
        return e is URLError ? "network" : "\(e)"
    }

    // MARK: Comparing

    /// Names what is expected and different. What may be left out in `expected` has a usual value here, so that nothing goes unnoticed.
    private static func compare(_ found: Object, _ expected: Object) -> [String] {
        var usual: Object = [:]
        if found["step"] != nil { usual = ["step": "merge", "red": false, "ready": expected["step"] as? String != "none", "automatic": false, "unknown": [String]()] }
        for key in ["pulls"] where found[key] != nil { usual[key] = Object() }
        for key in ["notLoaded", "leftOut", "onRequest", "closed", "readOnlyRepos", "due"] where found[key] != nil { usual[key] = [String]() }
        // Not compared, unless the case says something about it.
        for key in ["title", "checks", "remembered", "memory"] { usual[key] = found[key] }
        let expected = usual.merging(expected) { $1 }
        return Set(found.keys).union(expected.keys).sorted().flatMap { key -> [String] in
            if key == "pulls", let f = found[key] as? [String: Object], let e = expected[key] as? [String: Object] {
                return Set(f.keys).union(e.keys).sorted().flatMap { id -> [String] in
                    guard let pull = f[id] else { return ["\(id) is missing"] }
                    guard let wanted = e[id] else { return ["\(id) is there, but should not be"] }
                    return compare(pull, wanted).map { "\(id): \($0)" }
                }
            }
            let f = found[key].map(text) ?? "nothing", e = expected[key].map(text) ?? "nothing"
            return f == e ? [] : ["\(key) is \(f) instead of \(e)"]
        }
    }
    private static func text(_ v: Any) -> String {
        (try? JSONSerialization.data(withJSONObject: v, options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes])).map { String(decoding: $0, as: UTF8.self) } ?? "\(v)"
    }

    private static func object(_ v: Any, _ what: String, _ known: Set<String>) throws -> Object {
        guard let o = v as? Object else { throw Problem(description: "\(what) is not an object") }
        if let k = o.keys.first(where: { !known.contains($0) }) { throw Problem(description: "\(what) has an unknown field \(k)") }
        return o
    }
    private static func value<T>(_ o: Object, _ key: String) throws -> T {
        guard let v = o[key] as? T else { throw Problem(description: "\(key) is missing or something else than expected") }
        return v
    }
    private struct Unreadable: Error, CustomStringConvertible { let description: String }
    private static func read<T: Decodable>(_ v: Any) throws -> T { try read(v, giteaDecoder()) }
    private static func read<T: Decodable>(_ v: Any, _ decoder: JSONDecoder) throws -> T {
        do { return try decoder.decode(T.self, from: JSONSerialization.data(withJSONObject: v)) } catch { throw Unreadable(description: "not readable as \(T.self): \(error)") }
    }
}
