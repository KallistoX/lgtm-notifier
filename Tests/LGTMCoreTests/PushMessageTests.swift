import Foundation
import Testing
@testable import LGTMCore

private let address = PushSecret().address
private let now = Date(timeIntervalSince1970: 1_798_000_000)
private let pr = NotificationTarget(server: "git.example", repo: "example/infra", number: 12, kind: .pull)
private func ready(title: String = "traefik 3.6.2 → 3.7.0", checks: ChecksSummary? = .green, reason: String = "ready") -> PushMessage {
    PushMessage(to: address, at: now, .item(pr, reason: reason, title: title, checks: checks))
}

@Suite(.crypto) struct PushMessageTests {
    @Test(arguments: [ChecksSummary?.none, .noChecks, .green, .allSkipped, .checkFailed("ci / test"), .checksFailed(3)]) func thereAndBack(_ checks: ChecksSummary?) throws {
        let n = ready(checks: checks)
        #expect(try PushMessage(plaintext: n.plaintext()) == n)
    }
    @Test func noticeThereAndBack() throws {
        for c in [PushMessage.Content.notice("probe"), .several(7)] {
            let n = PushMessage(to: address, at: now, c)
            #expect(try PushMessage(plaintext: n.plaintext()) == n)
        }
    }
    /// The words the notifier sends, and what an app from before them makes of the last one: a notice it does not know.
    @Test func noticesOfTheNotifier() throws {
        func text(_ c: PushMessage.Content) -> PushText { PushMessage(to: address, at: now, c).text(.neutral) }
        #expect(text(.notice("set-up")) == .setUp && text(.notice("access")) == .accessTrouble && text(.notice("new-sender")) == .newSender)
        #expect(text(.several(7)) == .several(7) && PushMessage(to: address, at: now, .several(7)).target == nil)
        let raw = String(decoding: try PushMessage(to: address, at: now, .several(7)).plaintext(), as: UTF8.self)
        #expect(raw.contains(#""notice":"several""#))
        #expect(try PushMessage(plaintext: Data(raw.replacingOccurrences(of: ":7", with: ":0").utf8)).content == .notice("several"))
    }
    @Test func allTheSameLength() throws {
        let long = String(repeating: "👨‍👩‍👧‍👦 \"Ü\"\n", count: 400)
        let all = [PushMessage(to: address, at: now, .notice("probe")), ready(), ready(title: long, checks: .checkFailed(long)), ready(title: String(repeating: "\u{1}", count: 5000))]
        #expect(Set(try all.map { try $0.plaintext().count }) == [PushMessage.length])
        // The relay does not accept more than 2700 bytes, and version, key and seal are added to it.
        #expect(PushMessage.length + 1 + 32 + 16 <= 2700)
    }
    @Test func longTitleIsShortenedBetweenCharacters() throws {
        guard case .item(_, _, let title, _) = try PushMessage(plaintext: ready(title: String(repeating: "👨‍👩‍👧‍👦", count: 400)).plaintext()).content else { Issue.record("not an item"); return }
        #expect(title.hasSuffix("…") && title.count > 5 && title.dropLast().allSatisfy { $0 == "👨‍👩‍👧‍👦" })
    }
    @Test func nonsenseIsNotRead() throws {
        let good = String(decoding: try ready().plaintext(), as: UTF8.self)
        for (old, new) in [("example/infra", "../infra"), (":12", ":0"), (address.text, "pra_x"), ("{", "[")] {
            #expect(good.contains(old))
            #expect(throws: (any Error).self) { try PushMessage(plaintext: Data(good.replacingOccurrences(of: old, with: new).utf8)) }
        }
        #expect(throws: (any Error).self) { try PushMessage(plaintext: Data()) }
    }

    @Test func onlyFreshAndForThisAddress() {
        let n = ready()
        #expect(n.isValid(for: address, at: now) && n.isValid(for: address, at: now + 86_400))
        // If the clock of the sender is ahead, that is no reason to stay silent.
        #expect(n.isValid(for: address, at: now - 300))
        #expect(!n.isValid(for: address, at: now + 86_401))
        #expect(!n.isValid(for: PushSecret().address, at: now))
    }

    @Test func textPerDetail() {
        #expect(ready().text(.neutral) == .item(.neutral(.ready)))
        #expect(ready().text(.everything) == .item(.everything(.ready, "#12 traefik 3.6.2 → 3.7.0", repo: "infra", .green)))
        #expect(PushMessage(to: address, at: now, .notice("probe")).text(.neutral) == .probe)
    }
    /// Then the app is older than the sender.
    @Test func unknownOnesRevealNothing() {
        #expect(ready(reason: "novel").text(.everything) == .unknownNews)
        #expect(PushMessage(to: address, at: now, .notice("novel")).text(.everything) == .unknownNews)
        #expect(ready(reason: "novel").target == pr)
    }
    @Test func targetIsWhatTheAppUnderstands() throws {
        let z = try #require(ready().target)
        #expect(NotificationTarget(["lgtm": z.userInfo]) == pr)
        #expect(PushMessage(to: address, at: now, .notice("probe")).target == nil)
    }
}

