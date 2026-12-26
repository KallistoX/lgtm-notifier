import Foundation

/// Swift on Linux takes the first list of certificate authorities it finds, and there is no setting for it. In the image, the first place is a link into the
/// state folder. As long as nothing is there, the second place with the usual authorities counts.
struct Certificates {
    static let fileName = "ca-certificates.crt"
    var usual = URL(filePath: "/etc/pki/tls/certs/ca-bundle.crt")

    func prepare(own path: String?, state: URL) throws(Problem) {
        let target = state.appending(path: Self.fileName)
        guard let path else {
            // From an earlier start with CA_FILE.
            try? FileManager.default.removeItem(at: target)
            return
        }
        guard let own = FileManager.default.contents(atPath: path) else { throw .badCertificates("the file is missing or cannot be read") }
        let text = String(decoding: own, as: UTF8.self)
        guard text.contains("-----BEGIN CERTIFICATE-----") else { throw .badCertificates("it holds no certificate in PEM format") }
        // Someone took the wrong file. A key has no place in the state folder.
        guard !text.contains("PRIVATE KEY") else { throw .badCertificates("it holds a private key. Use the certificate of the authority only") }
        let all = (FileManager.default.contents(atPath: usual.path) ?? Data()) + Data("\n".utf8) + own
        do { try all.write(to: target, options: .atomic) } catch { throw .stateFolder }
    }
}
