import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import LGTMCore

private let catalog = Catalog.sample
/// Enough for every kind of setting to occur.
private func choice(_ change: (inout NotificationChoice, inout RepoLevels, inout AutomaticLabels) -> Void = { _, _, _ in }) -> SenderChoice {
    var a = NotificationChoice(), s = RepoLevels(server: "git.example"), l = AutomaticLabels(server: "git.example", labels: ["automerge"])
    a.isOn = true
    a["red", catalog] = ReasonChoice(isOn: true, labels: LabelFilter(kind: .except, labels: ["Kind/Bug"], unlabeled: true), delay: 15)
    s.set("example/infra", .hidden)
    s.set("example/web", .mine)
    a.evenIfHidden = ["example/infra"]
    change(&a, &s, &l)
    return SenderChoice(a, s, l)
}
private let id = Data(repeating: 7, count: 32)
private func state(_ at: Date = Date(timeIntervalSince1970: 1_798_000_000), id: Data = id, account: String? = "mira", problem: String? = nil) -> SenderState {
    SenderState(id: id, account: account, at: at, version: "1.0.0", problem: problem, catalog: catalog)
}

@Suite struct SenderChoiceTests {
    @Test func thereAndBack() throws {
        #expect(try JSONDecoder().decode(SenderChoice.self, from: JSONEncoder().encode(choice())) == choice())
    }
    @Test func everyChangeCounts() {
        #expect(choice() == choice())
        #expect(choice { a, _, _ in a["new", catalog].isOn = true } != choice())
        #expect(choice { a, _, _ in a.evenIfHidden = [] } != choice())
        #expect(choice { _, s, _ in s.set("example/web", .all) } != choice())
        #expect(choice { _, _, l in l.labels = [] } != choice())
    }
    /// It stays on the iPhone, the sender does not have to know it.
    @Test func detailAndMainSwitchDoNotComeAlong() {
        #expect(choice { a, _, _ in a.detail = .everything; a.isOn = false } == choice())
    }
    /// Otherwise the read access could be lured to a foreign address.
    @Test func theAddressOfGiteaIsNotInThere() throws {
        #expect(!String(decoding: try JSONEncoder().encode(choice()), as: UTF8.self).contains("git.example"))
    }
}

@Suite(.crypto) struct StoredChoiceTests {
    private func choice() -> NotificationChoice {
        var a = NotificationChoice()
        a["red", catalog] = ReasonChoice(isOn: true, labels: LabelFilter(kind: .only, labels: ["x"]), delay: 5)
        a.evenIfHidden = ["example/infra"]
        return a
    }
    @Test func survivesARestart() {
        var new = NotificationChoice()
        new.isOn = true; new.detail = .title
        new.restore(choice().stored(server: "git.example"), server: "git.example")
        #expect(new["red", catalog] == choice()["red", catalog] && new.evenIfHidden == ["example/infra"])
        // These two are stored elsewhere.
        #expect(new.isOn && new.detail == .title)
    }
    @Test func onlyCountsForItsServer() {
        for d in [choice().stored(server: "git.example"), Data("nonsense".utf8), nil] {
            var new = choice()
            new.restore(d, server: "other.example")
            #expect(new == NotificationChoice())
        }
    }
}

@Suite struct SenderStateTests {
    @Test func reasonsTheAppKnows() {
        #expect(state().trouble == nil)
        #expect(state(problem: "too-many-scopes").trouble == .tooManyScopes)
        // Newer than this app. It still has to be visible that something is wrong.
        #expect(state(problem: "novel").trouble == .unknown)
    }
    @Test func timeAndAccount() {
        #expect(state().seen == Date(timeIntervalSince1970: 1_798_000_000) && state().account == "mira")
    }
}

@Suite struct RetryPauseTests {
    @Test func theRelayNamesThePause() {
        #expect(RelayError.rateLimited(after: 42).pause(after: 0) == .seconds(42))
        #expect(RelayError.rateLimited(after: 0).pause(after: 0) == .seconds(1))
        #expect(RelayError.rateLimited(after: nil).pause(after: 3) == .seconds(60))
        // Nobody waits in front of the screen for longer than an hour.
        #expect(RelayError.rateLimited(after: 999_999).pause(after: 0) == .seconds(3600))
    }
    @Test(arguments: [RelayError.unreachable, .outage]) func otherwiseItGetsLonger(_ f: RelayError) {
        #expect([0, 1, 2, 5, 500].map { f.pause(after: $0) } == [30, 60, 120, 900, 900].map { .seconds($0) })
    }
    @Test(arguments: [RelayError.tooLarge, .unknownAddress, .addressBlocked, .deviceBlocked, .unreadable])
    func tryingAgainDoesNotHelp(_ f: RelayError) { #expect(f.pause(after: 0) == nil) }
}

@Suite(.crypto) struct SlotSealTests {
    private let z = PushKeys()
    private var code: SetupCode { z.code(relay: "push.example", gitea: "git.example") }
    private let sender = SenderKey()
    private func state(account: String? = "mira") -> SenderState { LGTMCoreTests.state(id: sender.id, account: account) }

