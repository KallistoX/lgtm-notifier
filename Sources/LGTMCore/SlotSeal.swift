import Foundation

/// The first byte. It goes up when the method or the format changes.
private let formatVersion: UInt8 = 1
/// The relay does not accept more. Everything has exactly this length, otherwise it would reveal how many repositories someone has.
private let slotLength = 16_384
/// Version, nonce and tag.
private let envelope = 1 + 12 + 16
private let signatureLength = 64

enum SlotSeal {
    /// A separate one for each direction, otherwise the relay could swap the two.
    private static func key(_ k: Data, _ slot: Slot) -> Data {
        crypto.derivedKey(from: k, info: Data("lgtm/slot/\(slot.rawValue)/v1".utf8))
    }
    static func seal(_ content: Data, _ k: Data, _ slot: Slot) throws -> Data {
        try Data([formatVersion]) + crypto.seal(content, with: key(k, slot))
    }
    static func open(_ d: Data, _ k: Data, _ slot: Slot) throws -> Data {
        if let f = d.first, f > formatVersion { throw SlotError.tooNew }
        guard d.first == formatVersion, let content = try? crypto.open(Data(d.dropFirst()), with: key(k, slot))
        else { throw SlotError.unreadable }
        return content
    }

    /// The signature comes first. Someone who only has the setup code can encrypt, but not sign.
    static func signed(_ content: Data, with key: Data, _ slot: Slot) throws -> Data {
        try crypto.signature(for: context(slot) + content, with: key) + content
    }
    /// `publicKey` may come from the content itself. Then the signature only proves that it belongs to it.
    static func verified<T: Decodable>(_ inner: Data, _ slot: Slot, publicKey: (T) -> Data) throws -> (T, content: Data) {
        let content = Data(inner.dropFirst(signatureLength)), t: T = try decoded(content)
        guard crypto.isValid(Data(inner.prefix(signatureLength)), for: context(slot) + content, publicKey: publicKey(t)) else { throw SlotError.unreadable }
        return (t, content)
    }
    private static func context(_ slot: Slot) -> Data { Data("lgtm/slot/\(slot.rawValue)/v1\0".utf8) }
}

/// Senders are told apart by the public half. Each one makes its key once and keeps it.
package struct SenderKey: Codable, Sendable, Redacted {
    private let key: Data
    package init() { key = crypto.newSigningKey() }
    package var id: Data { (try? crypto.signingPublicKey(of: key)) ?? Data() }
    fileprivate func signed(_ content: Data) throws -> Data { try SlotSeal.signed(content, with: key, .state) }
}

/// Padded with spaces, which JSON does not mind.
private func padded(_ t: some Encodable, to n: Int) throws -> Data {
    let e = JSONEncoder()
    e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let d = try e.encode(t)
    guard d.count <= n else { throw RelayError.tooLarge }
    return d + Data(repeating: UInt8(ascii: " "), count: n - d.count)
}
private func decoded<T: Decodable>(_ d: Data) throws -> T {
    guard let t = try? JSONDecoder().decode(T.self, from: d) else { throw SlotError.unreadable }
    return t
}

private func settings(_ d: Data, _ k: Data, verifyKey: Data) throws -> SenderSettings {
    var (e, content): (SenderSettings, Data) = try SlotSeal.verified(SlotSeal.open(d, k, .settings), .settings) { _ in verifyKey }
    e.misunderstood = try !losesNothing(content, JSONEncoder().encode(e))
    return e
}

// MARK: - The app's side

extension PushKeys {
    /// Signed: Even whoever has the setup code can only read the settings with it.
    func sealed(_ w: SenderChoice, number: Int) throws -> Data {
        try sealed(padded(SenderSettings(number: number, publicKey: publicKey, choice: w, acceptedSender: sender), to: slotLength - envelope - signatureLength))
    }
    func sealed(_ content: Data) throws -> Data {
        try SlotSeal.seal(SlotSeal.signed(content, with: signingKey, .settings), slotKey, .settings)
    }
    func own(_ d: Data) throws -> SenderSettings { try settings(d, slotKey, verifyKey: verifyKey) }
    func state(_ d: Data) throws -> SenderState { try SlotSeal.verified(SlotSeal.open(d, slotKey, .state), .state) { $0.id }.0 }
}

