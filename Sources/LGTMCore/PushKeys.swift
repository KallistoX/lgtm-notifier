import Foundation

private let purpose = Data("lgtm/notification/v1".utf8)
/// The first byte. It goes up when the method or the format changes.
private let formatVersion: UInt8 = 1

extension PushMessage {
    /// Version, key for this one message, sealed content.
    public func sealed(for publicKey: Data) throws -> Data {
        try Data([formatVersion]) + crypto.seal(plaintext(), for: publicKey, info: purpose)
    }
}

/// What the app needs for one Gitea so that this device receives notifications. Stays on the device and in the app.
public struct PushKeys: Codable, Sendable {
    public let secret: PushSecret
    private let receivingKey: Data
    let slotKey: Data
    /// Signs the settings for the sender.
    let signingKey: Data
    /// The number of the settings stored last. It is kept here and not next to it, so that it never gets lost on its own.
    var number = 0
    /// Public key of the sender that is in charge. `nil`: None has reported yet.
    var sender: Data?

    /// It is already stored under these names in the keychain of devices. With other names it could no longer be read there.
    private enum CodingKeys: String, CodingKey {
        case secret = "geheimnis", receivingKey = "empfangsschluessel", slotKey = "zettelschluessel", signingKey = "unterschrift"
        case number = "nummer", sender = "versender"
    }

    public init() {
        secret = PushSecret()
        receivingKey = crypto.newReceivingKey()
        slotKey = .random(32)
        signingKey = crypto.newSigningKey()
    }

    public init(from d: any Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        secret = try c.decode(PushSecret.self, forKey: .secret)
        receivingKey = try c.decode(Data.self, forKey: .receivingKey)
        slotKey = try c.decode(Data.self, forKey: .slotKey)
        signingKey = try c.decode(Data.self, forKey: .signingKey)
        // Those from before this number do not have one yet.
        number = try c.decodeIfPresent(Int.self, forKey: .number) ?? 0
        sender = try c.decodeIfPresent(Data.self, forKey: .sender)
    }

    var verifyKey: Data { (try? crypto.signingPublicKey(of: signingKey)) ?? Data() }
    /// What is encrypted with this can only be read by this device.
    public var publicKey: Data { (try? crypto.receivingPublicKey(of: receivingKey)) ?? Data() }

    /// For the app's extension.
    public func receiver(_ v: NotificationDetail) -> Receiver { Receiver(key: receivingKey, address: secret.address.text, choice: v.rawValue) }

    /// `gitea`: the address the way one would type it.
    public func code(relay: String, gitea: String) -> SetupCode {
        SetupCode(relay: relay, gitea: gitea, address: secret.address, slotKey: slotKey, verifyKey: verifyKey)
    }
}

/// The extension gets no more than this: reading what is for this device, and how much of it may be shown.
public struct Receiver: Codable, Sendable {
    fileprivate let key: Data
    fileprivate let address: String
    fileprivate let choice: String?
    /// Stored under these names on devices. With other names nobody could read it there any more.
    private enum CodingKeys: String, CodingKey { case key = "schluessel", address = "an", choice = "wahl" }
    public var detail: NotificationDetail { NotificationDetail(stored: choice) }

    public func with(_ v: NotificationDetail) -> Receiver { Receiver(key: key, address: address, choice: v.rawValue) }

    /// `nil`: not for us, too old, modified or newer than this app.
    public func open(_ userInfo: [AnyHashable: Any], at now: Date = .now) -> PushMessage? {
        guard case .message(let d) = RelayPart(userInfo), d.first == formatVersion, d.count > 49, let a = DeliveryAddress(text: address),
              let k = try? crypto.open(Data(d.dropFirst()), receivingKey: key, info: purpose), let n = try? PushMessage(plaintext: k), n.isValid(for: a, at: now)
        else { return nil }
        return n
    }
}

extension PushKeys: Redacted {}
extension Receiver: Redacted {}
