import Foundation
import Testing
@testable import LGTMCore
#if !canImport(CryptoKit)
import LGTMCrypto
#endif

/// Linux has no CryptoKit, so suites that encrypt or hash something need this trait. Without it they end with a message that says so.
struct CryptoTrait: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }
    func provideScope(for test: Test, testCase: Test.Case?, performing run: @Sendable () async throws -> Void) async throws {
        #if !canImport(CryptoKit)
        useCrypto(LinuxCrypto())
        #endif
        try await run()
    }
}
extension Trait where Self == CryptoTrait { static var crypto: Self { Self() } }

private func hex(_ s: String) -> Data {
    let z = Array(s)
    return Data(stride(from: 0, to: z.count, by: 2).map { UInt8(String(z[$0...$0 + 1]), radix: 16)! })
}

/// Values from the standards. CryptoKit and swift-crypto both have to arrive at them.
@Suite(.crypto) struct CryptoTests {
    @Test func checksum() {
        #expect(crypto.sha256(Data("abc".utf8)) == hex("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"))
    }

    /// RFC 5869, test case 3, without salt and info. The first 32 of its 42 bytes.
    @Test func derivedKey() {
        #expect(crypto.derivedKey(from: Data(repeating: 0x0b, count: 22), info: Data()) == hex("8da4e775a563c18f715f802a063c5a31b8a11f5c5ee1879ec3454e5f3c738d2d"))
    }

    /// RFC 8032, 7.1, test 1.
    @Test func signature() throws {
        let key = hex("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60"), publicKey = hex("d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a")
        let known = hex("e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b")
        #expect(try crypto.signingPublicKey(of: key) == publicKey)
        #expect(crypto.isValid(known, for: Data(), publicKey: publicKey))
        #expect(crypto.isValid(try crypto.signature(for: Data(), with: key), for: Data(), publicKey: publicKey))
        #expect(!crypto.isValid(known, for: Data([0]), publicKey: publicKey))
        #expect(!crypto.isValid(known, for: Data(), publicKey: Data()))
    }

    /// RFC 7748, 6.1.
    @Test func receivingKey() throws {
        let key = hex("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a")
        #expect(try crypto.receivingPublicKey(of: key) == hex("8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a"))
        #expect(throws: (any Error).self) { try crypto.receivingPublicKey(of: Data([1])) }
    }

    @Test func thereAndBack() throws {
        let k = Data(repeating: 7, count: 32), content = Data("content".utf8), s = try crypto.seal(content, with: k)
        #expect(s.count == 12 + content.count + 16)
        #expect(try crypto.open(s, with: k) == content)
        #expect(throws: (any Error).self) { try crypto.open(s, with: Data(repeating: 8, count: 32)) }
        #expect(throws: (any Error).self) { try crypto.open(Data(), with: k) }

        let r = crypto.newReceivingKey(), m = try crypto.seal(content, for: crypto.receivingPublicKey(of: r), info: Data("a".utf8))
        #expect(m.count == 32 + content.count + 16)
        #expect(try crypto.open(m, receivingKey: r, info: Data("a".utf8)) == content)
        #expect(throws: (any Error).self) { try crypto.open(m, receivingKey: r, info: Data("b".utf8)) }
        #expect(throws: (any Error).self) { try crypto.open(Data(), receivingKey: r, info: Data("a".utf8)) }
    }
}
