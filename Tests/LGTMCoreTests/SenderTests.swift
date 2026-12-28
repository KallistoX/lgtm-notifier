import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import LGTMCore

private let now = Date(timeIntervalSince1970: 1_798_000_000)
private let senderID = Data(repeating: 7, count: 32), otherID = Data(repeating: 8, count: 32)
private func state(_ id: Data = senderID, at: Date = now, trouble: String? = nil, used: Int? = nil, misunderstood: Bool = false) -> SenderState {
    SenderState(id: id, account: "mira", at: at, version: "1.0.0", problem: trouble, catalog: .sample, usedSettings: used, misunderstood: misunderstood)
}
private func choice(hidden: String = "example/infra") -> SenderChoice {
    var a = NotificationChoice(), s = RepoLevels(server: "git.example")
    a["red", .sample] = ReasonChoice(isOn: true, labels: LabelFilter(kind: .except, labels: ["Kind/Bug"], unlabeled: true), delay: 15)
    s.set(hidden, .hidden)
    s.set("example/web", .mine)
    a.evenIfHidden = [hidden]
    return SenderChoice(a, s, AutomaticLabels(server: "git.example", labels: ["automerge"]))
}
private func json(_ s: String) -> Data { Data(s.utf8) }

/// App and sender are updated separately. One thing the other side does not know must not make everything unreadable.
@Suite struct TolerantReadingTests {
    private func read(_ choice: String) throws -> SenderChoice { try JSONDecoder().decode(SenderChoice.self, from: json(choice)) }

