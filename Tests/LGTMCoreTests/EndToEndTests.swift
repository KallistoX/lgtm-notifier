#if os(Linux)
import Foundation
import FoundationNetworking
import Testing
@testable import LGTMCore

private let stand = ProcessInfo.processInfo.environment["LGTM_STAND"].map { URL(filePath: $0) }

/// The finished image, set up the way the README says. Only runs in tools/end-to-end, which also starts the containers. This side plays the iPhone and the
/// person who uses Gitea.
@Suite(.enabled(if: stand != nil), .crypto) struct EndToEndTests {
    private struct Arrived: Decodable {
        struct Message: Decodable { let payload: String; let collapse_id: String }
        let messages: [Message], states: [Data]
    }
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
        func newToken(_ name: String) async throws {
            struct Answer: Decodable { let sha1: String }
            let d = try await g.api("POST", "users/leo/tokens", #"{"name":"\#(name)","scopes":["read:repository","read:issue"]}"#, asUser: "leo").1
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
        let keys = PushKeys(), code = keys.code(relay: "relay.test", gitea: "git.test").text
        func choose(_ number: Int, red: Bool) async throws {
            var a = NotificationChoice()
            a["red", .sample] = ReasonChoice(isOn: red)
            _ = try await control("PUT", "settings", keys.sealed(SenderChoice(a, RepoLevels(server: "git.test"), AutomaticLabels(server: "git.test", labels: [])), number: number))
        }
        func arrived() async throws -> Arrived { try JSONDecoder().decode(Arrived.self, from: await control("GET", "")) }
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
        /// Up to three looks.
        func wait(_ what: String, _ done: () async throws -> Bool) async throws {
            let began = Date.now
            for _ in 0..<100 {
                if try await done() { print("STEP \(what): \(Int(Date.now.timeIntervalSince(began))) s"); return }
                try await Task.sleep(for: .milliseconds(500))
            }
            throw Failure(description: "\(what) did not happen. Arrived: \(try await messages()). Log: \(try await host("log"))")
        }

        try await choose(1, red: false)
        try await newToken("one")
        try write("setup-code", code + "\n")
        print("STEP up: \(try await host("up").suffix(200).replacingOccurrences(of: "\n", with: " "))")
        try await wait("1 set up") { try await messages() == ["set-up"] }
        try await wait("2 state") { try await states().last?.account == "leo" }
        try await wait("3 healthy") { try await host("health") == "healthy" }

        try await check(1, "success")
        try await wait("4 ready") { try await messages().count > 1 }
        #expect(try await messages() == ["set-up", "ready dom/a#1 x"])

        // A new container, as after an update. The volume stays.
        let before = try await states().count
        _ = try await host("recreate")
        try await wait("5 recreated") { try await states().count > before }
        #expect(try await Set(states().map(\.id)).count == 1)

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
        #expect(try await messages().filter { !$0.contains("#2") } == ["set-up", "ready dom/a#1 x", "red dom/a#1 x"])

        #expect(try await g.api("DELETE", "users/leo/tokens/one", asUser: "leo").0 == 204)
        try await wait("8 token gone") { try await messages().last == "access" }
        // The state goes out right after the notification, so it can arrive a moment later.
        try await wait("8 state says so") { try await states().last?.trouble == .tokenInvalid }
        try await wait("9 unhealthy") { try await host("health") == "unhealthy" }
        let old = token
        try await newToken("two")
        _ = try await host("token")
        try await wait("10 new token") { try await states().last?.trouble == nil }
        try await wait("11 healthy") { try await host("health") == "healthy" }

        let log = try await host("log")
        #expect(log.contains("Works again.") && log.contains("Running."))
        for secret in [old, token, code, keys.secret.address.text, "dom/a", "marmalade"] { #expect(!log.contains(secret)) }
        #expect(try await !messages().contains("unreadable"))
        print("STEP log: \(log.replacingOccurrences(of: "\n", with: " / "))")
    }
}
#endif
