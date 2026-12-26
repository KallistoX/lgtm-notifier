// On Apple systems LGTMCore uses CryptoKit, and this target is empty.
#if !canImport(CryptoKit)
import Crypto
import Foundation
import LGTMCore

/// The same as `AppleCrypto` in `LGTMCore`, with swift-crypto. The samples in the tests keep the two alike.
public struct LinuxCrypto: CryptoMethods {
    public init() {}
    private static let suite = HPKE.Ciphersuite.Curve25519_SHA256_ChachaPoly

    public func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }
    public func derivedKey(from key: Data, info: Data) -> Data {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: key), info: info, outputByteCount: 32).withUnsafeBytes { Data($0) }
    }
    public func seal(_ content: Data, with key: Data) throws -> Data { try ChaChaPoly.seal(content, using: SymmetricKey(data: key)).combined }
    public func open(_ sealed: Data, with key: Data) throws -> Data { try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: sealed), using: SymmetricKey(data: key)) }

    public func newSigningKey() -> Data { Curve25519.Signing.PrivateKey().rawRepresentation }
    public func signingPublicKey(of key: Data) throws -> Data { try Curve25519.Signing.PrivateKey(rawRepresentation: key).publicKey.rawRepresentation }
    public func signature(for content: Data, with key: Data) throws -> Data { try Curve25519.Signing.PrivateKey(rawRepresentation: key).signature(for: content) }
    public func isValid(_ signature: Data, for content: Data, publicKey: Data) -> Bool {
        (try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey))?.isValidSignature(signature, for: content) ?? false
    }

    public func newReceivingKey() -> Data { Curve25519.KeyAgreement.PrivateKey().rawRepresentation }
    public func receivingPublicKey(of key: Data) throws -> Data { try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: key).publicKey.rawRepresentation }
    public func seal(_ content: Data, for publicKey: Data, info: Data) throws -> Data {
        var s = try HPKE.Sender(recipientKey: Curve25519.KeyAgreement.PublicKey(rawRepresentation: publicKey), ciphersuite: Self.suite, info: info)
        let sealed = try s.seal(content)
        return s.encapsulatedKey + sealed
    }
    public func open(_ sealed: Data, receivingKey: Data, info: Data) throws -> Data {
        let k = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: receivingKey)
        var r = try HPKE.Recipient(privateKey: k, ciphersuite: Self.suite, info: info, encapsulatedKey: Data(sealed.prefix(32)))
        return try r.open(Data(sealed.dropFirst(32)))
    }
}
#endif