    @Test func unknownLevelOfOneRepo() throws {
        let w = try read(#"{"reasons":{},"repoLevels":{"a/b":"half","a/c":"hidden"},"evenIfHidden":["a/c"],"automaticLabels":["auto"]}"#)
        #expect(w.repoLevels == ["a/c": .hidden] && w.evenIfHidden == ["a/c"] && w.automaticLabels == ["auto"])
    }
    @Test func unknownKindOfLabelFilter() throws {
        let w = try read(#"{"reasons":{"red":{"isOn":true,"labels":{"kind":"pattern","labels":["x"],"unlabeled":false},"delay":5}}}"#)
        // Rather one notification too many than silence.
        #expect(w.reasons == ["red": ReasonChoice(isOn: true, delay: 5)])
    }
    @Test func missingFieldsGetTheirDefault() throws {
        #expect(try read(#"{"reasons":{"red":{"isOn":true},"new":{"delay":5}}}"#).reasons == ["red": ReasonChoice(isOn: true)])
        let w = try read("{}")
        #expect(w.reasons.isEmpty && w.repoLevels.isEmpty && w.evenIfHidden.isEmpty && w.automaticLabels.isEmpty)
    }
    @Test func catalog() throws {
        let k = try JSONDecoder().decode(Catalog.self, from: json(#"{"reasons":[{"key":"ready"},{"name":"?"},7,{"key":"red","name":"Red","onByDefault":true}]}"#))
        #expect(k.reasons.map(\.key) == ["ready", "red"] && k.reasons.map(\.onByDefault) == [false, true] && k.labels.isEmpty)
    }
    @Test func state() throws {
        let id = senderID.base64EncodedString()
        let s = try JSONDecoder().decode(SenderState.self, from: json(#"{"id":"\#(id)","at":5,"new":[1],"catalog":7}"#))
        #expect(s.seen == Date(timeIntervalSince1970: 5) && s.catalog == nil && s.usedSettings == nil && !s.misunderstood)
        // Without these two it says nothing.
        for bad in [#"{"id":"\#(id)"}"#, #"{"at":5}"#, #"{"id":"AAAA","at":5}"#] {
            #expect(throws: (any Error).self) { try JSONDecoder().decode(SenderState.self, from: json(bad)) }
        }
    }
    /// Otherwise the app could not count on from there.
    @Test(arguments: [-1, Int.max]) func impossibleNumber(_ n: Int) throws {
        let s = try JSONDecoder().decode(SenderState.self, from: json(#"{"id":"\#(senderID.base64EncodedString())","at":5,"settings":\#(n)}"#))
        #expect(s.usedSettings == nil)
    }
    /// What someone chose on this device survives, too.
    @Test func rememberedChoice() {
        var a = NotificationChoice()
        a.restore(json(#"{"server":"s","choices":{"red":{"isOn":true,"labels":{"kind":"new"}},"new":7},"evenIfHidden":[]}"#), server: "s")
        #expect(a["red", .sample] == ReasonChoice(isOn: true) && a["new", .sample] == ReasonChoice(isOn: false))
    }
    @Test func newReasons() {
        #expect(LGTMCoreTests.state(trouble: "settings").trouble == .settingsUnreadable)
        #expect(LGTMCoreTests.state(trouble: "limit").trouble == .limitReached)
    }
}

@Suite struct LosesNothingTests {
    @Test(arguments: [
        (#"{"a":1,"b":[1,2]}"#, #"{"b":[2,1],"a":1,"c":0}"#, true), (#"{"a":null}"#, "{}", true), (#"{"a":true}"#, #"{"a":true}"#, true),
        (#"{"a":1}"#, #"{"a":2}"#, false), (#"{"a":{"b":"x"}}"#, #"{"a":{}}"#, false), (#"{"a":["x","y"]}"#, #"{"a":["x"]}"#, false),
        (#"{"a":"1"}"#, #"{"a":1}"#, false), (#"{"a":[]}"#, #"{"a":{}}"#, false), ("x", "{}", false),
    ]) func compares(_ original: String, _ again: String, _ same: Bool) { #expect(losesNothing(json(original), json(again)) == same) }
}

@Suite(.crypto) struct SenderMemoryTests {
    private func memory(_ reports: SenderReport..., checked: Date = now) -> SenderMemory {
        var m = SenderMemory(server: "git.example")
        for r in reports { m.take(r, at: checked) }
        return m
    }
    @Test func nobodyReportedYet() {
        #expect(memory().health == nil && memory(.none).health == nil && memory(.none).state == nil)
    }
    @Test func silentAfterAnHour() {
        #expect(memory(.accepted(state()), checked: now + 3600).health == .good)
        #expect(memory(.accepted(state()), checked: now + 3601).health == .silent)
        // Its clock is ahead.
        #expect(memory(.accepted(state(at: now + 900))).health == .good)
        // Silence is worse than what it said last.
        #expect(memory(.accepted(state(trouble: "gitea")), checked: now + 7200).health == .silent)
    }
    /// Turning notifications off and on deletes it at the relay.
    @Test func theLastStateStays() {
        var m = memory(.accepted(state()))
        m.take(.none, at: now + 60)
        #expect(m.state == state() && m.health != .silent)
    }
    /// The sender only asks once in a while after notifications were off. Until then nothing is wrong.
    @Test func turnedOnAgainAfterDays() throws {
        var m = memory(.accepted(state(used: 3)))
        let later = now + 3 * 86400
        m.take(.none, at: later)
        m.stored(4, at: later)
        #expect(m.health == .applying && NotificationHint(.on, running: true, failed: false, m) == nil)
        // The app looks again and again, and may have been closed in between.
        m = try JSONDecoder().decode(SenderMemory.self, from: #require(m.encoded()))
        m.take(.none, at: later + 3600)
        #expect(m.health == .applying)
        m.take(.none, at: later + 4800)
        #expect(m.health == .silent && NotificationHint(.on, running: true, failed: false, m) == .notArriving)
        m.take(.accepted(state(at: later + 4900, used: 4)), at: later + 4900)
        #expect(m.health == .good)
        // The next time it counts from the beginning.
        m.take(.none, at: later + 90000)
        #expect(m.health == .applying)
    }
    @Test func trouble() { #expect(memory(.accepted(state(trouble: "gitea"))).health == .trouble(.giteaUnreachable)) }
    @Test func settingsInUse() {
        var m = memory(.accepted(state(used: 3)))
        m.stored(4, at: now)
        #expect(m.health == .applying)
        // The time counts from when they got there, however often the app looks.
        m.stored(4, at: now + 200)
        m.take(.accepted(state(at: now + 300, used: 3)), at: now + 300)
        #expect(m.health == .applying)
        m.take(.accepted(state(at: now + 300, used: 3)), at: now + 301)
        #expect(m.health == .settingsNotUsed)
        m.take(.accepted(state(at: now + 320, used: 4)), at: now + 330)
        #expect(m.health == .good)
        m.take(.accepted(state(at: now + 320, used: 4, misunderstood: true)), at: now + 330)
        #expect(m.health == .misunderstood)
        // It knows a higher number than this device. The app counts on from there.
        m.take(.accepted(state(at: now + 320, used: 41)), at: now + 330)
        #expect(m.isBehind)
    }
    @Test func aNewcomerAsksAndTheOldOneStays() {
        var m = memory(.accepted(state()), .newcomer(state(otherID)))
        #expect(m.state == state() && m.newcomer == state(otherID))
        // The old one writes again. The question stays.
        m.take(.accepted(state(at: now + 60)), at: now + 60)
        #expect(m.newcomer != nil && m.state?.seen == now + 60)
        m.decline()
        m.take(.newcomer(state(otherID)), at: now + 90)
        #expect(m.newcomer == nil)
        m.take(.newcomer(state(Data(repeating: 9, count: 32))), at: now + 90)
        #expect(m.newcomer != nil)
    }
    /// Both write to the same place at the relay. Whoever wrote last covers what the other one said.
    @Test func declinedSenderDoesNotMakeTheCurrentOneLookSilent() {
        var m = memory(.accepted(state()), .newcomer(state(otherID)))
        m.decline()
        let later = now + 7200
        m.take(.newcomer(state(otherID, at: later - 60)), at: later)
        #expect(m.health != .silent && NotificationHint(.on, running: true, failed: false, m) == nil)
        // Since then the current one should have written again.
        m.take(.newcomer(state(otherID, at: later - 1800)), at: later)
        #expect(m.health == .silent)
    }
    /// The app stores the settings again when this says so.
    @Test func theSettingsHaveToGoOutAgain() {
        var m = SenderMemory(server: "git.example")
        #expect(!m.take(.none, at: now) && m.take(.accepted(state()), at: now))
        m.stored(4, at: now)
        #expect(!m.take(.accepted(state(used: 4)), at: now) && !m.take(.newcomer(state(otherID, used: 9)), at: now))
        #expect(m.take(.accepted(state(used: 5)), at: now) && m.take(.accepted(state(otherID)), at: now))
    }
    @Test func theNewcomerTakesOver() {
        var m = memory(.accepted(state()), .newcomer(state(otherID)))
        m.take(.accepted(state(otherID)), at: now)
        #expect(m.state == state(otherID) && m.newcomer == nil)
    }
}

@Suite struct NotificationHintTests {
    private func hint(_ s: NotificationSetup, running: Bool = true, failed: Bool = false, _ reports: SenderReport..., checked: Date = now) -> NotificationHint? {
        var m = SenderMemory(server: "git.example")
        for r in reports { m.take(r, at: checked) }
        return NotificationHint(s, running: running, failed: failed, m)
    }
    @Test func afterSigningInAgain() {
        #expect(NotificationSetup(wanted: true, hasKeys: true) == .on)
        // A new iPhone gets the settings from the old one, but not the keys.
        #expect(NotificationSetup(wanted: true, hasKeys: false) == .missing)
        #expect(NotificationSetup(wanted: false, hasKeys: true) == .off && NotificationSetup(wanted: false, hasKeys: false) == .off)
    }
    /// Never wanted, or turned off on purpose, in the app or in iOS.
    @Test func whoTurnedThemOffNeverSeesIt() {
        let bad: [SenderReport] = [.none, .accepted(state(trouble: "gitea")), .newcomer(state(otherID))]
        for r in bad {
            #expect(hint(.off, failed: true, r, checked: now + 7200) == nil)
            #expect(hint(.on, running: false, failed: true, r, checked: now + 7200) == nil)
        }
        #expect(NotificationHint(.off, running: true, failed: true, nil) == nil)
    }
    @Test func newDevice() { #expect(hint(.missing, running: false) == .notSetUp) }
    @Test func nothingArrives() {
        #expect(hint(.on, .accepted(state())) == nil)
        #expect(hint(.on, .accepted(state()), checked: now + 7200) == .notArriving)
        #expect(hint(.on, .accepted(state(trouble: "limit"))) == .notArriving)
        #expect(hint(.on, failed: true) == .notArriving)
        // They do arrive, only with the previous settings.
        #expect(hint(.on, .accepted(state(misunderstood: true))) == nil)
    }
    /// There is no sender yet. The settings say so.
    @Test func nobodyHasEverSentAnything() { #expect(hint(.on) == nil && hint(.on, .none, checked: now + 7200) == nil) }
    @Test func aNewcomerWaits() {
        #expect(hint(.on, .accepted(state()), .newcomer(state(otherID))) == .newSender)
        #expect(hint(.on, .accepted(state()), .newcomer(state(otherID)), checked: now + 7200) == .newSender)
    }
}

/// Fixed keys, only for these tests.
private func access(sender: Data? = nil, number: Int = 0) throws -> PushKeys {
    func key(_ n: UInt8) -> String { Data(repeating: n, count: 32).base64EncodedString() }
    var o: [String: Any] = ["geheimnis": key(1), "empfangsschluessel": key(2), "zettelschluessel": key(3), "unterschrift": key(4), "nummer": number]
    o["versender"] = sender?.base64EncodedString()
    return try JSONDecoder().decode(PushKeys.self, from: JSONSerialization.data(withJSONObject: o))
}
private func code(_ p: PushKeys) -> SetupCode { p.code(relay: "push.test", gitea: "git.example") }

@Suite(.crypto) struct SenderSealTests {
    private let p = PushKeys(), key = SenderKey()

    @Test func theKeySurvivesARestart() throws {
        #expect(try JSONDecoder().decode(SenderKey.self, from: JSONEncoder().encode(key)).id == key.id && key.id.count == 32)
        #expect("\(key)" == "***")
    }
    @Test func everythingInTheStateArrives() throws {
        let s = state(key.id, trouble: "gitea", used: 12, misunderstood: true)
        #expect(try p.state(code(p).sealed(s, by: key)) == s)
    }
    /// Someone with the setup code can encrypt, but not speak for another sender.
    @Test func nobodySignsForAnotherSender() throws {
        #expect(throws: SlotError.unreadable) { try p.state(code(p).sealed(state(key.id), by: SenderKey())) }
    }
    @Test func theSenderLearnsWhoIsAccepted() throws {
        #expect(try code(p).settings(p.sealed(choice(), number: 1)).accepts(senderID))
        var q = p
        q.sender = senderID
        let e = try code(p).settings(q.sealed(choice(), number: 1))
        #expect(e.accepts(senderID) && !e.accepts(otherID) && !e.misunderstood)
    }
    @Test func theSenderNoticesWhatItDoesNotKnow() throws {
        func opened(_ change: (inout [String: Any]) -> Void) throws -> SenderSettings {
            var o = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(SenderSettings(number: 3, publicKey: p.publicKey, choice: choice(), acceptedSender: nil))) as? [String: Any])
            change(&o)
            return try code(p).settings(p.sealed(JSONSerialization.data(withJSONObject: o)))
        }
        #expect(try !opened { _ in }.misunderstood)
        let extra = try opened { $0["quietHours"] = "22-7" }
        #expect(extra.misunderstood && extra.choice == choice())
        let level = try opened { o in
            var w = o["choice"] as! [String: Any]
            w["repoLevels"] = ["example/infra": "hidden", "example/web": "half"]
            o["choice"] = w
        }
        #expect(level.misunderstood && level.choice.repoLevels == ["example/infra": .hidden] && level.number == 3)
        // Without a key or a choice there is nothing to send.
        for k in ["number", "publicKey", "choice"] { #expect(throws: SlotError.unreadable) { try opened { $0[k] = nil } } }
    }
    /// Entries on devices have no accepted sender yet.
    @Test func theAcceptedSenderIsOptionalInTheKeychain() throws {
        #expect(try access().sender == nil)
        #expect(try JSONDecoder().decode(PushKeys.self, from: JSONEncoder().encode(access(sender: senderID))).sender == senderID)
    }
    @Test func theMemoryBelongsToTheAcceptedSender() throws {
        var m = SenderMemory(server: "git.example")
        m.take(.accepted(state()), at: now)
        let d = m.encoded(), mine = try access(sender: senderID)
        #expect(SenderMemory.read(d, server: "git.example", mine).state == state())
        // Only a new look says whether it is silent.
        #expect(SenderMemory.read(d, server: "git.example", mine).health == nil)
        // Another server, a new setup code, signed out, or damaged.
        #expect(SenderMemory.read(d, server: "else.example", mine).state == nil)
        #expect(SenderMemory.read(d, server: "git.example", PushKeys()).state == nil)
        #expect(SenderMemory.read(d, server: "git.example", nil).state == nil)
        #expect(SenderMemory.read(json("?"), server: "git.example", mine).state == nil)
    }
}

/// Written on 2026-12-25 and never again: Every later version has to read them. If one of these fails, the format needs a new version.
@Suite(.crypto) struct FormatSampleTests {
    private static let folder = repoFolder.appending(path: "samples")
    private func sample(_ name: String) throws -> Data { try Data(contentsOf: Self.folder.appending(path: name)) }

    @Test func settings() throws {
        let e = try code(access()).settings(sample("settings-v1.bin"))
        #expect(e.number == 7 && e.choice == choice() && e.acceptedSender == senderID && !e.misunderstood)
        #expect(try e.publicKey == access().publicKey)
    }
    @Test func senderState() throws {
        let s = try access().state(sample("state-v1.bin"))
        #expect(s == state(s.id, trouble: "gitea", used: 7, misunderstood: true))
    }
    /// Encrypted with a third implementation, `cryptography` for Python, for the keys in `stored`.
    @Test func message() throws {
        let p = try JSONDecoder().decode(PushKeys.self, from: Data(contentsOf: URL(filePath: #filePath).deletingLastPathComponent().appending(path: "Samples/stored/push-keys.json"))), now = Date(timeIntervalSince1970: 1_798_000_000)
        let info: [AnyHashable: Any] = ["relay": ["v": 1, "type": "notification", "payload": try sample("message-v1.bin").base64url]]
        #expect(p.receiver(.neutral).open(info, at: now) == PushMessage(to: p.secret.address, at: now, .notice("probe")))
    }
    @Test func setupCode() throws {
        #expect(try SetupCode(text: String(decoding: sample("setup-code-v1.txt"), as: UTF8.self)) == code(access()))
    }
}

extension NetworkTests { @Suite(.timeLimit(.minutes(1))) struct SenderExchangeTests {
    private let p = PushKeys(), key = SenderKey()
    private func start() -> (FakeRelay, AccessStore) {
        let n = FakeRelay()
        n.knows(p.secret)
        n.install()
        return (n, AccessStore(p))
    }
    private func report(_ n: FakeRelay, _ s: SenderState, by key: SenderKey) throws { n.leave(try code(p).sealed(s, by: key), p.secret, "state") }
    private func arrived(_ n: FakeRelay) throws -> SenderSettings { try code(p).settings(#require(n.stored(p.secret, "settings"))) }

    @Test func theFirstSenderIsAcceptedOnItsOwn() async throws {
        let (n, f) = start()
        #expect(try await f.exchange.report(as: p.secret) == .none && f.content?.sender == nil)
        try await f.exchange.transfer(choice(), as: p.secret)
        try report(n, state(key.id), by: key)
        #expect(try await f.exchange.report(as: p.secret) == .accepted(state(key.id)))
        #expect(f.content?.sender == key.id && f.content?.number == 1)
        // Same choice, but now the sender has to learn that it is the one.
        #expect(try await f.exchange.transfer(choice(), as: p.secret) == 2)
        #expect(try arrived(n).acceptedSender == key.id)
    }
    @Test func anotherOneHasToWait() async throws {
        let (n, f) = start(), other = SenderKey()
        try report(n, state(key.id), by: key)
        _ = try await f.exchange.report(as: p.secret)
        try report(n, state(other.id), by: other)
        #expect(try await f.exchange.report(as: p.secret) == .newcomer(state(other.id)))
        #expect(f.content?.sender == key.id)
        try await f.exchange.accept(state(other.id), as: p.secret)
        #expect(f.content?.sender == other.id)
        try await f.exchange.transfer(choice(), as: p.secret)
        #expect(try arrived(n).accepts(other.id) && !arrived(n).accepts(key.id))
    }
    @Test func unreadableStateChangesNothing() async throws {
        let (n, f) = start()
        n.leave(Data([1, 2, 3]), p.secret, "state")
        await #expect(throws: SlotError.unreadable) { try await f.exchange.report(as: p.secret) }
        try report(n, state(key.id), by: SenderKey())
        await #expect(throws: SlotError.unreadable) { try await f.exchange.report(as: p.secret) }
        #expect(f.content?.sender == nil)
    }
    /// Someone signed out or created a new code while the request was running.
    @Test func theAnswerBelongsToTheOldCode() async throws {
        for after in [nil, PushKeys()] {
            let (n, f) = start()
            try report(n, state(key.id), by: key)
            let next = FakeServer.answer
            FakeServer.install { r in f.content = after; return next(r) }
            await #expect(throws: CancellationError.self) { try await f.exchange.report(as: p.secret) }
            #expect(f.content?.sender == nil)
        }
    }
    /// The iPhone came from a backup and counts from 5, while the sender already knows 41.
    @Test func countsOnFromWhatTheSenderKnows() async throws {
        let (n, f) = start()
        f.content?.number = 5
        #expect(try await f.exchange.transfer(choice(), as: p.secret, used: 41) == 42)
        #expect(try arrived(n).isValid(after: 41) && f.content?.number == 42)
        // Already there and high enough.
        #expect(try await f.exchange.transfer(choice(), as: p.secret, used: 42) == 42)
        // Even if the same choice is stored, it has to come again with a higher number.
        #expect(try await f.exchange.transfer(choice(), as: p.secret, used: 50) == 51)
    }
    @Test func aHugeNumberDoesNotBreakAnything() async throws {
        let (n, f) = start()
        n.leave(try p.sealed(choice(hidden: "a/b"), number: .max), p.secret, "settings")
        try await f.exchange.transfer(choice(), as: p.secret)
        #expect(try arrived(n).choice == choice())
    }
} }
