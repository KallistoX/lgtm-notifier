import Foundation

/// What a sender offers. The app draws the switches from this, so a new reason does not need a new app.
public struct Catalog: Codable, Hashable, Sendable {
    public struct Entry: Codable, Identifiable, Hashable, Sendable {
        public let key: String
        /// What the sender calls it. The app has its own names for the reasons it knows.
        public let name: String
        /// On as long as nobody chooses otherwise.
        let onByDefault: Bool
        public var id: String { key }
        /// `nil`: This app is older than the reason.
        public var reason: Reason? { Reason(rawValue: key) }

        package init(key: String, name: String, onByDefault: Bool) { self.key = key; self.name = name; self.onByDefault = onByDefault }
        public init(from d: any Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            key = try c.decode(String.self, forKey: .key)
            name = c.readable(.name) ?? key; onByDefault = c.readable(.onByDefault) ?? false
        }
    }
    public let reasons: [Entry]
    /// All labels that exist in this Gitea.
    package let labels: [String]

    package init(reasons: [Entry], labels: [String]) { self.reasons = reasons; self.labels = labels }
    public init(from d: any Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        reasons = c.readable(.reasons); labels = c.readable(.labels)
    }

    /// Chosen labels that no longer exist, too: Otherwise they would keep filtering invisibly.
    public func selectable(_ f: LabelFilter) -> [String] { f.labels.union(labels).sorted() }

    /// To look at until there is a sender. The labels are those that Gitea suggests for a new repository.
    public static let sample = Catalog(reasons: Reason.allCases.map {
        Entry(key: $0.rawValue, name: $0.rawValue, onByDefault: $0 == .ready)
    }, labels: ["Kind/Bug", "Kind/Documentation", "Kind/Enhancement", "Kind/Feature", "Kind/Security", "Priority/High", "Priority/Low"])
}

public struct LabelFilter: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable { case all, only, except }
    public var kind: Kind
    public var labels: Set<String>
    /// Treats "has no label at all" like one more label.
    public var unlabeled: Bool
    public init(kind: Kind = .all, labels: Set<String> = [], unlabeled: Bool = false) {
        self.kind = kind; self.labels = labels; self.unlabeled = unlabeled
    }
    public init(from d: any Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        // An unknown kind makes the whole filter void. Its labels would mean something else.
        kind = try c.decode(Kind.self, forKey: .kind)
        labels = Set(c.readable(.labels)); unlabeled = c.readable(.unlabeled) ?? false
    }

    public var nothingChosen: Bool { labels.isEmpty && !unlabeled }

    func allows(_ given: [String]) -> Bool {
        let applies = given.isEmpty ? unlabeled : !labels.isDisjoint(with: given)
        return switch kind { case .all: true; case .only: applies; case .except: !applies }
    }
}

/// The settings for one reason.
public struct ReasonChoice: Codable, Hashable, Sendable {
    public static let delays = [0, 5, 15, 30, 60]
    public var isOn: Bool
    public var labels: LabelFilter
    /// In minutes.
    public var delay: Int
    public init(isOn: Bool, labels: LabelFilter = LabelFilter(), delay: Int = 0) {
        self.isOn = isOn; self.labels = labels; self.delay = delay
    }
    public init(from d: any Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        isOn = try c.decode(Bool.self, forKey: .isOn)
        labels = c.readable(.labels) ?? LabelFilter(); delay = c.readable(.delay) ?? 0
    }
}

/// What someone has set on this device. Where it is empty, the default applies.
public struct NotificationChoice: Hashable, Sendable {
    /// The main switch. Off at first, because iOS only asks for permission when it is turned on.
    public var isOn = false
    private(set) var choices: [String: ReasonChoice] = [:]
    public var detail = NotificationDetail.neutral
    /// Hidden repositories are silent unless they are listed here.
    public var evenIfHidden: Set<String> = []
    public init() {}

    public subscript(key: String, catalog: Catalog) -> ReasonChoice {
        get { choices[key] ?? ReasonChoice(isOn: catalog.reasons.first { $0.key == key }?.onByDefault ?? false) }
        set { choices[key] = newValue }
    }

    private struct Stored: Codable {
        let server: String, choices: [String: ReasonChoice], evenIfHidden: Set<String>
        init(server: String, choices: [String: ReasonChoice], evenIfHidden: Set<String>) { self.server = server; self.choices = choices; self.evenIfHidden = evenIfHidden }
        init(from d: any Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            server = try c.decode(String.self, forKey: .server)
            choices = c.readable(.choices); evenIfHidden = Set(c.readable(.evenIfHidden))
        }
    }
    /// For storing. The main switch and the level of detail are kept elsewhere.
    public func stored(server: String) -> Data? { try? JSONEncoder().encode(Stored(server: server, choices: choices, evenIfHidden: evenIfHidden)) }
    /// If something is missing, unreadable or from another server, the default applies. The names of repositories and labels only exist there.
    public mutating func restore(_ data: Data?, server: String) {
        let g = data.flatMap { try? JSONDecoder().decode(Stored.self, from: OlderNames.choice($0)) }.flatMap { $0.server == server ? $0 : nil }
        choices = g?.choices ?? [:]; evenIfHidden = g?.evenIfHidden ?? []
    }

    public func notifies(_ key: String, repo: String, labels: [String], _ catalog: Catalog, _ levels: RepoLevels) -> Bool {
        let e = self[key, catalog]
        return isOn && e.isOn && e.labels.allows(labels) && (!levels.isHidden(repo) || evenIfHidden.contains(repo))
    }
}