    @Test func theSenderReadsTheSettings() throws {
        let e = try code.settings(z.sealed(choice(), number: 7))
        #expect(e.choice == choice() && e.number == 7 && e.publicKey == z.publicKey)
    }
    @Test func theAppReadsTheState() throws {
        #expect(try z.state(code.sealed(state(), by: sender)) == state())
    }
    @Test func onlyWithTheKeyFromTheCode() throws {
        let foreign = PushKeys(), e = try z.sealed(choice(), number: 1), s = try code.sealed(state(), by: sender)
        #expect(throws: SlotError.unreadable) { try foreign.code(relay: "push.example", gitea: "git.example").settings(e) }
        #expect(throws: SlotError.unreadable) { try foreign.state(s) }
        #expect(e.range(of: Data("example".utf8)) == nil && s.range(of: Data("mira".utf8)) == nil)
    }
    /// The relay could swap the two.
    @Test func eachDirectionHasItsOwnKey() throws {
        let k = Data(repeating: 3, count: 32), d = try SlotSeal.seal(Data([7]), k, .state)
        #expect(try SlotSeal.open(d, k, .state) == Data([7]))
        #expect(throws: SlotError.unreadable) { try SlotSeal.open(d, k, .settings) }
        #expect(throws: SlotError.unreadable) { try z.state(z.sealed(choice(), number: 1)) }
        #expect(throws: SlotError.unreadable) { try code.settings(code.sealed(state(), by: sender)) }
    }
    @Test func modifiedOrCutOff() throws {
        let e = try z.sealed(choice(), number: 1), s = try code.sealed(state(), by: sender)
        for position in [1, 12, 40, e.count - 1] {
            var a = e, b = s
            a[position] ^= 1; b[position] ^= 1
            #expect(throws: SlotError.unreadable) { try code.settings(a) }
            #expect(throws: SlotError.unreadable) { try z.state(b) }
        }
        for n in [0, 1, 20, 28, 29, 100, e.count - 1] {
            #expect(throws: SlotError.unreadable) { try code.settings(e.prefix(n)) }
            #expect(throws: SlotError.unreadable) { try z.state(s.prefix(n)) }
        }
    }
    @Test func unknownVersion() throws {
        var e = try z.sealed(choice(), number: 1), s = try code.sealed(state(), by: sender)
        e[0] = 2; s[0] = 2
        #expect(throws: SlotError.tooNew) { try code.settings(e) }
        #expect(throws: SlotError.tooNew) { try z.state(s) }
        s[0] = 0
        #expect(throws: SlotError.unreadable) { try z.state(s) }
    }
    /// Whoever has the code can encrypt. Still, they must not be able to change the settings.
    @Test func nothingCountsWithoutTheAppsSignature() throws {
        let c = code, foreign = PushKeys().code(relay: "push.example", gitea: "git.example")
        let wrong = SetupCode(relay: c.relay, gitea: c.gitea, address: c.address, slotKey: c.slotKey, verifyKey: foreign.verifyKey)
        #expect(throws: SlotError.unreadable) { try wrong.settings(z.sealed(choice(), number: 1)) }
    }
    /// Otherwise the length would tell the relay how many repositories someone has.
    @Test func allTheSameLengthAndDifferentEveryTime() throws {
        let many = choice { _, s, _ in for i in 0..<150 { s.set("example/repo-\(i)", .hidden) } }
        let all = try [z.sealed(choice(), number: 1), z.sealed(many, number: 1_000_000), code.sealed(state(), by: sender), code.sealed(state(account: nil), by: sender)]
        // The relay does not accept more.
        #expect(Set(all.map(\.count)) == [16_384])
        #expect(try z.sealed(choice(), number: 1) != z.sealed(choice(), number: 1))
    }
    @Test func tooMuchDoesNotFit() {
        let huge = choice { _, s, _ in for i in 0..<2000 { s.set("example/repo-\(i)", .hidden) } }
        #expect(throws: RelayError.tooLarge) { try z.sealed(huge, number: 1) }
    }
    @Test func theSenderOnlyTakesNewerOnes() throws {
        let e = try code.settings(z.sealed(choice(), number: 5))
        // After a restart it reads the same thing once more.
        #expect(e.isValid(after: 4) && e.isValid(after: 5) && !e.isValid(after: 6))
    }
    /// From the time before there was a number.
    @Test func oldKeysStartAtZero() throws {
        var o = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(z)) as? [String: Any])
        // This is exactly how it is stored in the keychain on devices.
        #expect(Set(o.keys) == ["geheimnis", "empfangsschluessel", "zettelschluessel", "unterschrift", "nummer"])
        o["nummer"] = nil
        let old = try JSONDecoder().decode(PushKeys.self, from: JSONSerialization.data(withJSONObject: o))
        #expect(old.number == 0 && old.secret == z.secret)
    }
}

