import Foundation
import Testing
@testable import LGTMCore

private let now = Date(timeIntervalSince1970: 1_798_000_000)
private let line = "lgtm-notifier://pair/1/"

/// The sender with its half of the key.
private struct Shown {
    let key = crypto.newReceivingKey()
    var code: PairingCode { PairingCode(publicKey: try! crypto.receivingPublicKey(of: key)) }
}
private func setupCode(_ p: PushKeys = PushKeys()) -> SetupCode { p.code(relay: "push.test", gitea: "git.example") }

@Suite(.crypto) struct PairingCodeTests {
    private let shown = Shown()

    @Test func thereAndBack() throws {
        let t = shown.code.text
        #expect(t.hasPrefix(line) && t.count == line.count + 43)
        #expect(try PairingCode(text: t) == shown.code)
        // Pasted from a narrow terminal.
        #expect(try PairingCode(text: "  \(t.prefix(30))\r\n\(t.dropFirst(30))\n") == shown.code)
        #expect("\(shown.code)" == "***" && !String(reflecting: shown.code).contains(shown.code.publicKey.base64url))
    }
    @Test(arguments: [
        ("", PairingError.unknown), ("https://git.example", .unknown), (line, .unknown), (line + "AAAA", .unknown), (line + String(repeating: "A", count: 44), .unknown),
        (line + String(repeating: "A", count: 42) + "/", .unknown), ("lgtm-notifier://pair/", .unknown), ("lgtm-notifier://pair/x/AAAA", .unknown),
        ("lgtm-notifier://pair/0/AAAA", .unknown), ("lgtm-notifier://pair/1", .unknown),
        ("lgtm-notifier://pair/2/something-else", .tooNew), ("lgtm-notifier://pair/2", .tooNew), ("lgtm-notifier://1/abc", .setupCode),
    ]) func refusals(_ text: String, _ wanted: PairingError) { #expect(throws: wanted) { try PairingCode(text: text) } }
    @Test func theSetupCodeIsNoQRCode() { #expect(throws: PairingError.setupCode) { try PairingCode(text: setupCode().text) } }

    @Test func onlyTheSenderReadsIt() throws {
        let c = setupCode(), sealed = try shown.code.sealed(c)
        #expect(PairingCode.opened(sealed, receivingKey: shown.key) == c)
        #expect(PairingCode.opened(sealed, receivingKey: Shown().key) == nil)
        for at in [0, 31, 32, sealed.count - 1] {
            var changed = sealed
            changed[at] ^= 1
            #expect(PairingCode.opened(changed, receivingKey: shown.key) == nil)
        }
        for n in [0, 32, 48] { #expect(PairingCode.opened(sealed.prefix(n), receivingKey: shown.key) == nil) }
        // Different every time, and small enough for the mailbox.
        #expect(try sealed != shown.code.sealed(c) && sealed.count <= 4096)
        // A notification is sealed the same way, but for another purpose.
        #expect(PairingCode.opened(try crypto.seal(Data(c.text.utf8), for: shown.code.publicKey, info: Data("lgtm/notification/v1".utf8)), receivingKey: shown.key) == nil)
    }
    /// A made-up key everybody knows the secret to. Never seal anything for that one.
    @Test func aKeyThatIsNone() {
        #expect(throws: PairingError.unknown) { try PairingCode(publicKey: Data(count: 32)).sealed(setupCode()) }
    }
    @Test func threeDifferentNames() {
        let c = shown.code
        #expect(Set([c.mark, String(c.mailbox.dropFirst(4)), c.publicKey.base64url]).count == 3)
    }
}

extension NetworkTests { @Suite(.timeLimit(.minutes(1))) struct HandOverTests {
    private let shown = Shown()

    @Test func handedOver() async throws {
        let n = FakeRelay(), c = setupCode(), sealed = try shown.code.sealed(c)
        n.install()
        await #expect(throws: RelayError.unknownPairing) { try await relay().handOver(sealed, to: shown.code) }
        n.open(shown.code)
        try await relay().handOver(sealed, to: shown.code)
        #expect(PairingCode.opened(try #require(n.handedOver(shown.code)), receivingKey: shown.key) == c)
        let r = try #require(FakeServer.requests.last)
        #expect(r.httpMethod == "PUT" && r.url!.absoluteString == "https://push.test/v1/pairing" && r.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream")
        #expect(r.value(forHTTPHeaderField: "Authorization") == "Bearer \(shown.code.mailbox)")
    }
    @Test func theAnswerGetsLost() async throws {
        let n = FakeRelay(), sealed = try shown.code.sealed(setupCode())
        n.install()
        n.open(shown.code)
        n.swallowed = ["PUT /v1/pairing"]
        await #expect(throws: RelayError.unreachable) { try await relay().handOver(sealed, to: shown.code) }
        n.swallowed = []
        try await relay().handOver(sealed, to: shown.code)
    }
    @Test func someoneWasFaster() async throws {
        let n = FakeRelay()
        n.install()
        n.open(shown.code)
        try await relay().handOver(shown.code.sealed(setupCode()), to: shown.code)
        await #expect(throws: RelayError.pairingUsed) { try await relay().handOver(shown.code.sealed(setupCode()), to: shown.code) }
    }
} }

/// From the scan until "connected". The app looks, and the relay holds what the last sender wrote there.
extension NetworkTests { @Suite(.timeLimit(.minutes(1))) @MainActor struct PairedSenderTests {
    private let p = PushKeys(), first = SenderKey(), second = SenderKey(), shown = Shown()
    private let n = FakeRelay(), store: AccessStore
    init() { store = AccessStore(p) }

    private func start() -> SenderMemory {
        n.knows(p.secret)
        n.install()
        return SenderMemory(server: "git.example")
    }
    /// `at`: by the clock of the sender.
    private func write(_ k: SenderKey, _ c: PairingCode? = nil, at: Date = now) throws {
        let s = SenderState(id: k.id, account: "mira", at: at, version: "1.2.0", problem: nil, catalog: .sample, pairing: c?.mark)
        n.leave(try setupCode(p).sealed(s, by: k), p.secret, "state")
    }
    @discardableResult private func look(_ m: inout SenderMemory, at: Date = now) async throws -> Bool {
        m.take(try await store.exchange.report(as: p.secret, scanned: m.scannedMark(at: at)), at: at)
    }

    @Test func theFirstSender() async throws {
        var m = start()
        m.scanned(shown.code, at: now)
        try await look(&m)
        #expect(!m.isPaired(shown.code))
        try write(first, shown.code)
        #expect(try await look(&m) && m.isPaired(shown.code) && m.scannedMark(at: now) == nil)
    }
    /// Its clock does not matter.
    @Test(arguments: [-3600.0, 0, 3600]) func anotherOneTakesOverWithoutAQuestion(_ off: TimeInterval) async throws {
        var m = start()
        try write(first)
        try await look(&m)
        m.scanned(shown.code, at: now)
        // The old one is still running and writes in between.
        try write(first, at: now + 30)
        #expect(try await !look(&m, at: now + 30) && !m.isPaired(shown.code) && m.newcomer == nil)
        try write(second, shown.code, at: now + 60 + off)
        #expect(try await look(&m, at: now + 60) && m.isPaired(shown.code) && m.newcomer == nil)
        #expect(store.content?.sender == second.id)
        // And it still writes. That is a question as always.
        try write(first, at: now + 90)
        try await look(&m, at: now + 90)
        #expect(m.newcomer?.id == first.id && m.isPaired(shown.code))
    }
    @Test func onlyWithTheRightMark() async throws {
        var m = start()
        try write(first)
        try await look(&m)
        m.scanned(shown.code, at: now)
        for c in [nil, Shown().code] {
            try write(second, c)
            #expect(try await !look(&m) && m.newcomer?.id == second.id && !m.isPaired(shown.code))
        }
        #expect(store.content?.sender == first.id)
    }
    @Test func theSameSenderAgain() async throws {
        var m = start()
        try write(first, Shown().code)
        try await look(&m)
        m.scanned(shown.code, at: now)
        try await look(&m)
        #expect(!m.isPaired(shown.code))
        try write(first, shown.code)
        try await look(&m)
        #expect(m.isPaired(shown.code) && m.scannedMark(at: now) == nil)
    }
    /// The mark stays in the state for good, but it counts only once.
    @Test func aReplacedOneHasToAsk() async throws {
        var m = start()
        try write(first)
        try await look(&m)
        m.scanned(shown.code, at: now)
        try write(second, shown.code)
        try await look(&m)
        try write(first)
        try await look(&m)
        let old = try #require(m.newcomer)
        try store.exchange.accept(old, as: p.secret)
        m.take(.accepted(old), at: now)
        try write(second, shown.code)
        #expect(try await !look(&m) && m.newcomer?.id == second.id && m.state?.id == first.id)
    }
    @Test func scannedAfterDecliningIt() async throws {
        var m = start()
        try write(first)
        try await look(&m)
        try write(second)
        try await look(&m)
        m.decline()
        m.scanned(shown.code, at: now)
        try write(second, shown.code)
        #expect(try await look(&m) && m.isPaired(shown.code))
    }
    @Test func afterAnHourItAsks() async throws {
        var m = start()
        try write(first)
        try await look(&m)
        m.scanned(shown.code, at: now)
        #expect(m.scannedMark(at: now + 3600) != nil && m.scannedMark(at: now - 5) != nil)
        try write(second, shown.code)
        #expect(try await !look(&m, at: now + 3601) && m.newcomer?.id == second.id)
    }
    @Test func theNextScanReplacesIt() async throws {
        var m = start()
        try write(first)
        try await look(&m)
        m.scanned(shown.code, at: now)
        m.scanned(Shown().code, at: now)
        try write(second, shown.code)
        #expect(try await !look(&m) && m.newcomer?.id == second.id)
        m.scanned(shown.code, at: now)
        m.forgetScan()
        #expect(m.scannedMark(at: now) == nil)
    }
    @Test func survivesClosingTheApp() throws {
        var m = start()
        m.scanned(shown.code, at: now)
        func again(_ k: PushKeys?) -> SenderMemory { .read(m.encoded(), server: "git.example", k) }
        // Nobody has reported yet.
        #expect(again(p).scannedMark(at: now) == shown.code.mark && again(nil).scannedMark(at: now) == nil)
        var accepted = p
        accepted.sender = first.id
        let s = SenderState(id: first.id, account: nil, at: now, version: "1.1.0", problem: nil, catalog: nil)
        m.take(.accepted(s), at: now)
        // A new setup code has no sender yet.
        #expect(again(accepted).scannedMark(at: now) == shown.code.mark && again(PushKeys()).scannedMark(at: now) == nil)
    }
} }

/// The values come from push-relay and from the notifier. All of them have to agree.
@Suite(.crypto) struct PairingSampleTests {
    private static let folder = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "Samples")
    private func sample(_ name: String) throws -> Data { try Data(contentsOf: Self.folder.appending(path: name)) }
    private let key = Data(repeating: 6, count: 32)

    @Test func theRelayFindsTheSameMailbox() throws {
        struct Sample: Decodable { let public_key, credential: String }
        let s = try JSONDecoder().decode(Sample.self, from: sample("pairing.json"))
        #expect(try PairingCode(text: line + s.public_key).mailbox == s.credential)
    }
    @Test func bothSidesReadEachOther() throws {
        let code = try SetupCode(text: String(decoding: sample("setup-code-v1.txt"), as: UTF8.self))
        #expect(PairingCode.opened(try sample("pairing-v1.bin"), receivingKey: key) == code)
        #expect(PairingCode.opened(try sample("rust/pairing-v1.bin"), receivingKey: key) == code)
        let theirs = try JSONDecoder().decode([String: String].self, from: sample("rust/pairing.json"))
        let c = PairingCode(publicKey: try crypto.receivingPublicKey(of: key))
        #expect(theirs == ["line": c.text, "mark": c.mark, "mailbox": c.mailbox])
    }
    /// Only for a new format, into the folder in `SAMPLES`.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SAMPLES"] != nil)) func write() throws {
        let to = URL(filePath: ProcessInfo.processInfo.environment["SAMPLES"]!), code = try #require(try SetupCode(text: String(decoding: sample("setup-code-v1.txt"), as: UTF8.self)))
        try PairingCode(publicKey: crypto.receivingPublicKey(of: key)).sealed(code).write(to: to.appending(path: "pairing-v1.bin"))
    }
}
