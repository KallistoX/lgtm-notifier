import Foundation
@testable import LGTMCore

/// Invents pull requests and what happens to them, as raw answers from Gitea in the format of `cases/`. Every word and every number that the rules of either
/// language contain is built in, so that a condition which only one of them has makes a difference somewhere.
struct Inventor {
    /// The same seed always gives the same cases.
    struct Random: RandomNumberGenerator {
        private var state: UInt64
        init(_ seed: String) { state = seed.utf8.reduce(14_695_981_039_346_656_037) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 } }
        /// SplitMix64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// Words and numbers from source text, also from comments.
    struct Vocabulary {
        var words: Set<String> = [], numbers: Set<Int> = []
        init(_ source: String) {
            for m in source.matches(of: /"((?:[^"\\\n]|\\.)*)"|'(\\.|[^'\\\n])'/) {
                // What gets inserted is not known here. The parts around it are.
                for part in String(m.1 ?? m.2 ?? "").split(separator: /\\\([^)]*\)|\{\}/) {
                    let word = part.replacing(/\\u\{([0-9a-fA-F]+)\}/) { $0.1.isEmpty ? "" : UInt32($0.1, radix: 16).flatMap(Unicode.Scalar.init).map { String(Character($0)) } ?? "" }
                        .replacing("\\n", with: "\n").replacing("\\t", with: "\t").replacing("\\r", with: "\r").replacing(/\\(.)/) { $0.1 }
                    if !word.isEmpty, word.count < 60 { words.insert(String(word)) }
                }
            }
            for m in source.matches(of: /\b\d[\d_]*\b/) { if let n = Int(m.0.replacing("_", with: "")), n < 1 << 40 { numbers.insert(n) } }
        }
    }

    typealias Object = [String: Any]
    private var r: Random
    /// What only one language has is what matters most.
    private let common: [String], oneSided: [String], numbers: [Int]

    init(seed: String, _ a: Vocabulary, _ b: Vocabulary) {
        r = Random(seed)
        common = a.words.intersection(b.words).sorted(); oneSided = a.words.symmetricDifference(b.words).sorted()
        numbers = a.numbers.union(b.numbers).sorted()
    }

    // MARK: Chance

    private mutating func chance(_ p: Double) -> Bool { Double.random(in: 0..<1, using: &r) < p }
    private mutating func pick<T>(_ a: [T]) -> T { a[Int.random(in: 0..<a.count, using: &r)] }
    /// The first one most of the time.
    private mutating func mostly<T>(_ first: T, _ p: Double, _ others: [T]) -> T { chance(p) ? first : pick(others) }
    private mutating func some<T>(_ n: ClosedRange<Int>, _ make: (inout Self) -> T) -> [T] { (0..<Int.random(in: n, using: &r)).map { _ in make(&self) } }
    private mutating func word() -> String { pick(chance(0.6) && !oneSided.isEmpty ? oneSided : common) }
    /// Now and then a word from the rules instead.
    private mutating func name(_ usual: [String], _ p: Double = 0.12) -> String {
        guard chance(p) else { return pick(usual) }
        let w = word()
        return pick([w, w, w + pick(usual), pick(usual) + w])
    }
    private mutating func number(_ usual: ClosedRange<Int>) -> Int { chance(0.1) ? pick(numbers) + pick([-1, 0, 0, 1]) : Int.random(in: usual, using: &r) }

    /// Rarely a field is missing, empty or of another kind.
    private mutating func odd(_ o: Object, _ p: Double = 0.002) -> Object {
        var o = o
        for k in o.keys.sorted() where chance(p) {
            switch Int.random(in: 0..<6, using: &r) {
            case 0, 1: o[k] = nil
            case 2: o[k] = NSNull()
            case 3: o[k] = o[k] is String ? 7 : "\(o[k]!)"
            case 4: o[k] = o[k] is String ? "" : (o[k] as? Int).map { Double($0) + 0.5 } ?? 1.5
            default: o[k] = [Any]()
            }
        }
        return o
    }

    // MARK: Parts of a pull request

    private static let titles = ["fix: a title", "chore(deps): update x to v2", "feat!: a new way", "feat(ui)!:  two spaces", "Update node", "Fix: it", "fix:no space", "fix(a: b", "(a): b", ": b", "a title",
                                 "gro\u{308}ßer", "größer", "fix: größer", "x (y): z", "fix(a)(b): c", "ci: ", ""]
    private mutating func title() -> String { chance(0.65) ? pick(Self.titles) : pick(["", "", "fix: ", "a "]) + word() + pick(["", " a title", ": x", "!", " " + word()]) }

    /// Most of them as Renovate makes them.
    private mutating func body() -> Any {
        if chance(0.55) { return pick([NSNull(), "", "a text", "a | b", word(), "breaking"] as [Any]) }
        var columns = mostly(["Package", "Type", "Update", "Change"], 0.6, [["Package", "Change"], ["Change", "Package", "Update"], ["Package", "Update"], ["Package", "Change", "Package"]])
        if chance(0.15) { columns[Int.random(in: 0..<columns.count, using: &r)] = word() }
        func row(_ cells: [String]) -> String { "| " + cells.joined(separator: " | ") + " |" }
        var lines = [row(columns), mostly("|" + String(repeating: "---|", count: columns.count), 0.92, ["|:---|:---:|", "| a |", "", "||", "---|---", "|===|"])]
        for _ in 0..<pick([0, 1, 1, 1, 1, 1, 2, 2, 3]) {
            var line = row(columns.map { column in
                switch column {
                case "Package": packageCell()
                case "Change": changeCell()
                default: name(["", "minor", "major", "final"])
                }
            })
            if chance(0.06) { line = pick(["|", "| a |", "a line", "", line + "\\", String(line.dropLast()), " " + line, line + " \u{a0}"]) }
            lines.append(line)
        }
        // How far down and how long, exactly at the limits, too.
        let intro = chance(0.93) ? pick(["", "This PR contains the following updates:\n\n", "ä\n"]) : String(repeating: "x", count: min(6000, max(0, number(0...10))))
        if chance(0.004) { lines[lines.count - 1] += String(repeating: "x", count: 20_000) }
        return intro + lines.joined(separator: pick(["\n", "\n", "\n", "\r\n", "\n\n", "\u{2028}"])) + pick(["", "\n\n---\ntext | text"])
    }
    private mutating func packageCell() -> String {
        let n = name(["node", "ghcr.io/example/web", "example/web", "größer", "gro\u{308}ßer", "", "/", "a/", "a\\|b", "a\\b", "[x]", "[x] y"])
        return pick([n, n, "[\(n)](https://git.test)", "[\(n)](https://git.test) ([source](https://git.test/a))", "\(n) (a)", "[\(n)](a) [b](c)", "[\(n)](", "[\(n)] (a)"])
    }
    private mutating func changeCell() -> String {
        func version(_ i: inout Self) -> String {
            let v = i.name(["1", "1.0", "1.0.0", "v2", "2.0", "sha256:ab", "", " ", "ä", "a\u{308}"])
            return i.pick(["`\(v)`", "`\(v)`", v, "`^\(v)`", "[`~\(v)`](https://git.test)", ">= \(v)", "=\(v)="])
        }
        let (a, b) = (version(&self), version(&self))
        return mostly("\(a) → \(b)", 0.92, [a, "\(a)→\(b)", "\(a) → \(b) → \(a)", "\(a) -> \(b)", "→"])
    }

    /// Short pieces, so that names and patterns meet often.
    private mutating func pieces(_ of: [String]) -> String { some(1...5) { $0.pick(of) }.joined() }
    private mutating func pattern(_ usual: [String]) -> String { chance(0.25) ? pieces(["*", "**", "?", "[a-b]", "[!a]", "[ab.]", "{a,b}", "{a,}", "/", ".", "a", "b", "a", "b", "\\*", "[", "}", "-", "ä"]) : name(usual) }
    private mutating func plain(_ usual: [String]) -> String { chance(0.2) ? pieces(["a", "b", "/", ".", "a", "b", "-", "ä", "*", "\n"]) : name(usual) }

    private mutating func check(_ status: String) -> Object {
        odd(["id": number(1...99), "context": plain(["ci", "ci", "lint", "build / config (pull_request)", "ci (push)", "a (b) (c_d)", "a (B)", "a ()", "(push)", "e(push)"]), "status": status,
             "description": pick([NSNull(), "", "In progress", "Has been cancelled", "waiting until 2026-12-28", "minimum release age not met", word()] as [Any]), "target_url": pick([NSNull(), "", "/a/b/actions/runs/1"] as [Any])])
    }
    private mutating func checks() -> [Object] {
        // All of one kind is what usually happens.
        let main = mostly("success", 0.75, ["pending", "failure", "error", "skipped"])
        return some(0...3) { i in i.check(i.mostly(main, 0.85, ["success", "pending", "failure", "error", "skipped", "warning", "", "Success", i.word()])) }
    }
    private mutating func file() -> Object {
        let names = ["flake.nix", "src/a.swift", "src/A.Swift", ".gitea/workflows/x.yml", "docs/a/b.md", "README.md", "docs/ä.md"]
        return odd(["filename": plain(names), "status": name(["changed", "added", "renamed", "deleted"]), "additions": number(0...50), "deletions": number(0...50),
                    "previous_filename": chance(0.2) ? plain(names) : NSNull()] as Object)
    }
    private mutating func review() -> Object {
        odd(["id": number(1...99), "state": mostly("APPROVED", 0.55, ["REQUEST_CHANGES", "COMMENT", "PENDING", "REQUEST_REVIEW", "approved", word()]), "official": mostly(true, 0.8, [false, NSNull()] as [Any]),
             "stale": mostly(false, 0.7, [true, NSNull()] as [Any]), "dismissed": mostly(false, 0.85, [true, NSNull()] as [Any])])
    }
    private static let branches = ["main", "main", "main", "main", "Main", "release/1", "release/1/2", "feature-x", "größer", "gro\u{308}ßer", "a[b"]
    private static let contexts = ["ci", "ci", "ci*", "lint", "build*", "*", "", "ci (push)", "* (push)", "{ci,lint}"]
    private mutating func rule() -> Object {
        odd(["rule_name": pattern(["main", "main", "main", "main", "MAIN", "*", "**", "release/*", "release/**", "ma?n", "{main,dev}", "GRÖSSER", "größer", "a[b"]),
             "enable_status_check": mostly(false, 0.5, [true, true, true, NSNull()] as [Any]), "status_check_contexts": chance(0.1) ? NSNull() : some(0...2) { $0.pattern(Self.contexts) } as Any,
             "protected_file_patterns": pattern(["", "", "*.nix", "*.NIX ; docs/**", ".gitea/**;", ";;", "docs/*", " README.md ", "**.md", "src/*.swift"]),
             "block_admin_merge_override": mostly(false, 0.7, [true, NSNull()] as [Any]), "required_approvals": mostly(0, 0.6, [1, 1, 2, -1, number(0...3)]),
             "ignore_stale_approvals": mostly(false, 0.6, [true, true, NSNull()] as [Any]), "block_on_rejected_reviews": mostly(true, 0.6, [false, false, NSNull()] as [Any]),
             "enable_merge_whitelist": mostly(false, 0.8, [true, true, true, NSNull()] as [Any]),
             "user_can_merge": mostly(NSNull(), 0.95, [true, false] as [Any]), "from_branch_only": mostly(NSNull(), 0.95, [true, false] as [Any])])
    }
    private mutating func branch() -> Object {
        odd(["name": "main", "protected": chance(0.6), "required_approvals": mostly(0, 0.7, [1, 2, number(0...3)]), "enable_status_check": chance(0.3), "status_check_contexts": chance(0.2) ? NSNull() : some(0...2) { $0.pattern(Self.contexts) } as Any,
             "user_can_merge": chance(0.8), "commit": mostly(["id": "b1"], 0.97, [NSNull(), Object()] as [Any])])
    }
    private static let times = ["2026-12-20T10:00:00Z", "2026-12-20T10:00:00+01:00", "2024-02-29T23:59:59-11:30", "2000-12-31T00:00:00Z", "0001-01-01T00:00:00Z"]
    private mutating func time() -> String { mostly(pick(Self.times), 0.998, ["", "yesterday", "2026-12-20", "2026-12-20T10:00:00", word()]) }
    private static let labels = ["auto", "auto", "x", "Kind/Bug", "größer", "gro\u{308}ßer", "Auto"]
    private mutating func user() -> Object { odd(["login": name(["ann", "renovate-bot", "ben"])]) }

    /// One pull request and everything Gitea says about it. Most of them are close to being ready, because there every condition matters.
    mutating func pullRequest(_ i: Int) -> Object {
        var pr = odd(["number": number(1...500), "title": title(), "body": body(), "html_url": mostly("https://git.test/a/b/pulls/1", 0.999, [""]), "created_at": time(), "updated_at": time(),
                      "state": mostly("open", 0.94, ["closed", "closed", NSNull(), word()] as [Any]), "draft": mostly(false, 0.92, [true, true, NSNull()] as [Any]), "mergeable": mostly(true, 0.9, [false, false, NSNull()] as [Any]),
                      "merged": mostly(false, 0.95, [true, true, NSNull()] as [Any]), "merged_at": mostly(NSNull(), 0.9, [time()] as [Any]), "merged_by": chance(0.9) ? NSNull() : user() as Any,
                      "labels": chance(0.05) ? NSNull() : some(0...3) { i in i.odd(["name": i.name(Self.labels)]) } as Any, "user": user()])
        pr["head"] = odd(["sha": "h1", "ref": "topic"])
        pr["base"] = odd(["ref": plain(Self.branches), "sha": pick(["b1", NSNull()] as [Any]), "repo": chance(0.5) ? NSNull() : odd(["full_name": "a/b"]) as Any])
        var c: Object = ["name": "\(i)", "pull": pr, "checks": checks(), "reviews": some(0...3) { $0.review() }, "automatic": some(0...2) { $0.name(Self.labels) }]
        if chance(0.7) { c["files"] = some(0...3) { $0.file() } }
        var rules = some(0...2) { $0.rule() }
        // By chance, the rule, the branch and the files hardly ever meet.
        if chance(0.12), let base = (pr["base"] as? Object)?["ref"] as? String {
            rules.insert(rule().merging(["rule_name": base, "protected_file_patterns": pick(["*.nix", "docs/**;*.NIX", "**"])]) { $1 }, at: 0)
            c["files"] = [file().merging(["filename": "flake.nix"]) { $1 }]
        }
        if chance(0.93) { c["rules"] = rules }
        // Without the branch, a rule with a list of who may merge cannot be decided.
        if c["rules"] == nil ? chance(0.7) : chance(0.2) || rules.contains(where: { $0["enable_merge_whitelist"] is Bool }) { c["branch"] = branch() }
        return c
    }

    // MARK: Over several days

    private struct Known { var repo: String, number: Int, created: Double, sha = 1, check: String, labels: [String] = [], draft = false }
    private static let sequenceStart = 1_798_027_200.0
    private static let repos = ["a/b", "a/b", "a/c", "d/e"], states = ["running", "running", "green", "green", "green", "red", "none"]
    static var raw: Object { ["number": 1, "title": "fix: a title", "body": NSNull(), "html_url": "https://git.test/a/b/pulls/1", "created_at": "2026-12-22T12:00:00Z", "updated_at": "2026-12-22T12:00:00Z",
                              "state": "open", "draft": false, "mergeable": true, "merged": false, "labels": [Any](), "user": ["login": "ann"], "head": ["sha": "s1", "ref": "topic"], "base": ["ref": "main"]] }
    private static func one(_ status: String) -> Object { ["checks": [["id": 1, "context": "ci", "status": status, "description": NSNull()] as Object]] }
    static var bodies: Object { ["green": one("success"), "red": one("failure"), "running": one("pending"), "none": Object()] }

    private mutating func choice() -> Object {
        var reasons = Object()
        for key in ["new", "ready", "red"] where chance(0.7) {
            var o: Object = ["isOn": chance(0.85), "delay": mostly(0, 0.6, [5, 15, 30, 60, 1, number(0...90)])]
            if chance(0.4) { o["labels"] = ["kind": pick(LabelFilter.Kind.allCases).rawValue, "labels": some(0...2) { $0.pick(Self.labels) }, "unlabeled": chance(0.3)] as Object }
            reasons[key] = o
        }
        var levels = Object()
        for repo in Set(Self.repos).sorted() where chance(0.4) { levels[repo] = pick(RepoLevel.allCases).rawValue }
        return ["reasons": reasons, "repoLevels": levels, "evenIfHidden": Set(Self.repos).sorted().filter { _ in chance(0.3) }, "automaticLabels": chance(0.6) ? ["auto"] : []]
    }

    /// Pull requests come, change and go, someone changes the settings, and not everything can be loaded every time.
    mutating func sequence(_ i: Int) -> Object {
        var clock = Self.sequenceStart, pulls: [Known] = [], next = 1, looks: [Object] = []
        var complete = Set(Self.repos).sorted().filter { _ in chance(0.8) }, mergeable = Set(Self.repos).sorted().filter { _ in chance(0.8) }
        for _ in 0..<20 {
            var look = Object()
            let after = mostly(60.0, 0.5, [1, 19, 20, 21, 300, 600, 900, 0.3, 86_400, Double(max(0, number(1...100))), Double(max(0, number(1...100))) * 60])
            if after != 60 { look["after"] = after }
            clock += after
            for k in pulls.indices {
                if chance(0.35) { pulls[k].check = pick(Self.states) }
                if chance(0.12) { pulls[k].sha += 1 }
                if chance(0.12) { pulls[k].labels = some(0...2) { $0.pick(Self.labels) } }
                if chance(0.05) { pulls[k].draft.toggle() }
            }
            var gone: [String] = []
            pulls.removeAll { p in
                guard chance(0.04) else { return false }
                gone.append("\(p.repo)#\(p.number)"); return true
            }
            while pulls.count < 2 || pulls.count < 6 && chance(0.15) {
                pulls.append(Known(repo: pick(Self.repos), number: next, created: clock - Double(pick([0, 0, 10, 299, 300, 301, 360, 86_400, number(0...500)])), check: pick(Self.states), labels: some(0...2) { $0.pick(Self.labels) }))
                next += 1
            }
            if chance(0.08) { complete = Set(Self.repos).sorted().filter { _ in chance(0.8) } }
            if chance(0.04) { mergeable = Set(Self.repos).sorted().filter { _ in chance(0.8) } }
            if chance(0.12) { look["settings"] = choice() }
            if chance(0.02) { look["off"] = true }
            if chance(0.12) { look["answer"] = pick(["none", "none", "dropped"]) }
            if chance(0.05) { look["earlier"] = pick(["accepted", "dropped"]) }

            var shown: [Object] = [], missing: Set<String> = [], leftOut: [String] = [], onRequest: [String] = []
            if chance(0.1) { missing.insert(pick(["a", "a/b", "a/c", "d", "d/e"])) }
            for p in pulls {
                let id = "\(p.repo)#\(p.number)"
                if missing.contains(p.repo) || missing.contains(String(p.repo.prefix(1))) { continue }
                if chance(0.04) { missing.insert(id); continue }
                if chance(0.04) { leftOut.append(id); continue }
                if chance(0.02) { onRequest.append(id) }
                var o: Object = ["@": p.check, "repo": p.repo]
                o["change"] = ["number": p.number, "labels": p.labels.map { ["name": $0] }, "head": ["sha": "s\(p.sha)", "ref": "topic"], "draft": p.draft,
                               "created_at": Date(timeIntervalSince1970: p.created.rounded(.down)).formatted(.iso8601)] as Object
                if chance(0.03) { o["rules"] = NSNull() }
                shown.append(o)
            }
            look["pulls"] = shown; look["completeRepos"] = complete; look["mergeableRepos"] = mergeable
            for (k, v) in [("notLoaded", missing.sorted()), ("leftOut", leftOut), ("onRequest", onRequest), ("closed", gone.filter { _ in chance(0.5) })] where !v.isEmpty { look[k] = v }
            looks.append(look)
        }
        return ["name": "sequence \(i)", "pull": Self.raw, "bodies": Self.bodies, "settings": choice(), "looks": looks]
    }

    // MARK: Settings

    /// Every field has something in it, so that Rust gets to see each of them.
    mutating func settings() -> SenderSettings {
        var a = NotificationChoice(), levels = RepoLevels(server: "git.test")
        for (i, key) in ["new", "ready", "red", word()].enumerated() {
            let kinds = LabelFilter.Kind.allCases
            a[key, .sample] = ReasonChoice(isOn: chance(0.5), labels: LabelFilter(kind: kinds[i % kinds.count], labels: [name(Self.labels), "x"], unlabeled: chance(0.5)), delay: number(1...90))
        }
        a.evenIfHidden = [name(["a/b"]), "a/c"]
        for (i, level) in RepoLevel.allCases.enumerated() { levels.set("a/\(i)", level) }
        return SenderSettings(number: number(1...99), publicKey: Data((0..<32).map { _ in UInt8.random(in: 0...255, using: &r) }),
                              choice: SenderChoice(a, levels, AutomaticLabels(server: "git.test", labels: [name(Self.labels)])), acceptedSender: Data((0..<32).map { _ in UInt8.random(in: 0...255, using: &r) }))
    }
}