/// What is in the keychain otherwise.
final class AccessStore: @unchecked Sendable {
    private let lock = NSLock()
    private var present: PushKeys?
    var broken = false
    init(_ p: PushKeys?) { present = p }
    var content: PushKeys? { get { lock.withLock { present } } set { lock.withLock { present = newValue } } }
    var exchange: SenderExchange {
        SenderExchange(relay(), read: { self.content }, write: { new in if self.broken { throw RelayError.outage }; self.content = new })
    }
}

extension NetworkTests { @Suite(.timeLimit(.minutes(1))) struct SettingsTransferTests {
    private static let write = "PUT /v1/slots/settings", read = "GET /v1/slots/settings"
    private let z = PushKeys()
    private var code: SetupCode { z.code(relay: "push.test", gitea: "git.example") }
    private func start() -> (FakeRelay, AccessStore) {
        let n = FakeRelay()
        n.knows(z.secret)
        n.install()
        return (n, AccessStore(z))
    }
    private func arrived(_ n: FakeRelay) throws -> SenderSettings { try code.settings(#require(n.stored(z.secret, "settings"))) }
    private var written: Int { FakeRelay.requests.count { $0.hasPrefix("PUT") } }

    @Test func arrivesAndCanOnlyBeReadWithTheCode() async throws {
        let (n, f) = start()
        try await f.exchange.transfer(choice(), as: z.secret)
        let e = try arrived(n)
        #expect(e.choice == choice() && e.number == 1 && f.content?.number == 1)
        #expect(throws: SlotError.unreadable) {
            try PushKeys().code(relay: "push.test", gitea: "git.example").settings(#require(n.stored(z.secret, "settings")))
        }
        let a = try #require(FakeServer.requests.last)
        #expect(a.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream" && a.value(forHTTPHeaderField: "Authorization") == "Bearer \(z.secret.text)")
        #expect(a.url!.absoluteString == "https://push.test/v1/slots/settings")
    }
    @Test func everyChangeCountsUp() async throws {
        let (n, f) = start(), new = choice { a, _, _ in a.evenIfHidden = [] }
        try await f.exchange.transfer(choice(), as: z.secret)
        try await f.exchange.transfer(new, as: z.secret)
        #expect(try arrived(n).number == 2 && arrived(n).choice == new)
    }
    /// The relay accepts only ten calls per minute, including those of the sender.
    @Test func whatTheAppHasJustWrittenItDoesNotReadAgain() async throws {
        let (n, f) = start(), new = choice { a, _, _ in a.evenIfHidden = [] }
        try await f.exchange.transfer(choice(), as: z.secret)
        n.install()
        try await f.exchange.transfer(new, as: z.secret, latest: choice())
        #expect(FakeRelay.requests == ["PUT slots/settings"])
        #expect(try arrived(n).number == 2 && arrived(n).choice == new)
        // There and right back again.
        try await f.exchange.transfer(new, as: z.secret, latest: new)
        #expect(FakeRelay.requests.count == 1)
    }
    @Test func unchangedIsNotWritten() async throws {
        let (_, f) = start()
        try await f.exchange.transfer(choice(), as: z.secret)
        try await f.exchange.transfer(choice(), as: z.secret)
        #expect(written == 1 && f.content?.number == 1)
    }
    /// It disappears together with the address when notifications are turned off, too.
    @Test func lostSettingsAreWrittenAgain() async throws {
        let (n, f) = start()
        try await f.exchange.transfer(choice(), as: z.secret)
        try await relay().delete(z.secret)
        #expect(n.stored(z.secret, "settings") == nil)
        n.knows(z.secret)
        try await f.exchange.transfer(choice(), as: z.secret)
        #expect(try arrived(n).number == 2 && arrived(n).choice == choice())
    }
    /// After a backup at the relay there is an old one, or someone replayed it on purpose.
    @Test func oldSettingsReplayed() async throws {
        let (n, f) = start(), new = choice { a, _, _ in a.evenIfHidden = [] }
        try await f.exchange.transfer(choice(), as: z.secret)
        let old = try #require(n.stored(z.secret, "settings"))
        try await f.exchange.transfer(new, as: z.secret)
        let latest = try arrived(n).number
        n.leave(old, z.secret, "settings")
        #expect(try !arrived(n).isValid(after: latest))
        // Even if the old settings happen to be the wanted ones again: The sender would not accept the old number.
        for w in [choice(), new] {
            n.leave(old, z.secret, "settings")
            try await f.exchange.transfer(w, as: z.secret)
            #expect(try arrived(n).isValid(after: latest + 1) && arrived(n).choice == w)
        }
    }
    /// The iPhone itself came from a backup.
    @Test func higherNumberAtTheRelayCounts() async throws {
        let (n, f) = start(), new = choice { a, _, _ in a.evenIfHidden = [] }
        n.leave(try z.sealed(choice(), number: 41), z.secret, "settings")
        try await f.exchange.transfer(choice(), as: z.secret)
        #expect(written == 0 && f.content?.number == 41)
        try await f.exchange.transfer(new, as: z.secret)
        #expect(try arrived(n).number == 42)
    }
    @Test func unreadableContentAtTheRelayIsReplaced() async throws {
        let (n, f) = start()
        for d in [Data([1, 2, 3]), try PushKeys().sealed(choice(), number: 900)] {
            n.leave(d, z.secret, "settings")
            try await f.exchange.transfer(choice(), as: z.secret)
            #expect(try arrived(n).choice == choice() && arrived(n).number < 900)
        }
    }
    /// If the settings arrived and only the answer did not, the same number must never mean something else.
    @Test func lostAnswer() async throws {
        let (n, f) = start(), new = choice { a, _, _ in a.evenIfHidden = [] }
        n.swallowed = [Self.write]
        await #expect(throws: RelayError.unreachable) { try await f.exchange.transfer(choice(), as: z.secret) }
        #expect(f.content?.number == 1)
        n.swallowed = []
        try await f.exchange.transfer(new, as: z.secret)
        #expect(try arrived(n).number == 2)
    }
    @Test func nothingIsWrittenWithoutARememberedNumber() async {
        let (_, f) = start()
        f.broken = true
        await #expect(throws: RelayError.outage) { try await f.exchange.transfer(choice(), as: z.secret) }
        #expect(written == 0)
    }
    /// Signed out, or there is a new code by now. Otherwise the old key would come back.
    @Test func theKeychainBelongsToTheNewCode() async {
        for afterwards in [nil, PushKeys()] {
            let (_, f) = start()
            f.content = afterwards
            await #expect(throws: CancellationError.self) { try await f.exchange.transfer(choice(), as: z.secret) }
            #expect(f.content?.secret == afterwards?.secret && written == 0)
        }
    }
    @Test func newCodeDuringTheRequest() async {
        let n = FakeRelay(), f = AccessStore(z), new = PushKeys()
        n.knows(z.secret)
        n.install()
        let advance = FakeServer.answer
        FakeServer.install { r in
            if r.httpMethod == "GET" { f.content = new }
            return advance(r)
        }
        await #expect(throws: CancellationError.self) { try await f.exchange.transfer(choice(), as: z.secret) }
        #expect(f.content?.secret == new.secret && f.content?.number == 0 && written == 0)
    }
    @Test(arguments: [(429, "rate_limited", RelayError.rateLimited(after: 7)), (410, "unknown_address", .unknownAddress), (500, "internal", .outage)])
    func refusals(_ status: Int, _ isWord: String, _ wanted: RelayError) async {
        for what in [Self.read, Self.write] {
            let (n, f) = start()
            n.precheckAnswer = [what: [(status, isWord)]]
            await #expect(throws: wanted) { try await f.exchange.transfer(choice(), as: z.secret) }
        }
    }
} }
