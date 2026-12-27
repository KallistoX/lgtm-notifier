import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import LGTMCore

let device = DeviceToken(Data((0..<32).map { UInt8($0) }))
private let others = DeviceToken(Data(repeating: 9, count: 32))

/// The relay as described by `docs/api.md` in push-relay. What it would hand to Apple ends up in `delivered`.
final class FakeRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var devices: [String: String] = [:]
    private var open: [String: String] = [:]
    /// Per credential. Empty: open, but nobody has used it yet.
    private var mailboxes: [String: Data] = [:]
    /// Per path: These answers come first, after that it works normally. A code below zero is a network error.
    var precheckAnswer: [String: [(Int, String)]] = [:]
    /// The request takes effect, but the answer gets lost.
    var swallowed: Set<String> = []
    var signedOut = false
    /// Per credential of the app, then "settings" or "state". They disappear along with the address.
    private var slots: [String: [String: Data]] = [:]
    var delivered: @Sendable (String) -> Void = { _ in }
    let code = "Y29kZQ"

    func install() { FakeServer.install { self.answer($0) } }

    private func answer(_ r: URLRequest) -> (Int, [String: String], Data) {
        lock.withLock {
            let what = "\(r.httpMethod!) \(r.url!.path())", who = r.value(forHTTPHeaderField: "Authorization") ?? ""
            if var v = precheckAnswer[what], !v.isEmpty {
                let (code, isWord) = v.removeFirst()
                precheckAnswer[what] = v
                return (code, code == 429 ? ["Retry-After": "7"] : [:], Data(#"{"error":"\#(isWord)"}"#.utf8))
            }
            let k = (try? JSONSerialization.jsonObject(with: bodyData(r))) as? [String: Any] ?? [:]
            func error(_ c: Int, _ w: String) -> (Int, [String: String], Data) { (c, [:], Data(#"{"error":"\#(w)"}"#.utf8)) }
            switch what {
            case "GET /v1/registration":
                guard let g = devices[who] else { return error(410, "unknown_address") }
                let d = signedOut ? "" : #""device_digest":"\#(testValue(g))","#
                return (200, [:], Data(#"{"status":"\#(signedOut ? "unregistered" : "active")",\#(d)"today":3,"limit":200}"#.utf8))
            case "POST /v1/registration":
                open[who] = k["device"] as? String
                delivered(code)
                return (202, [:], Data(#"{"expires_in":300}"#.utf8))
            case "POST /v1/registration/confirm":
                guard let g = open[who], k["code"] as? String == code else { return error(409, "wrong_code") }
                slots = slots.filter { $0.key == who }; devices = [who: g]; open[who] = nil; signedOut = false
                return swallowed.contains(what) ? (URLError.Code.networkConnectionLost.rawValue, [:], Data()) : (204, [:], Data())
            case "DELETE /v1/registration": devices[who] = nil; slots[who] = nil; return (204, [:], Data())
            case "POST /v1/notification": return (201, [:], Data("{}".utf8))
            case "GET /v1/slots/settings", "GET /v1/slots/state":
                guard devices[who] != nil else { return error(410, "unknown_address") }
                return slots[who]?[r.url!.lastPathComponent].map { (200, [:], $0) } ?? (204, [:], Data())
            case "PUT /v1/slots/settings":
                guard who.hasPrefix("Bearer prs_") else { return error(400, "bad_credentials") }
                let d = bodyData(r)
                if d.isEmpty { return error(400, "bad_request") }
                if d.count > 16_384 { return error(413, "too_large") }
                guard devices[who] != nil else { return error(410, "unknown_address") }
                slots[who, default: [:]]["settings"] = d
                return swallowed.contains(what) ? (URLError.Code.networkConnectionLost.rawValue, [:], Data()) : (204, [:], Data())
            case "PUT /v1/pairing":
                guard who.hasPrefix("Bearer prm_") else { return error(400, "bad_credentials") }
                let d = bodyData(r)
                if d.isEmpty { return error(400, "bad_request") }
                if d.count > 4096 { return error(413, "too_large") }
                guard let there = mailboxes[who] else { return error(410, "unknown_pairing") }
                guard there.isEmpty || there == d else { return error(409, "pairing_used") }
                mailboxes[who] = d
                return swallowed.contains(what) ? (URLError.Code.networkConnectionLost.rawValue, [:], Data()) : (204, [:], Data())
            default: return error(400, "bad_request")
            }
        }
    }
    /// Registered without a handshake.
    func knows(_ g: PushSecret) { lock.withLock { devices["Bearer \(g.text)"] = device.hex } }
    func stored(_ g: PushSecret, _ name: String) -> Data? { lock.withLock { slots["Bearer \(g.text)"]?[name] } }
    /// What the sender does before it shows the QR code, and what it finds later.
    func open(_ c: PairingCode) { lock.withLock { mailboxes["Bearer \(c.mailbox)"] = Data() } }
    func handedOver(_ c: PairingCode) -> Data? { lock.withLock { mailboxes["Bearer \(c.mailbox)"] } }
    /// This is how the sender writes, and how someone replays an old one.
    func leave(_ d: Data?, _ g: PushSecret, _ name: String) { lock.withLock { slots["Bearer \(g.text)", default: [:]][name] = d } }
    private func testValue(_ hex: String) -> String {
        let z = Array(hex)
        return sha256(Data(stride(from: 0, to: z.count, by: 2).map { UInt8(String(z[$0...$0 + 1]), radix: 16)! })).base64url
    }
    /// "POST registration", without "/v1/".
    static var requests: [String] { FakeServer.requests.map { "\($0.httpMethod!) \($0.url!.path().dropFirst(4))" } }
}

func relay() -> Relay { Relay(host: "push.test", configuration: fakeNetwork)! }

@Suite(.crypto) struct PushSecretTests {
    /// push-relay checks the same values on its side.
    private struct Script: Decodable { let secret, address: String }
    private func script() throws -> Script {
        let folder = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try JSONDecoder().decode(Script.self, from: Data(contentsOf: folder.appending(path: "testdata/credential.json")))
    }

    @Test func addressMatchesTheRelay() throws {
        let v = try script(), g = try #require(PushSecret(text: v.secret))
        #expect(g.address.text == v.address)
        #expect(g.text == v.secret)
        #expect(DeliveryAddress(text: v.address) == g.address)
    }
    @Test func everySecretIsNew() {
        let a = PushSecret(), b = PushSecret()
        #expect(a != b && a.address != b.address && a.text.count == 47 && a.text.hasPrefix("prs_"))
    }
    @Test(arguments: ["", "prs_", "pra_AAAA", "prs_AAAA", "prs_" + String(repeating: "=", count: 43)]) func unusableSecret(_ s: String) {
        #expect(PushSecret(text: s) == nil)
    }
    @Test func staysOutOfLogs() throws {
        struct Wrapper { let g: PushSecret, a: DeliveryAddress }
        let g = PushSecret(), h = Wrapper(g: g, a: g.address)
        var out = "\(g) \(g.address) \(h) \(String(reflecting: h))"
        dump(h, to: &out)
        #expect(!out.contains(g.text.dropFirst(4)) && !out.contains(g.address.text.dropFirst(4)))
        #expect(!out.contains("\(g.bytes[0]), \(g.bytes[1])"))
    }
    @Test func base64url() {
        #expect(Data([0xfb, 0xff]).base64url == "-_8" && Data(base64url: "-_8") == Data([0xfb, 0xff]))
        #expect(Data(base64url: "+/8") == nil && Data(base64url: "-_8=") == nil)
    }
}

@Suite(.crypto) struct RelayPartTests {
    @Test func recognizesHandshakeAndMessage() {
        #expect(RelayPart(["relay": ["v": 1, "type": "handshake", "code": "abc"]]) == .code("abc"))
        #expect(RelayPart(["aps": [:], "relay": ["v": 1, "type": "notification", "payload": "-_8"]]) == .message(Data([0xfb, 0xff])))
    }
    @Test func nothingElse() {
        let wrong: [[AnyHashable: Any]] = [
            [:], ["relay": "x"], ["relay": ["v": 2, "type": "handshake", "code": "abc"]], ["relay": ["v": 1, "type": "handshake"]],
            ["relay": ["v": 1, "type": "other", "code": "abc"]], ["relay": ["v": 1, "type": "notification", "payload": "%"]],
        ]
        for f in wrong { #expect(RelayPart(f) == nil) }
    }
}

extension NetworkTests { @Suite struct RelayTests {
    @Test func secretsAreOnlyInTheHeader() async throws {
        let n = FakeRelay(), g = PushSecret()
        n.install()
        try await relay().register(g, app: "app.test", environment: .sandbox, device: device)
        try await relay().send(Data([1, 2, 3]), to: g.address, lifetime: 300)
        let a = FakeServer.requests
        #expect(a.map { $0.value(forHTTPHeaderField: "Authorization") } == ["Bearer \(g.text)", "Bearer \(g.address.text)"])
        #expect(a.allSatisfy { $0.url!.scheme == "https" && $0.url!.host() == "push.test" && $0.url!.query() == nil })
        #expect(a.allSatisfy { !String(decoding: bodyData($0), as: UTF8.self).contains(g.text) && !$0.url!.absoluteString.contains("pr") })
        // It rejects unknown fields, so exactly these.
        #expect(try JSONSerialization.jsonObject(with: bodyData(a[0])) as? [String: String] == ["app": "app.test", "environment": "sandbox", "device": device.hex])
        let k = try #require(try JSONSerialization.jsonObject(with: bodyData(a[1])) as? [String: Any])
        #expect(Set(k.keys) == ["payload", "ttl"] && k["payload"] as? String == "AQID" && k["ttl"] as? Int == 300)
    }

    @Test(arguments: [
        (409, "device_unregistered", RelayError.deviceUnregistered), (409, "address_blocked", .addressBlocked), (409, "device_blocked", .deviceBlocked),
        (409, "wrong_code", .wrongCode), (409, "unknown_app", .unknownApp), (410, "unknown_address", .unknownAddress), (413, "too_large", .tooLarge),
        (410, "unknown_pairing", .unknownPairing), (409, "pairing_used", .pairingUsed),
        (429, "rate_limited", .rateLimited(after: nil)), (500, "internal", .outage), (503, "apns_unavailable", .appleUnreachable),
        (400, "bad_request", .unreadable), (400, "bad_credentials", .unreadable),
        // There is something in front of the relay that sends its own pages.
        (502, "", .outage), (403, "", .unreadable), (409, "new", .unreadable), (200, "", .unreadable),
        (URLError.Code.timedOut.rawValue, "", .unreachable),
    ]) func refusals(_ code: Int, _ isWord: String, _ wanted: RelayError) async {
        FakeServer.install { _ in (code, [:], Data(isWord.isEmpty ? "<html>".utf8 : #"{"error":"\#(isWord)"}"#.utf8)) }
        await #expect(throws: wanted) { try await relay().send(Data([1]), to: PushSecret().address, lifetime: 60) }
    }

    @Test(arguments: ["", "http://push.test", "push.test/path", "a@push.test"]) func onlyOneMachine(_ s: String) { #expect(Relay(host: s) == nil) }
} }

extension NetworkTests { @Suite(.timeLimit(.minutes(1))) struct HandshakeTests {
    private let g = PushSecret()
    private func handshake(_ patience: Duration = .milliseconds(300)) -> Handshake {
        Handshake(relay(), app: "app.test", environment: .sandbox, patience: patience, interval: .milliseconds(5))
    }
    /// Delivers the codes the way the open app gets them.
    private func start(_ n: FakeRelay, _ h: Handshake, deliver: Bool = true) {
        if deliver { n.delivered = { c in Task { await h.arrived(c) } } }
        n.install()
    }

    @Test func newDevice() async throws {
        let n = FakeRelay(), h = handshake()
        start(n, h)
        try await h.sync(g, device: device)
        #expect(FakeRelay.requests == ["GET registration", "POST registration", "POST registration/confirm"])
    }
    @Test func knownDeviceNeedsNoHandshake() async throws {
        let n = FakeRelay(), h = handshake()
        start(n, h)
        try await h.sync(g, device: device)
        n.install()
        try await h.sync(g, device: device)
        #expect(FakeRelay.requests == ["GET registration"])
    }
    @Test func newTokenOrUnregisteredMeansANewHandshake() async throws {
        let n = FakeRelay(), h = handshake()
        start(n, h)
        try await h.sync(g, device: device)
        n.install()
        try await h.sync(g, device: others)
        #expect(FakeRelay.requests.count == 3)
        n.signedOut = true
        n.install()
        try await h.sync(g, device: others)
        #expect(FakeRelay.requests.count == 3)
    }
    /// According to `docs/api.md` the app should not carry on by itself after a block.
    @Test(arguments: [(RelayError.unreachable, true), (.outage, true), (.appleUnreachable, true), (.noCode, true),
                      (.deviceBlocked, false), (.addressBlocked, false), (.unknownApp, false), (.rateLimited(after: 5), false), (.unreadable, false), (.unknownPairing, false), (.pairingUsed, false)])
    func whenTheAppTriesAgainOnItsOwn(_ f: RelayError, _ wanted: Bool) { #expect(f.mayResolveItself == wanted) }

    @Test func withoutACodeOneMoreAttemptThenItEnds() async {
        let n = FakeRelay(), h = handshake(.milliseconds(40))
        start(n, h, deliver: false)
        await #expect(throws: RelayError.noCode) { try await h.sync(g, device: device) }
        #expect(FakeRelay.requests == ["GET registration", "POST registration", "POST registration"])
    }
    @Test func codeArrivesOnlyAtTheSecondAttempt() async throws {
        let n = FakeRelay(), h = handshake(.milliseconds(60)), times = Counter()
        n.delivered = { c in if times.advance() == 2 { Task { await h.arrived(c) } } }
        n.install()
        try await h.sync(g, device: device)
        #expect(FakeRelay.requests.last == "POST registration/confirm")
    }
    /// It can belong to a foreign handshake.
    @Test func wrongCodeDoesNotStopIt() async throws {
        let n = FakeRelay(), h = handshake()
        n.delivered = { c in Task { await h.arrived("Zm9yZWlnbg"); await h.arrived(c) } }
        n.install()
        try await h.sync(g, device: device)
        #expect(FakeRelay.requests.filter { $0.hasSuffix("confirm") }.count == 2)
    }
    @Test func theSameWrongCodeCountsOnlyOnce() async {
        let n = FakeRelay(), h = handshake(.milliseconds(60))
        n.delivered = { _ in Task { for _ in 1...4 { await h.arrived("Zm9yZWlnbg") } } }
        n.install()
        await #expect(throws: RelayError.noCode) { try await h.sync(g, device: device) }
        #expect(FakeRelay.requests.filter { $0.hasSuffix("confirm") }.count == 1)
    }
    @Test func lostConfirmationStillCounts() async throws {
        let n = FakeRelay(), h = handshake()
        n.swallowed = ["POST /v1/registration/confirm"]
        start(n, h)
        try await h.sync(g, device: device)
        #expect(FakeRelay.requests == ["GET registration", "POST registration", "POST registration/confirm", "GET registration"])
    }
    @Test func confirmationNeverArrivedAndIsRepeated() async throws {
        let n = FakeRelay(), h = handshake()
        n.precheckAnswer = ["POST /v1/registration/confirm": [(URLError.Code.networkConnectionLost.rawValue, "")]]
        start(n, h)
        try await h.sync(g, device: device)
        #expect(FakeRelay.requests.filter { $0.hasSuffix("confirm") }.count == 2)
    }
    @Test(arguments: [("GET /v1/registration", 409, "device_blocked", RelayError.deviceBlocked), ("GET /v1/registration", 409, "address_blocked", .addressBlocked),
                      ("POST /v1/registration", 409, "unknown_app", .unknownApp), ("POST /v1/registration", 429, "rate_limited", .rateLimited(after: 7))])
    func refusalEndsItAtOnce(_ what: String, _ code: Int, _ isWord: String, _ wanted: RelayError) async {
        let n = FakeRelay(), h = handshake()
        n.precheckAnswer = [what: [(code, isWord)]]
        start(n, h)
        await #expect(throws: wanted) { try await h.sync(g, device: device) }
        #expect(!FakeRelay.requests.contains("POST registration/confirm"))
    }
    /// Otherwise something left over from the last time would count as wrong right away.
    @Test func oldCodesDoNotCount() async throws {
        let n = FakeRelay(), h = handshake()
        await h.arrived("b2xk")
        start(n, h)
        try await h.sync(g, device: device)
        #expect(FakeRelay.requests.filter { $0.hasSuffix("confirm") }.count == 1)
    }
} }

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func advance() -> Int { lock.withLock { n += 1; return n } }
}

/// What is in the keychain otherwise.
private final class SecretList: @unchecked Sendable {
    private let lock = NSLock()
    private var present: [PushSecret] = []
    /// This is what the keychain reports, for example, while the iPhone is locked.
    var broken = false
    var content: [PushSecret] { lock.withLock { present } }
    var known: KnownSecrets {
        KnownSecrets(relay(), read: { try self.verify(); return self.content }, write: { new in try self.verify(); self.lock.withLock { self.present = new } })
    }
    private func verify() throws { if broken { throw RelayError.outage } }
}

extension NetworkTests { @Suite(.timeLimit(.minutes(1))) struct KnownSecretsTests {
    private let a = PushSecret(), b = PushSecret()
    private static let delete = "DELETE /v1/registration"
    /// Which secrets it was told to delete.
    private var deleted: [String] { FakeServer.requests.filter { $0.httpMethod == "DELETE" }.map { $0.value(forHTTPHeaderField: "Authorization")! } }

    @Test func turningOffDeletesAtTheRelay() async throws {
        let n = FakeRelay(), z = SecretList(), h = Handshake(relay(), app: "app.test", environment: .sandbox, patience: .milliseconds(300), interval: .milliseconds(5))
        n.delivered = { c in Task { await h.arrived(c) } }
        n.install()
        try await z.known.remember(a)
        try await h.sync(a, device: device)
        await z.known.cleanUp()
        #expect(deleted == ["Bearer \(a.text)"] && z.content.isEmpty)
        await #expect(throws: RelayError.unknownAddress) { try await relay().status(a) }
        // Turning it on again: the same secret, so the same address and the same setup code.
        try await z.known.remember(a)
        try await h.sync(a, device: device)
        #expect(try await relay().status(a).status == "active")
    }
    @Test func withoutANetworkItStaysUntilItWorks() async throws {
        let n = FakeRelay(), z = SecretList()
        n.precheckAnswer = [Self.delete: [(URLError.Code.notConnectedToInternet.rawValue, ""), (500, "internal")]]
        n.install()
        try await z.known.remember(a)
        await z.known.cleanUp()
        #expect(z.content == [a])
        await z.known.cleanUp()
        #expect(z.content == [a])
        await z.known.cleanUp()
        #expect(z.content.isEmpty && deleted.count == 3)
    }
    @Test func whatIsInUseStays() async throws {
        let n = FakeRelay(), z = SecretList()
        n.install()
        try await z.known.remember(a)
        try await z.known.remember(b)
        await z.known.cleanUp(except: b)
        #expect(deleted == ["Bearer \(a.text)"] && z.content == [b])
    }
    @Test func oneFailureDoesNotStopTheOthers() async throws {
        let n = FakeRelay(), z = SecretList()
        n.precheckAnswer = [Self.delete: [(500, "internal")]]
        n.install()
        try await z.known.remember(a)
        try await z.known.remember(b)
        await z.known.cleanUp()
        #expect(z.content == [a] && deleted.count == 2)
    }
    @Test func rememberedTwiceIsDeletedOnce() async throws {
        let n = FakeRelay(), z = SecretList()
        n.install()
        try await z.known.remember(a)
        try await z.known.remember(a)
        #expect(z.content == [a])
        await z.known.cleanUp()
        await z.known.cleanUp()
        #expect(deleted.count == 1)
    }
    /// Otherwise the app would no longer know what it has to delete there.
    @Test func noRegistrationWithoutAKeychain() async {
        let z = SecretList()
        z.broken = true
        await #expect(throws: RelayError.outage) { try await z.known.remember(a) }
        #expect(z.content.isEmpty)
    }
    @Test func newCodeLearnsWhetherItWorked() async throws {
        let n = FakeRelay(), z = SecretList()
        n.precheckAnswer = [Self.delete: [(503, "")]]
        n.install()
        try await z.known.remember(a)
        await #expect(throws: RelayError.outage) { try await z.known.delete(a) }
        #expect(z.content == [a])
        try await z.known.delete(a)
        #expect(z.content.isEmpty)
    }
    /// If someone quickly turns it on again, the new registration waits for the deletion. Canceled halfway, it might only arrive after the registration.
    @Test func cancelingLetsTheRunningRequestFinish() async throws {
        let n = FakeRelay(), z = SecretList()
        n.install()
        try await z.known.remember(a)
        try await z.known.remember(b)
        let t = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await z.known.cleanUp()
        }
        await t.value
        #expect(deleted.isEmpty && z.content == [a, b])
        let l = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await z.known.delete(a)
        }
        try await l.value
        #expect(deleted == ["Bearer \(a.text)"] && z.content == [b])
    }
} }
