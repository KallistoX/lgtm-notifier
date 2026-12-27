import Foundation
import Testing
@testable import LGTMCore

/// Written by the notifier, see `notifier/tests/samples.rs`. The app has to read what it sends.
@Suite(.crypto) struct RustSampleTests {
    private static let folder = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "Samples")
    private func sample(_ name: String) throws -> Data { try Data(contentsOf: Self.folder.appending(path: name)) }
    private let at = Date(timeIntervalSince1970: 1_798_000_000), sender = Data(repeating: 5, count: 32)

    /// The iPhone in the samples.
    private func keys() throws -> PushKeys {
        func key(_ n: UInt8) -> String { Data(repeating: n, count: 32).base64EncodedString() }
        let o: [String: Any] = ["geheimnis": key(1), "empfangsschluessel": key(2), "zettelschluessel": key(3), "unterschrift": key(4), "nummer": 7]
        return try JSONDecoder().decode(PushKeys.self, from: JSONSerialization.data(withJSONObject: o))
    }
    private func code() throws -> SetupCode { try keys().code(relay: "push.test", gitea: "git.example") }
    private func derived() throws -> [String: String] { try JSONDecoder().decode([String: String].self, from: sample("rust/derived.json")) }

    @Test func state() throws {
        let s = try keys().state(sample("rust/state-v1.bin"))
        #expect(try s.id == Data(base64Encoded: #require(derived()["sender"])))
        #expect(s == SenderState(id: s.id, account: "mira", at: at, version: "1.0.0", problem: "gitea", catalog: Catalog(
            reasons: ["comment", "issue", "new", "ready", "red"].map { .init(key: $0, name: $0, onByDefault: $0 == "ready") }, labels: Catalog.sample.labels
        ), usedSettings: 7, misunderstood: true))
    }

    @Test func messages() throws {
        let p = try keys()
        func opened(_ name: String) throws -> PushMessage.Content? {
            let info: [AnyHashable: Any] = ["relay": ["v": 1, "type": "notification", "payload": try sample("rust/message-\(name)-v1.bin").base64url]]
            let m = p.receiver(.neutral).open(info, at: at)
            #expect(m?.at == at && m?.to == p.secret.address)
            return m?.content
        }
        #expect(try opened("notice") == .notice(PushMessage.newSender))
        #expect(try opened("several") == .several(9))
        let title = "Größer: \"a/b\" " + String(repeating: "x", count: 370) + "👨‍👩‍👧‍👦 und mehr"
        let item = PushMessage.Content.item(NotificationTarget(server: "git.example", repo: "example/web", number: 12, kind: .pull), reason: "red", title: title, checks: .checkFailed("build"))
        // Shortened at the same place.
        #expect(try opened("item") == PushMessage(plaintext: PushMessage(to: p.secret.address, at: at, item).plaintext()).content)
        guard case .item(_, _, let short, _) = try opened("item") else { Issue.record(); return }
        #expect(short.hasSuffix("x…"))
    }

    /// Written in Rust only for this test. The app is the one that writes them.
    @Test func settings() throws {
        let theirs = try code().settings(sample("rust/settings-v1.bin")), ours = try code().settings(sample("settings-v1.bin"))
        #expect(theirs == ours && !theirs.misunderstood)
    }
}
