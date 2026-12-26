import Foundation

/// Proves to the relay that this is the app. Everything else is derived from it, see `docs/api.md` in push-relay. Only the app has it, not even its extension does.
public struct PushSecret: Equatable, Sendable, Codable {
    let bytes: Data
    public init() { bytes = .random(32) }
    init?(text: String) {
        guard let d = Data(prefix: "prs_", text) else { return nil }
        bytes = d
    }
    public init(from d: any Decoder) throws {
        bytes = try d.singleValueContainer().decode(Data.self)
        guard bytes.count == 32 else { throw RelayError.unreadable }
    }
    public func encode(to e: any Encoder) throws {
        var c = e.singleValueContainer()
        try c.encode(bytes)
    }
    var text: String { "prs_" + bytes.base64url }
    /// If the relay loses its data, the same secret leads to the same address again.
    public var address: DeliveryAddress { DeliveryAddress(bytes: sha256(Data("push-relay/v1/address\0".utf8) + bytes)) }
}

/// Whoever knows it can send something to this device.
public struct DeliveryAddress: Hashable, Sendable {
    let bytes: Data
    init(bytes: Data) { self.bytes = bytes }
    public init?(text: String) {
        guard let d = Data(prefix: "pra_", text) else { return nil }
        bytes = d
    }
    public var text: String { "pra_" + bytes.base64url }
}

extension PushSecret: Redacted {}
extension DeliveryAddress: Redacted {}

extension Data {
    static func random(_ n: Int) -> Data {
        var g = SystemRandomNumberGenerator()
        return Data((0..<n).map { _ in UInt8.random(in: .min ... .max, using: &g) })
    }
    /// Without "=", as usual in addresses.
    var base64url: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    init?(base64url s: String) {
        guard !s.contains(where: { "+/=".contains($0) }) else { return nil }
        let standard = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        self.init(base64Encoded: standard + String(repeating: "=", count: (4 - standard.count % 4) % 4))
    }
    /// 32 bytes after a fixed prefix.
    fileprivate init?(prefix: String, _ s: String) {
        guard s.hasPrefix(prefix), let d = Data(base64url: String(s.dropFirst(prefix.count))), d.count == 32 else { return nil }
        self = d
    }
}
