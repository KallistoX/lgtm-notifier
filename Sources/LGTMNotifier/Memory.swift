import Foundation
import LGTMCore
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#else
import Darwin
#endif

/// What has to survive a restart. New fields need a default in `init(from:)`, so that a file from an older version can still be read.
struct Memory: Codable, Sendable {
    var state = NotificationState()
    /// Whose pull requests `state` is about.
    var account: Int?
    /// The notification about a token that does not work was sent. Only one, until it works again.
    var accessReported = false
    /// The health check goes by this. `nil`: someone has to do something.
    var healthyUntil: Date?
    var app: AppMemory?

    init() {}
    init(from d: any Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        state = (try? c.decode(NotificationState.self, forKey: .state)) ?? NotificationState()
        account = try? c.decode(Int.self, forKey: .account)
        accessReported = (try? c.decode(Bool.self, forKey: .accessReported)) ?? false
        healthyUntil = try? c.decode(Date.self, forKey: .healthyUntil)
        app = try? c.decode(AppMemory.self, forKey: .app)
    }
}

/// Only for the way through LGTM. Belongs to one setup code.
struct AppMemory: Codable, Sendable {
    let code: String
    /// The app recognizes this notifier by it. Whoever loses it has to be accepted again in the app.
    let key: SenderKey
    /// The highest number of the settings so far. Someone could replay older ones.
    var number = 0
    /// "Notifications ready" was sent.
    var welcomed = false
    /// The app was told that this notifier would like to take over.
    var announced = false

    init(code: String) { self.code = code; key = SenderKey() }
    init(from d: any Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        code = try c.decode(String.self, forKey: .code); key = try c.decode(SenderKey.self, forKey: .key)
        number = (try? c.decode(Int.self, forKey: .number)) ?? 0
        welcomed = (try? c.decode(Bool.self, forKey: .welcomed)) ?? false
        announced = (try? c.decode(Bool.self, forKey: .announced)) ?? false
    }
}

/// The one place that reads and writes the file.
actor Keeper {
    static let fileName = "state.json"
    private let file: URL
    private(set) var memory: Memory
    private var written: Data?

    init(folder: URL) {
        file = folder.appending(path: Self.fileName)
        memory = Self.read(folder) ?? Memory()
    }
    /// `nil`: missing or unreadable. Then everything that is there now counts as known, and nobody gets a flood.
    static func read(_ folder: URL) -> Memory? {
        FileManager.default.contents(atPath: folder.appending(path: fileName).path).flatMap { try? JSONDecoder().decode(Memory.self, from: $0) }
    }

    /// Throws if it cannot be written. In memory the change stays anyway.
    @discardableResult
    func change<T: Sendable>(_ f: @Sendable (inout Memory) -> T) throws(Problem) -> T {
        let result = f(&memory)
        try save()
        return result
    }

    /// Only if something is different from last time.
    private func save() throws(Problem) {
        // First next to it and then renamed: A crash in between leaves the old one.
        let new = file.path + ".new"
        let e = JSONEncoder()
        e.outputFormatting = .sortedKeys
        guard let d = try? e.encode(memory) else { throw .stateFolder }
        if d == written { return }
        guard FileManager.default.createFile(atPath: new, contents: d, attributes: [.posixPermissions: 0o600]),
              rename(new, file.path) == 0 else { throw .stateFolder }
        written = d
    }
}
