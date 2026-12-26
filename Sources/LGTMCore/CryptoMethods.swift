import Foundation

/// The few cryptographic methods this package needs. On Apple systems CryptoKit provides them. Linux has none, and the app should not depend on a
/// package it never uses. So whoever runs on Linux brings them along: `LGTMCrypto` does that with swift-crypto.
public protocol CryptoMethods: Sendable {
    func sha256(_ data: Data) -> Data
    /// HKDF with SHA-256 and without a salt, 32 bytes long.
    func derivedKey(from key: Data, info: Data) -> Data
    /// ChaCha20-Poly1305. The result holds nonce, content and tag.
    func seal(_ content: Data, with key: Data) throws -> Data
    func open(_ sealed: Data, with key: Data) throws -> Data

    func newSigningKey() -> Data
    /// Throws if this is no key.
    func signingPublicKey(of key: Data) throws -> Data
    /// Ed25519, 64 bytes long.
    func signature(for content: Data, with key: Data) throws -> Data
    func isValid(_ signature: Data, for content: Data, publicKey: Data) -> Bool

    func newReceivingKey() -> Data
    func receivingPublicKey(of key: Data) throws -> Data
    /// HPKE as described in RFC 9180, with Curve25519, SHA-256 and ChaCha20-Poly1305. The result starts with the 32 bytes of the key for this one message.
    func seal(_ content: Data, for publicKey: Data, info: Data) throws -> Data
    func open(_ sealed: Data, receivingKey: Data, info: Data) throws -> Data
}

#if canImport(CryptoKit)
import CryptoKit

let crypto: any CryptoMethods = AppleCrypto()

/// `LinuxCrypto` in `LGTMCrypto` does the same with swift-crypto. The samples in the tests keep the two alike.
struct AppleCrypto: CryptoMethods {
    private static let suite = HPKE.Ciphersuite.Curve25519_SHA256_ChachaPoly

    func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }
    func derivedKey(from key: Data, info: Data) -> Data {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: key), info: info, outputByteCount: 32).withUnsafeBytes { Data($0) }
    }
    func seal(_ content: Data, with key: Data) throws -> Data { try ChaChaPoly.seal(content, using: SymmetricKey(data: key)).combined }
    func open(_ sealed: Data, with key: Data) throws -> Data { try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: sealed), using: SymmetricKey(data: key)) }

    func newSigningKey() -> Data { Curve25519.Signing.PrivateKey().rawRepresentation }
    func signingPublicKey(of key: Data) throws -> Data { try Curve25519.Signing.PrivateKey(rawRepresentation: key).publicKey.rawRepresentation }
    func signature(for content: Data, with key: Data) throws -> Data { try Curve25519.Signing.PrivateKey(rawRepresentation: key).signature(for: content) }
    func isValid(_ signature: Data, for content: Data, publicKey: Data) -> Bool {
        (try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey))?.isValidSignature(signature, for: content) ?? false
    }

    func newReceivingKey() -> Data { Curve25519.KeyAgreement.PrivateKey().rawRepresentation }
    func receivingPublicKey(of key: Data) throws -> Data { try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: key).publicKey.rawRepresentation }
    func seal(_ content: Data, for publicKey: Data, info: Data) throws -> Data {
        var s = try HPKE.Sender(recipientKey: Curve25519.KeyAgreement.PublicKey(rawRepresentation: publicKey), ciphersuite: Self.suite, info: info)
        let sealed = try s.seal(content)
        return s.encapsulatedKey + sealed
    }
    func open(_ sealed: Data, receivingKey: Data, info: Data) throws -> Data {
        let k = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: receivingKey)
        var r = try HPKE.Recipient(privateKey: k, ciphersuite: Self.suite, info: info, encapsulatedKey: Data(sealed.prefix(32)))
        return try r.open(Data(sealed.dropFirst(32)))
    }
}
#else
private final class Installed: @unchecked Sendable {
    private let lock = NSLock()
    private var methods: (any CryptoMethods)?
    var current: (any CryptoMethods)? {
        get { lock.withLock { methods } }
        set { lock.withLock { methods = newValue } }
    }
}
private let installed = Installed()

var crypto: any CryptoMethods {
    guard let c = installed.current else { fatalError("useCrypto(_:) missing") }
    return c
}

/// Once at the start, before anything else from this package.
public func useCrypto(_ methods: any CryptoMethods) { installed.current = methods }
#endif

func sha256(_ data: Data) -> Data { crypto.sha256(data) }