// MARK: - The sender's side

extension SetupCode {
    package func settings(_ d: Data) throws -> SenderSettings { try LGTMCore.settings(d, slotKey, verifyKey: verifyKey) }
    package func sealed(_ v: SenderState, by key: SenderKey) throws -> Data {
        try SlotSeal.seal(key.signed(padded(v, to: slotLength - envelope - signatureLength)), slotKey, .state)
    }
}

// MARK: - Exchange

/// The app stores its settings at the relay and reads what the sender has left there.
public struct SenderExchange: Sendable {
    private let relay: Relay
    private let read: @Sendable () throws -> PushKeys?
    private let write: @Sendable (PushKeys) throws -> Void

    public init(_ v: Relay, read: @escaping @Sendable () throws -> PushKeys?, write: @escaping @Sendable (PushKeys) throws -> Void) {
        relay = v; self.read = read; self.write = write
    }

    /// After this `w` is stored at the relay, with a number that the sender accepts. If it is already there, one request is enough. `latest`: The app has
    /// only just stored this there. Then it does not have to look. `used`: The sender already knows this number and accepts nothing below it. Returns the
    /// number under which it is stored there.
    @discardableResult
    @MainActor public func transfer(_ w: SenderChoice, as g: PushSecret, latest: SenderChoice? = nil, used: Int? = nil) async throws -> Int {
        let p = try keys(g)
        if w == latest { return p.number }
        // Something unreadable was not written by the app.
        let stored = latest == nil ? try await relay.stored(.settings, g).flatMap { try? p.own($0) } : nil
        try Task.checkCancellation()
        // Read again: There may have been a new setup code during the request, and nobody may overwrite its keys here.
        var new = try keys(g)
        let minimum = max(new.number, used ?? 0)
        let alreadyThere = stored.map { $0.number >= minimum && $0.choice == w && $0.publicKey == new.publicKey && $0.acceptedSender == new.sender } ?? false
        let highest = min(max(minimum, stored?.number ?? 0), SenderSettings.highestNumber)
        new.number = alreadyThere ? highest : highest + 1
        // Before sending: A number must never be used twice, even if the answer gets lost.
        if new.number != p.number { try write(new) }
        if alreadyThere { return new.number }
        let d = try new.sealed(w, number: new.number)
        // Finishes even after a cancellation. Otherwise it might only arrive after the next one.
        try await Task { try await relay.put(d, g) }.value
        return new.number
    }

    /// The first sender that reports is accepted on its own, and so is the one whose QR code was just scanned, see `SenderMemory.scannedMark`. After that,
    /// the settings have to be stored again so that it learns about it.
    @MainActor public func report(as g: PushSecret, scanned mark: String? = nil) async throws -> SenderReport {
        let p = try keys(g)
        let d = try await relay.stored(.state, g)
        // Read again: There can be a new setup code by now.
        var now = try keys(g)
        guard let s = try d.map(p.state) else { return .none }
        if now.sender == nil || now.sender != s.id && mark != nil && s.pairing == mark {
            now.sender = s.id
            try write(now)
        }
        return now.sender == s.id ? .accepted(s) : .newcomer(s)
    }

    /// Someone decided that this sender takes over.
    @MainActor public func accept(_ s: SenderState, as g: PushSecret) throws {
        var p = try keys(g)
        p.sender = s.id
        try write(p)
    }

    private func keys(_ g: PushSecret) throws -> PushKeys {
        guard let p = try read(), p.secret == g else { throw CancellationError() }
        return p
    }
}
