import Foundation
import Testing
@testable import LGTMCore
@testable import LGTMNotifier

/// Written by the notifier in Rust, see `notifier/tests/samples.rs`. The app has to read what it sends, and the notifier in Swift its memory, so that people
/// can go back.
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

    @Test func derivedNames() throws {
        let d = try derived(), c = try code()
        #expect(d["fingerprint"] == c.fingerprint && d["collapseID"] == c.collapseID("example/web#12 ready"))
    }

    /// The same content as in `memory/everything.json`, which Swift wrote and Rust reads.
    @Test func memory() throws {
        let theirs = try JSONDecoder().decode(Memory.self, from: sample("rust/memory.json")), ours = try everything()
        #expect(theirs.state == ours.state && theirs.account == 7 && theirs.accessReported && theirs.healthyUntil == ours.healthyUntil)
        let a = try #require(theirs.app)
        #expect(try a.code == code().fingerprint && a.key.id == Data(base64Encoded: #require(derived()["sender"])) && a.number == 7 && a.welcomed && a.announced)
        // Down to the last digit of the times.
        func object(_ m: Memory) throws -> Data { try JSONEncoder().encode(m) }
        #expect(try losesNothing(object(theirs), sample("memory/everything.json")) && losesNothing(sample("memory/everything.json"), object(theirs)))
    }

    private func everything() throws -> Memory {
        func date(_ d: Double) -> Date { Date(timeIntervalSinceReferenceDate: d) }
        func entry(_ s: [String: NotificationState.Status]) -> NotificationState.Entry {
            .init(sha: "0123456789abcdef", since: date(819_692_800.123_456_7), seen: date(819_692_860), labels: ["Kind/Bug", "größer"], statuses: s, allowed: ["ready", "red"], automatic: true)
        }
        // `NotificationState` only lets itself be read. The parts are encoded one by one, so the form is still Swift's.
        struct State: Encodable { let last: Date, pulls: [String: NotificationState.Entry], complete, unseen: Set<String> }
        struct App: Encodable { let code: String, key: [String: Data], number: Int, welcomed, announced: Bool }
        struct Whole: Encodable { let state: State, account: Int, accessReported: Bool, healthyUntil: Date, app: App }
        let whole = try Whole(
            state: State(last: date(819_692_860.987_654_3), pulls: [
                "example/web#12": entry(["new": .known, "ready": .waiting(date(819_692_800.000_000_1)), "red": .sent]), "example/web#13": entry([:]),
            ], complete: ["example/web"], unseen: ["example/infra", "other"]),
            account: 7, accessReported: true, healthyUntil: date(819_694_660.5),
            app: App(code: code().fingerprint, key: ["key": sender], number: 7, welcomed: true, announced: true))
        return try JSONDecoder().decode(Memory.self, from: JSONEncoder().encode(whole))
    }

    /// Only for a new format: writes `memory/everything.json` again, into the folder in `LGTM_SAMPLES`.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LGTM_SAMPLES"] != nil)) func write() throws {
        let e = JSONEncoder()
        e.outputFormatting = .sortedKeys
        try e.encode(everything()).write(to: URL(filePath: #require(ProcessInfo.processInfo.environment["LGTM_SAMPLES"])).appending(path: "everything.json"))
    }
}
