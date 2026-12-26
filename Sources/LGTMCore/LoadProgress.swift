import Foundation

/// What the search already reveals about an open pull request before its checks are there.
public struct PullPreview: Identifiable, Hashable, Sendable {
    public let repo: String
    public let number: Int
    public let shortTitle: String
    public let bump: VersionBump?
    /// Like `Pull.id`.
    public var id: Pull.ID { "\(repo)#\(number)" }
    public var repoName: String { lastPart(repo) }

    init(repo: String, number: Int, title: String, text: String?) {
        self.repo = repo; self.number = number
        shortTitle = withoutPrefix(title)
        bump = VersionBump.parse(text ?? "").first
    }
}

/// What a load reports on the way. In the end only `Overview` counts.
public enum ProgressEvent: Sendable {
    /// Everything that belongs in the list. If it comes again, the load starts over.
    case expected([PullPreview])
    case loaded(Pull)
    /// Nothing more comes from this repository, even if something is missing. In the end `Overview` names that.
    case finished(String)
}

/// The list while it is loading for the first time. Every pull request fills in at its place.
public struct LoadProgress: Sendable {
    /// `nil`: It is not known yet what is open.
    public private(set) var rows: [PullPreview]?
    private var waiting: Set<Pull.ID> = []
    public init() {}

    public var total: Int { rows?.count ?? 0 }
    public var loaded: Int { total - waiting.count }
    public func isLoading(_ id: Pull.ID) -> Bool { waiting.contains(id) }

    public mutating func take(_ m: ProgressEvent) {
        switch m {
        case .expected(let v): rows = v; waiting = Set(v.map(\.id))
        case .loaded(let v): waiting.remove(v.id)
        case .finished(let repo):
            let dropped = Set((rows ?? []).filter { $0.repo == repo && waiting.contains($0.id) }.map(\.id))
            rows?.removeAll { dropped.contains($0.id) }
            waiting.subtract(dropped)
        }
    }
}
