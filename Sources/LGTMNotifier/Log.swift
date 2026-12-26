import Foundation

/// One line per event, for `docker logs`. Never holds a token, the setup code, an address at the relay, a title or a repository.
package struct Log: Sendable {
    private let write: @Sendable (String) -> Void
    package init(_ write: @escaping @Sendable (String) -> Void) { self.write = write }
    /// Directly to the output, without a buffer. Otherwise a line would only appear once many have piled up.
    package static let output = Log { FileHandle.standardOutput.write(Data("\(Date.now.ISO8601Format()) \($0)\n".utf8)) }
    package func callAsFunction(_ text: String) { write(text) }
}
