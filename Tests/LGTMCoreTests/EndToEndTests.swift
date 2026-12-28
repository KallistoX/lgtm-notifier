#if os(Linux)
import Foundation
import FoundationNetworking
import Testing
@testable import LGTMCore

private let stand = ProcessInfo.processInfo.environment["LGTM_STAND"].map { URL(filePath: $0) }

/// Nothing runs this any more: `notifier/tests/end_to_end.rs` does the same in Rust. It goes together with the rest of Swift.
///
/// The finished image, set up the way the README says. This side plays the iPhone and the person who uses Gitea. With two notifiers, both have to get
/// through every step, and to send the same.
@Suite(.enabled(if: stand != nil), .crypto) struct EndToEndTests {
    private struct Arrived: Decodable {
        struct Message: Decodable { let payload: String; let collapse_id: String; let ttl: Int }
        let messages: [Message], states: [Data], asked: [String]
    }
    private static let relays = (ProcessInfo.processInfo.environment["LGTM_RELAYS"] ?? "relay.test").split(separator: " ").map(String.init)
    private struct Failure: Error, CustomStringConvertible { let description: String }

    private func control(_ method: String, _ path: String, _ body: Data? = nil) async throws -> Data {
        var r = URLRequest(url: URL(string: "http://127.0.0.1:8081/\(path)")!)
        r.httpMethod = method; r.httpBody = body
        return try await URLSession.shared.data(for: r).0
    }
    private func write(_ name: String, _ text: String) throws { try Data(text.utf8).write(to: stand!.appending(path: name), options: .atomic) }
    /// Something only the machine with the containers can do.
    private func host(_ word: String) async throws -> String {
        let answer = stand!.appending(path: "answer")
        try? FileManager.default.removeItem(at: answer)
        try write("ask", word)
        for _ in 0..<240 {
            if let d = FileManager.default.contents(atPath: answer.path) { return String(decoding: d, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw Failure(description: "No answer to \(word)")
    }

    @Test(.timeLimit(.minutes(6))) func withTheImage() async throws {
        let g = try await ThrowawayGitea(program: giteaProgram!, prepared: false)
        defer { g.stop() }
        _ = try await control("PUT", "gitea", Data("\(g.base.port!)".utf8))
        // Someone without admin rights.
        #expect(try await g.createUser("leo") == 201)
        #expect(try await g.api("PUT", "repos/dom/a/collaborators/leo", #"{"permission":"write"}"#).0 == 204)
        #expect(try await g.api("POST", "repos/dom/a/contents/y.txt", #"{"content":"eA==","message":"y","branch":"main","new_branch":"c"}"#).0 == 201)
        #expect(try await g.api("POST", "repos/dom/a/pulls", #"{"title":"feat: marmalade","head":"c","base":"main"}"#).0 == 201)
        var token = ""
        func newToken(_ name: String, _ scopes: String = #""read:repository","read:issue""#) async throws {
            struct Answer: Decodable { let sha1: String }
            let d = try await g.api("POST", "users/leo/tokens", #"{"name":"\#(name)","scopes":[\#(scopes)]}"#, asUser: "leo").1
            token = try JSONDecoder().decode(Answer.self, from: d).sha1
            // Pasted, so with a line break.
            try write("gitea-token", token + "\n")
        }
        func check(_ n: Int, _ state: String) async throws {
            struct Pull: Decodable { struct Head: Decodable { let sha: String }; let head: Head }
            let d = try await g.api("GET", "repos/dom/a/pulls/\(n)").1
            let sha = try JSONDecoder().decode(Pull.self, from: d).head.sha
            #expect(try await g.api("POST", "repos/dom/a/statuses/\(sha)", #"{"context":"ci","state":"\#(state)"}"#).0 == 201)
        }

        // The app.
        let keys = PushKeys(), codes = Self.relays.map { keys.code(relay: $0, gitea: "git.test").text }
        // The one that the functions below look at.
        var relay = Self.relays[0]
        func choose(_ number: Int, red: Bool) async throws {
            var a = NotificationChoice()
            a["red", .sample] = ReasonChoice(isOn: red)
            _ = try await control("PUT", "settings", keys.sealed(SenderChoice(a, RepoLevels(server: "git.test"), AutomaticLabels(server: "git.test", labels: [])), number: number))
        }
        func arrived() async throws -> Arrived { try JSONDecoder().decode(Arrived.self, from: await control("GET", relay)) }
        func states() async throws -> [SenderState] { try await arrived().states.map { try keys.state($0) } }
        func messages() async throws -> [String] {
            try await arrived().messages.map { m in
                guard let n = keys.receiver(.everything).open(["relay": ["v": 1, "type": "notification", "payload": m.payload]]) else { return "unreadable" }
                return switch n.content {
                case .notice(let k): k
                case .several(let k): "several \(k)"
                case .item(let t, let reason, let title, _): "\(reason) \(t.repo)#\(t.number) \(title)"
                }
            }
        }
        /// Up to five looks.
        func wait(_ what: String, _ done: () async throws -> Bool) async throws {
            let began = Date.now
            var took: [String] = []
            for r in Self.relays {
                relay = r
                while try await !done() {
                    if Date.now.timeIntervalSince(began) > 75 {
                        throw Failure(description: "\(what) did not happen at \(relay). Arrived: \(try await messages()). Log: \(try await host("log"))")
                    }
                    try await Task.sleep(for: .milliseconds(500))
                }
                took.append("\(Int(Date.now.timeIntervalSince(began)))")
            }
            print("STEP \(what): \(took.joined(separator: " and ")) s")
        }
        func healthy(_ expected: String) async throws -> Bool { try await host("health").split(separator: "\n") == Self.relays.map { _ in Substring(expected) } }
        /// New containers, as after an update, maybe with another image. The volumes stay.
        func recreate(_ what: String) async throws {
            var before: [String: Int] = [:]
            for r in Self.relays { relay = r; before[relay] = try await states().count }
            _ = try await host("recreate")
            try await wait(what) { try await states().count > before[relay]! }
        }

        try await choose(1, red: false)
        try await newToken("one")
        for (r, code) in zip(Self.relays, codes) { try write("setup-code-\(r)", code + "\n") }
        print("STEP up: \(try await host("up").suffix(200).replacingOccurrences(of: "\n", with: " "))")
        try await wait("1 set up") { try await messages() == ["set-up"] }
        try await wait("2 state") { try await states().last?.account == "leo" }
        try await wait("3 healthy") { try await healthy("healthy") }

        try await check(1, "success")
        try await wait("4 ready") { try await messages().count > 1 }
        for r in Self.relays { relay = r; #expect(try await messages() == ["set-up", "ready dom/a#1 x"]) }

        try await recreate("5 recreated")

        // Another pull request gets merged, so Gitea checks this one again.
        try await check(2, "success")
        var merged = 0
        for _ in 0..<40 where merged != 200 {
            merged = try await g.api("POST", "repos/dom/a/pulls/2/merge", #"{"Do":"merge"}"#).0
            if merged != 200 { try await Task.sleep(for: .milliseconds(250)) }
        }
        #expect(merged == 200)
        try await choose(2, red: true)
        try await wait("6 new settings") { try await states().last?.usedSettings == 2 }
        // Turning a reason on is no news either.
        try await check(1, "failure")
        try await wait("7 red") { try await messages().last?.hasPrefix("red dom/a#1") == true }
        // Whether the merged one was ready for a moment depends on when a notifier looked.
        for r in Self.relays { relay = r; #expect(try await messages().filter { !$0.contains("#2") } == ["set-up", "ready dom/a#1 x", "red dom/a#1 x"]) }

        #expect(try await g.api("DELETE", "users/leo/tokens/one", asUser: "leo").0 == 204)
        try await wait("8 token gone") { try await messages().last == "access" }
        // The state goes out right after the notification, so it can arrive a moment later.
        try await wait("8 state says so") { try await states().last?.trouble == .tokenInvalid }
        try await wait("9 unhealthy") { try await healthy("unhealthy") }
        // And once more, or back. It knows that it has already told about the token.
        try await recreate("9 recreated")
        let old = token
        try await newToken("two")
        _ = try await host("token")
        try await wait("10 new token") { try await states().last?.trouble == nil }
        try await wait("11 healthy") { try await healthy("healthy") }
        for r in Self.relays {
            relay = r
            #expect(try await messages().filter { $0 == "access" }.count == 1)
            // The app still sees the same notifier.
            #expect(try await Set(states().map(\.id)).count == 1)
        }
        // One that may do too little.
        try await newToken("three", #""read:issue""#)
        _ = try await host("token")
        try await wait("12 too few scopes") { try await states().last?.trouble == .missingScopes }
        for r in Self.relays { relay = r; #expect(try await messages().last == "access") }
        try await newToken("four")
        _ = try await host("token")
        try await wait("13 enough scopes") { try await states().last?.trouble == nil }

        // By now it only asks for what changed.
        var known: [String: Int] = [:]
        for r in Self.relays { relay = r; known[relay] = try await arrived().asked.count }
        try await wait("14 only changes") { try await arrived().asked.dropFirst(known[relay]!).contains { $0.contains("since=") } }
        #expect(try await g.api("POST", "repos/dom/a/contents/z.txt", #"{"content":"eA==","message":"z","branch":"main","new_branch":"d"}"#).0 == 201)
        #expect(try await g.api("POST", "repos/dom/a/pulls", #"{"title":"fix: later","head":"d","base":"main"}"#).0 == 201)
        try await check(3, "success")
        try await wait("15 a new one") { try await messages().last?.hasPrefix("ready dom/a#3") == true }
        for r in Self.relays {
            relay = r
            #expect(try await arrived().asked.dropFirst(known[relay]!).filter { $0.contains("/repos/search?") || $0.contains("owner=") && !$0.contains("since=") } == [])
            #expect(try await !messages().contains("unreadable"))
        }

        // Everything about the notifications, also what replaces what and until when it counts. Both have the same keys, so it has to be the same.
        var sent: [[String]] = []
        for r in Self.relays {
            relay = r
            sent.append(try await zip(messages(), arrived().messages).filter { !$0.0.contains("#2") }.map { "\($0) \($1.collapse_id) \($1.ttl)" })
        }
        for other in sent.dropFirst() { #expect(other == sent[0]) }
        print("STEP sent: \(sent[0].count) each, \(sent.count) notifiers")

        let log = try await host("log")
        #expect(log.contains("Works again.") && log.contains("Running."))
        for secret in codes + [old, token, keys.secret.address.text, "dom/a", "marmalade"] { #expect(!log.contains(secret)) }
        print("STEP log: \(log.replacingOccurrences(of: "\n", with: " / "))")
    }

    /// Starts with nothing but the token. The app only gets what is on the screen of the machine, and everything after that has to happen on its own.
    @Test(.timeLimit(.minutes(4))) func withAQRCode() async throws {
        let g = try await ThrowawayGitea(program: giteaProgram!, prepared: false)
        defer { g.stop() }
        _ = try await control("PUT", "gitea", Data("\(g.base.port!)".utf8))
        #expect(try await g.createUser("leo") == 201)
        #expect(try await g.api("PUT", "repos/dom/a/collaborators/leo", #"{"permission":"write"}"#).0 == 204)
        struct Token: Decodable { let sha1: String }
        let d = try await g.api("POST", "users/leo/tokens", #"{"name":"one","scopes":["read:repository","read:issue"]}"#, asUser: "leo").1
        let token = try JSONDecoder().decode(Token.self, from: d).sha1
        try write("gitea-token", token + "\n")
        let keys = PushKeys(), code = keys.code(relay: "relay.test", gitea: "git.test")
        _ = try await control("PUT", "settings", keys.sealed(SenderChoice(NotificationChoice(), RepoLevels(server: "git.test"), AutomaticLabels(server: "git.test", labels: [])), number: 1))
        func arrived() async throws -> Arrived { try JSONDecoder().decode(Arrived.self, from: await control("GET", "relay.test")) }
        func wait(_ what: String, _ done: () async throws -> Bool) async throws {
            let began = Date.now
            while try await !done() {
                if Date.now.timeIntervalSince(began) > 75 { throw Failure(description: "\(what) did not happen. Log: \(try await host("log"))") }
                try await Task.sleep(for: .milliseconds(500))
            }
            print("STEP \(what): \(Int(Date.now.timeIntervalSince(began))) s")
        }

        _ = try await host("up")
        try await wait("1 asks for a setup code") { try await host("log").contains(/PROBLEM: Not connected to LGTM yet\..* docker compose exec lgtm-notifier \/lgtm-notifier pair/) }
        let screen = try await host("pair"), line = try #require(screen.split(separator: "\n").first { $0.hasPrefix("lgtm-notifier://") })
        // No colors without a terminal. Compose may add colored lines of its own.
        let picture = screen.split(separator: "\n").filter { $0.contains("▀") }
        #expect(picture.count > 15 && !picture.contains { $0.contains("\u{1b}") })
        let shown = try PairingCode(text: String(line))
        // This side does not know the authority of the relay, so it takes the entrance for the test.
        _ = try await control("PUT", "pairing/\(shown.mailbox)", shown.sealed(code))
        let end = try await host("paired")
        #expect(end.contains("Connected to https://git.test.") && end.hasSuffix("result 0"))
        print("STEP 2 paired")

        var memory = SenderMemory(server: "git.test")
        memory.scanned(shown)
        try await wait("3 the app sees it") {
            guard let s = try await arrived().states.last else { return false }
            memory.take(.accepted(try keys.state(s)))
            return memory.isPaired(shown)
        }
        try await wait("4 first notification") {
            try await arrived().messages.contains { keys.receiver(.everything).open(["relay": ["v": 1, "type": "notification", "payload": $0.payload]])?.content == .notice(PushMessage.setUp) }
        }
        let log = try await host("log")
        #expect(log.contains("Works again.") || log.contains("Running."))
        for secret in [shown.mailbox, shown.mark, shown.publicKey.base64url, code.text, token, keys.secret.address.text, "lgtm-notifier://"] { #expect(!log.contains(secret)) }
        for secret in [shown.mailbox, shown.mark, code.text, token] { #expect(!end.contains(secret)) }
    }
}
#endif
