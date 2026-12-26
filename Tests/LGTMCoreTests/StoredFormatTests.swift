import Foundation
import Testing
@testable import LGTMCore

/// Written by the last version that stored German names. Those entries are still on devices: If one of these fails, someone is signed out or loses
/// what they had chosen.
@Suite(.crypto) struct StoredFormatTests {
    private static let folder = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "Samples/stored")
    private func stored(_ name: String) throws -> Data { try Data(contentsOf: Self.folder.appending(path: "\(name).json")) }

    @Test func login() throws {
        let l = try JSONDecoder().decode(Login.self, from: stored("login"))
        #expect(l.server == Server(input: "git.example") && l.clientID == "invented-reading" && l.mergeClientID == "invented-merging" && l.account == 7)
        let t = try #require(l.tokens)
        #expect(t.access == "invented-access" && t.refresh == "invented-refresh" && t.expiry == Date(timeIntervalSince1970: 1_798_027_200) && t.verified)
    }
    @Test func mergeCredential() throws {
        let c = try JSONDecoder().decode(MergeCredential.self, from: stored("merge-credential"))
        #expect(c.clientID == "invented-merging" && c.refresh == "invented-refresh")
    }
    @Test func notificationChoice() throws {
        var a = NotificationChoice()
        a.restore(try stored("notification-choice"), server: "git.example")
        #expect(!a["ready", .sample].isOn)
        #expect(a["red", .sample] == ReasonChoice(isOn: true, labels: LabelFilter(kind: .only, labels: ["alle", "Kind/Bug"], unlabeled: true), delay: 15))
        #expect(a["new", .sample] == ReasonChoice(isOn: true, labels: LabelFilter(kind: .except, labels: ["bot"]), delay: 5))
        #expect(a["comment", .sample] == ReasonChoice(isOn: true) && a["issue", .sample] == ReasonChoice(isOn: true))
        #expect(a.evenIfHidden == ["example/alle"])
        // Saved again it has the new names and says the same.
        let d = try #require(a.stored(server: "git.example"))
        var b = NotificationChoice()
        b.restore(d, server: "git.example")
        #expect(b == a && !String(decoding: d, as: UTF8.self).contains("einzeln"))
    }
    @Test func repoLevels() throws {
        let a = RepoLevels.read(try stored("repo-levels"), server: "git.example")
        #expect(a.chosenLevels == ["example/alle": .all, "example/meine": .mine, "example/aus": .hidden])
        let d = try JSONEncoder().encode(a)
        #expect(RepoLevels.read(d, server: "git.example") == a && !String(decoding: d, as: UTF8.self).contains("stufen"))
    }
    @Test func automaticLabels() throws {
        #expect(AutomaticLabels.read(try stored("automatic-labels"), server: "git.example") == AutomaticLabels(server: "git.example", labels: ["automerge"]))
    }
    @Test(arguments: [("neutral", NotificationDetail.neutral), ("nummer", .number), ("titel", .title), ("alles", .everything)])
    func detail(_ old: String, _ now: NotificationDetail) { #expect(NotificationDetail(stored: old) == now) }

    @Test func pushKeys() throws {
        let p = try JSONDecoder().decode(PushKeys.self, from: stored("push-keys"))
        #expect(p.number == 7 && p.sender == Data(repeating: 5, count: 32) && p.secret.bytes == Data(repeating: 1, count: 32))
        // Written by this version it looks the same, so an older app can still read it.
        let old = try JSONSerialization.jsonObject(with: stored("push-keys")) as? NSDictionary
        #expect(try JSONSerialization.jsonObject(with: JSONEncoder().encode(p)) as? NSDictionary == old)
    }
    @Test func receiver() throws {
        let p = try JSONDecoder().decode(PushKeys.self, from: stored("push-keys")), r = try JSONDecoder().decode(Receiver.self, from: stored("receiver"))
        #expect(r.detail == .title)
        let now = Date(timeIntervalSince1970: 1_798_000_000), m = PushMessage(to: p.secret.address, at: now, .notice("probe"))
        let d = try m.sealed(for: p.publicKey)
        #expect(r.open(["relay": ["v": 1, "type": "notification", "payload": d.base64url]], at: now) == m)
    }
}
