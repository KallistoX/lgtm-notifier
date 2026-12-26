import Foundation

/// Everything a sender has to know about this device, in one line. No access to Gitea. Whoever has it can send notifications to this device.
public struct SetupCode: Hashable, Sendable {
    package let relay: String
    /// Only this says which Gitea is meant. If the address came through the relay later, someone could redirect the read access.
    package let gitea: String
    package let address: DeliveryAddress
    /// For the settings that are stored at the relay.
    let slotKey: Data
    /// Tells the sender that the settings really come from the app.
    let verifyKey: Data

    private struct Raw: Codable { let relay, gitea, address, slotKey, verifyKey: String }
    private static let prefix = "lgtm-notifier://1/"

    /// Also works as a link.
    public var text: String {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let r = Raw(relay: relay, gitea: gitea, address: address.text, slotKey: slotKey.base64url, verifyKey: verifyKey.base64url)
        return Self.prefix + (try! e.encode(r)).base64url
    }
}

extension SetupCode {
    /// Tells whether it is still the same code, without revealing it.
    package var fingerprint: String { sha256(Data(text.utf8)).base64url }
    /// Notifications with the same value replace each other. Relay and Apple see it, so it must not say what it is about. Two notifiers with the same code
    /// arrive at the same one.
    package func collapseID(_ subject: String) -> String { crypto.derivedKey(from: slotKey, info: Data("lgtm/collapse/v1/\(subject)".utf8)).base64url }

    package init?(text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.hasPrefix(Self.prefix), let d = Data(base64url: String(t.dropFirst(Self.prefix.count))),
              let r = try? JSONDecoder().decode(Raw.self, from: d), let a = DeliveryAddress(text: r.address),
              let z = Data(base64url: r.slotKey), let p = Data(base64url: r.verifyKey), z.count == 32, p.count == 32
        else { return nil }
        self.init(relay: r.relay, gitea: r.gitea, address: a, slotKey: z, verifyKey: p)
    }
}

extension SetupCode: Redacted {}
