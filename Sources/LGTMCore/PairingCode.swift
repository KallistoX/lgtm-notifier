import Foundation

public enum PairingError: CoreError {
    /// A newer sender than this app.
    case tooNew
    /// The line that the app itself gives out.
    case setupCode
    /// Something else entirely.
    case unknown
    public var kind: ErrorKind { .pairing(self) }
}

/// What a sender shows as a QR code: a public key, made for this one time. With it the app hands over its setup code through the relay, which can neither
/// read it nor put another one in its place.
public struct PairingCode: Hashable, Sendable {
    let publicKey: Data
    private static let start = "lgtm-notifier://", prefix = start + "pair/"
    private static let version = 1
    private static let purpose = Data("lgtm/pairing/v1".utf8)

    /// Scanned or pasted. A narrow terminal may have broken the line.
    public init(text: String) throws(PairingError) {
        let t = text.filter { !$0.isWhitespace }
        guard t.hasPrefix(Self.prefix) else { throw t.hasPrefix(Self.start) ? .setupCode : .unknown }
        let parts = t.dropFirst(Self.prefix.count).split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard let v = Int(parts[0]), v >= Self.version else { throw .unknown }
        if v > Self.version { throw .tooNew }
        guard parts.count == 2, let k = Data(base64url: String(parts[1])), k.count == 32 else { throw .unknown }
        publicKey = k
    }
    init(publicKey: Data) { self.publicKey = publicKey }

    var text: String { "\(Self.prefix)\(Self.version)/\(publicKey.base64url)" }
    /// Name and credential of the mailbox at the relay in one. It does not give the key away.
    var mailbox: String { "prm_" + derived("push-relay/v1/pairing") }
    /// The sender puts it into its state once it has the setup code. Not the name of the mailbox, because that one is a credential.
    public var mark: String { derived("lgtm/pairing-mark/v1") }
    private func derived(_ purpose: String) -> String { sha256(Data((purpose + "\0").utf8) + publicKey).base64url }

    /// Different every time. To send it again, keep it: the relay takes only the same bytes a second time.
    public func sealed(_ c: SetupCode) throws(PairingError) -> Data {
        guard let d = try? crypto.seal(Data(c.text.utf8), for: publicKey, info: Self.purpose) else { throw .unknown }
        return d
    }
    /// The sender's side.
    static func opened(_ sealed: Data, receivingKey: Data) -> SetupCode? {
        guard sealed.count > 48, let d = try? crypto.open(sealed, receivingKey: receivingKey, info: purpose) else { return nil }
        return SetupCode(text: String(decoding: d, as: UTF8.self))
    }
}

extension PairingCode: Redacted {}
