import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A Gitea, always over https.
public struct Server: Hashable, Codable, Sendable {
    public let base: URL
    /// Stored under these names on devices. With other names nobody could read it there any more.
    private enum CodingKeys: String, CodingKey { case base = "basis" }
    init(base: URL) { self.base = base }
    /// Short for the user interface, and usable as input again.
    public var display: String { base.host().map { h in base.port.map { "\(h):\($0)" } ?? h } ?? base.absoluteString }

    /// Takes "git.example.com" or "https://git.example.com/". Anything that gives more than host and port is a mistake.
    public init?(input: String) {
        let raw = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let u = URLComponents(string: raw.contains("://") ? raw : "https://" + raw),
              u.scheme?.lowercased() == "https", let host = u.host?.lowercased(), !host.isEmpty,
              u.user == nil, u.password == nil, u.query == nil, u.fragment == nil, ["", "/"].contains(u.path)
        else { return nil }
        var clean = URLComponents()
        clean.scheme = "https"; clean.host = host; clean.port = u.port
        guard let url = clean.url else { return nil }
        base = url
    }

    /// What the operator has provided for LGTM. `nil`: nothing. A file with errors is something else, otherwise a typo would silently put someone else's
    /// name on Gitea's page.
    public func setup(configuration: URLSessionConfiguration = .ephemeral) async throws -> ServerSetup? {
        let (h, data) = try await HTTPClient(configuration).fetch(URLRequest(url: base.appending(path: ".well-known/lgtm.json")))
        if h.statusCode >= 500 { throw FetchError.http(h.statusCode) }
        guard h.statusCode == 200, let first = data.first(where: { !" \t\r\n".utf8.contains($0) }), "{[".utf8.contains(first) else { return nil }
        guard let e = try? giteaDecoder().decode(ServerSetup.self, from: data), !e.clientId.isEmpty else { throw SignInError.fileBroken }
        return e
    }
}

/// `/.well-known/lgtm.json`. Client IDs are no secret.
public struct ServerSetup: Decodable, Hashable, Sendable {
    /// Application "LGTM", read-only.
    public let clientId: String
    /// Application for merging.
    public let mergeClientId: String?
}
