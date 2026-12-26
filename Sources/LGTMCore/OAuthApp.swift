import Foundation

/// The application under which LGTM signs in to Gitea. The two built-in ones exist in every Gitea from 28.0 on, with the same ids everywhere, which are no secret.
public enum OAuthApp: Hashable, Sendable {
    case own(String), giteaApp, gitCredentialOAuth

    /// Gitea only knows client IDs in lower case.
    init(clientID: String) {
        let id = clientID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self = [Self.giteaApp, .gitCredentialOAuth].first { $0.clientID == id } ?? .own(id)
    }
    /// All those that Gitea brings along (28.0 to 29-dev), including Git Credential Manager, tea and gitea-vscode. They are listed among the operator's
    /// own in the admin area, and `precheck` would find nothing wrong with them.
    static let builtIn: Set<String> = [
        giteaApp.clientID, gitCredentialOAuth.clientID, "e90ee53c-94e2-48ac-9358-a874fb9e0662", "d57cb8c4-630c-4168-8324-ec79935e18d4",
        "75a9ec3e-42b5-40cb-9144-9ea96ecd56a6",
    ]
    var clientID: String {
        switch self {
        case .own(let id): id
        case .giteaApp: "b757811a-05c8-4c76-8d74-a5ee3d2073f2"
        case .gitCredentialOAuth: "a4792ccc-144e-407e-86c9-5e7d8d9c3269"
        }
    }
    /// What Gitea calls them on its page. `nil`: The operator chose the name.
    public var name: String? {
        switch self {
        case .own: nil
        case .giteaApp: ForeignText.SignIn.giteaApp
        case .gitCredentialOAuth: ForeignText.SignIn.gitCredentialOAuth
        }
    }
    /// Redirect to a port on this device that the app itself opens for the time being. This is how it is written in the entry, any port matches.
    static let loopback = "http://127.0.0.1"
    /// The sign-in window returns with this URL scheme. Coming over the port, the app itself redirects there.
    public var scheme: String { self == .giteaApp ? "com.gitea.app" : SignIn.scheme }
    var redirect: String { "\(scheme)://oauth/callback" }
}

/// How someone wants to sign in. If the server names entries of its own, those always apply.
public enum SignInMethod: Hashable, Sendable {
    /// The server was set up for LGTM when the app checked.
    case configured
    /// Through the entries that Gitea brings along.
    case automatic
    /// Client IDs that were typed in. Only older sign-ins have none for merging.
    case own(reading: String, merging: String?)
}

/// Shows Gitea's page and returns what it comes back with. In the app this is the sign-in window.
public protocol ConsentPage: Sendable {
    /// `begin` turns the port into the page, which contains it. The port is `nil` if the redirect does not go over one.
    func show(_ a: OAuthApp, overPort: Bool, _ begin: @Sendable (UInt16?) -> SignIn.Attempt) async throws -> (SignIn.Attempt, URL)
}

/// What the app answers on the port.
public struct PortAnswer: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let data: Data
    /// This was the redirect that the window is waiting for.
    public let arrived: Bool

    fileprivate init(_ status: String, _ head: [(String, String)], arrived: Bool) {
        let lines = ["HTTP/1.1 " + status] + (head + [("Cache-Control", "no-store"), ("Content-Length", "0"), ("Connection", "close")]).map { "\($0): \($1)" }
        data = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        self.arrived = arrived
    }
    public var description: String { "PortAnswer" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

extension SignIn.Attempt {
    /// Meanwhile the port is open to every app on the device. Only the redirect with the right `state` gets through, everything else is answered with
    /// 404. `nil`: The request has not arrived completely yet.
    public func answer(to request: Data) -> PortAnswer? {
        let refused = PortAnswer("404 Not Found", [], arrived: false)
        guard request.count <= 16 << 10 else { return refused }
        guard let end = request.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: request[..<end.lowerBound], as: UTF8.self)
        let line = (head.components(separatedBy: "\r\n").first ?? "").components(separatedBy: " ")
        guard line.count == 3, line[0] == "GET", line[1].hasPrefix("/?"), let u = URLComponents(string: line[1]), let query = u.percentEncodedQuery,
              u.single("state") == state, u.single("code") != nil || u.single("error") != nil else { return refused }
        return PortAnswer("302 Found", [("Location", "\(SignIn.scheme)://oauth/callback?\(query)")], arrived: true)
    }
}

extension URLComponents {
    /// The value if it is there exactly once. In a form "+" means a space.
    func single(_ name: String) -> String? {
        let w = (percentEncodedQueryItems ?? []).filter { $0.name == name }
        return w.count == 1 ? w[0].value?.replacingOccurrences(of: "+", with: " ").removingPercentEncoding : nil
    }
}
