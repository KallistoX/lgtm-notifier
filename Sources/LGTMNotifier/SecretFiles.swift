import Foundation
import LGTMCore

/// Read again before every look. So a new token works without a restart.
struct SecretFiles: Sendable {
    static let token = "gitea-token", code = "setup-code"
    let folder: URL

    /// In that order: Without the code there is nobody who could be told about the token.
    func setupCode() throws(Problem) -> SetupCode {
        guard let c = SetupCode(text: try read(Self.code)) else { throw .badSetupCode }
        return c
    }
    func giteaToken() throws(Problem) -> String {
        let t = try read(Self.token)
        guard t.wholeMatch(of: /[\x21-\x7E]+/) != nil else { throw .badToken }
        return t
    }

    private func read(_ name: String) throws(Problem) -> String {
        let path = folder.appending(path: name).path
        guard FileManager.default.fileExists(atPath: path) else {
            // If the folder is locked, nobody can tell whether the file exists.
            throw FileManager.default.isReadableFile(atPath: folder.path) || !FileManager.default.fileExists(atPath: folder.path) ? .missingFile(name) : .unreadableFile(name)
        }
        guard let d = FileManager.default.contents(atPath: path) else { throw .unreadableFile(name) }
        let text = String(decoding: d, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw .emptyFile(name) }
        return text
    }
}