@Suite(.crypto) struct SetupCodeTests {
    private let code = SetupCode(relay: "push.example", gitea: "git.example:3000", address: address,
                                        slotKey: Data(repeating: 1, count: 32), verifyKey: Data(repeating: 2, count: 32))
    @Test func thereAndBack() throws {
        #expect(SetupCode(text: code.text) == code)
        #expect(SetupCode(text: "  \(code.text)\n") == code)
    }
    @Test func oneLineAndALinkAsWell() throws {
        let u = try #require(URL(string: code.text))
        #expect(u.scheme == "lgtm-notifier" && u.host() == "1")
        #expect(!code.text.contains { $0.isWhitespace })
    }
    @Test func damagedOrForeign() {
        #expect(SetupCode(text: "") == nil)
        #expect(SetupCode(text: String(code.text.dropLast(4))) == nil)
        #expect(SetupCode(text: code.text.replacingOccurrences(of: "//1/", with: "//2/")) == nil)
        #expect(SetupCode(text: code.text.replacingOccurrences(of: "lgtm-notifier", with: "https")) == nil)
        let short = SetupCode(relay: "push.example", gitea: "git.example", address: address, slotKey: Data([1]), verifyKey: Data([2]))
        #expect(SetupCode(text: short.text) == nil)
    }
    @Test func staysOutOfLogs() {
        var out = "\(code) \(String(reflecting: code))"
        dump(code, to: &out)
        #expect(!out.contains(address.text) && !out.contains("git.example"))
    }
}

@Suite(.crypto) struct PushKeysTests {
    private let z = PushKeys()
    private func userInfo(_ d: Data) -> [AnyHashable: Any] { ["aps": [:], "relay": ["v": 1, "type": "notification", "payload": d.base64url]] }
    private func message(_ to: DeliveryAddress? = nil, at: Date = now) -> PushMessage {
        PushMessage(to: to ?? z.secret.address, at: at, .item(pr, reason: "ready", title: "t", checks: nil))
    }

    @Test func onlyThisDeviceCanReadThem() throws {
        let n = message(), d = try n.sealed(for: z.publicKey)
        #expect(z.receiver(.everything).open(userInfo(d), at: now) == n)
        #expect(PushKeys().receiver(.everything).open(userInfo(d), at: now) == nil)
        #expect(d.count <= 2700 && d.range(of: Data("example".utf8)) == nil)
        // The same thing twice looks different on its way.
        #expect(try n.sealed(for: z.publicKey) != d)
    }
    @Test func modifiedOnesAreDropped() throws {
        let d = try message().sealed(for: z.publicKey), e = z.receiver(.everything)
        for position in [0, 1, 40, d.count - 1] {
            var k = d
            k[position] ^= 1
            #expect(e.open(userInfo(k), at: now) == nil)
        }
        for n in [0, 1, 33, d.count - 1] { #expect(e.open(userInfo(d.prefix(n)), at: now) == nil) }
        #expect(e.open(["relay": ["v": 1, "type": "handshake", "code": "abc"]], at: now) == nil)
    }
    @Test func oldAndForeignMessagesAreDropped() throws {
        let e = z.receiver(.everything)
        #expect(e.open(userInfo(try message(at: now - 90_000).sealed(for: z.publicKey)), at: now) == nil)
        #expect(e.open(userInfo(try message(address).sealed(for: z.publicKey)), at: now) == nil)
    }
    @Test func theExtensionGetsOnlyWhatItNeeds() throws {
        let e = z.receiver(.number), d = try JSONEncoder().encode(e), text = String(decoding: d, as: UTF8.self)
        #expect(!text.contains(z.secret.text) && !text.contains(z.secret.bytes.base64EncodedString()))
        let c = z.code(relay: "push.example", gitea: "git.example")
        #expect(!text.contains(c.slotKey.base64EncodedString()))
        #expect(try JSONDecoder().decode(Receiver.self, from: d).detail == .number)
        // A detail that this version does not know reveals nothing.
        #expect(try JSONDecoder().decode(Receiver.self, from: Data(text.replacingOccurrences(of: "nummer", with: "novel").utf8)).detail == .neutral)
    }
    @Test func anotherDetailWithTheSameKey() throws {
        let z = PushKeys(), n = message(z.secret.address)
        let e = z.receiver(.everything).with(.neutral)
        #expect(e.detail == .neutral)
        #expect(e.open(userInfo(try n.sealed(for: z.publicKey)), at: now) == n)
    }
    @Test func survivesBeingStored() throws {
        let w = try JSONDecoder().decode(PushKeys.self, from: JSONEncoder().encode(z))
        #expect(w.secret == z.secret && w.publicKey == z.publicKey)
        #expect(w.code(relay: "a", gitea: "b") == z.code(relay: "a", gitea: "b"))
    }
    @Test func theCodeHoldsNothingForReadingOrSigningIn() throws {
        let c = z.code(relay: "push.example", gitea: "git.example"), d = try JSONEncoder().encode(z)
        let confidential = try #require(try JSONSerialization.jsonObject(with: d) as? [String: Any])
        let text = String(decoding: try #require(Data(base64url: String(c.text.split(separator: "/").last!))), as: UTF8.self)
        #expect(c.address == z.secret.address)
        for k in ["geheimnis", "empfangsschluessel", "unterschrift"] {
            let bytes = try #require((confidential[k] as? String).flatMap { Data(base64Encoded: $0) }, "\(k)")
            #expect(!text.contains(bytes.base64url) && !text.contains(bytes.base64EncodedString()))
        }
    }
}
