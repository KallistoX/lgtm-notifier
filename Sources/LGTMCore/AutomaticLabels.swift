import Foundation

/// Labels by which someone recognizes pull requests that a bot or service merges. None is chosen by default: Only whoever uses a label knows what it
/// means. This only changes where a pull request is listed, it does not make the app merge anything.
public struct AutomaticLabels: Codable, Equatable, Sendable {
    /// Names of labels only mean something on their server.
    private let server: String
    public var labels: Set<String>
    public init(server: String, labels: Set<String> = []) { self.server = server; self.labels = labels }

    /// If something is missing, unreadable or from another server, nothing is chosen.
    public static func read(_ data: Data?, server: String) -> Self {
        guard let data, let s = try? JSONDecoder().decode(Self.self, from: data), s.server == server else { return Self(server: server) }
        return s
    }

    /// Labels of open pull requests and all chosen ones. `including` stays, so that nothing disappears under the finger.
    public func selectable(_ v: [Pull], including: Set<String> = []) -> [String] {
        labels.union(including).union(v.flatMap { ($0.pr.labels ?? []).map(\.name) })
            .sorted { ($0.lowercased(), $0) < ($1.lowercased(), $1) }
    }
}
