import Foundation

// App and sender cannot reach each other directly. So both of them store something at the relay for each address, encrypted, and the relay cannot read it.

/// Which of the two. The name is part of the address at the relay and goes into the key.
enum Slot: String, Sendable {
    /// Written by the app.
    case settings
    /// Written by the sender.
    case state
}

public enum SlotError: CoreError {
    /// Wrong key, cut off, modified or without a valid signature.
    case unreadable
    /// In a format that is newer than this app.
    case tooNew
    public var kind: ErrorKind { .slot(self) }
}

/// What the sender has to know about the choice on this device. Where nothing is chosen, its default applies. Which Gitea is meant is deliberately not in
/// here, see `SetupCode.gitea`.
public struct SenderChoice: Codable, Hashable, Sendable {
    let reasons: [String: ReasonChoice]
    let repoLevels: [String: RepoLevel]
    let evenIfHidden: Set<String>
    /// Labels for "All clear, merges automatically".
    let automaticLabels: Set<String>

    public init(_ a: NotificationChoice, _ s: RepoLevels, _ l: AutomaticLabels) {
        reasons = a.choices; evenIfHidden = a.evenIfHidden; automaticLabels = l.labels
        repoLevels = s.chosenLevels
    }
    public init(from d: any Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        reasons = c.readable(.reasons); repoLevels = c.readable(.repoLevels)
        evenIfHidden = Set(c.readable(.evenIfHidden)); automaticLabels = Set(c.readable(.automaticLabels))
    }
}

package struct SenderSettings: Codable, Equatable, Sendable {
    /// Counts up for each delivery address.
    package let number: Int
    /// The sender encrypts the notifications with this.
    package let publicKey: Data
    package let choice: SenderChoice
    /// Public key of the sender in charge. `nil`: any.
    let acceptedSender: Data?
    /// Only on the sender's side: The app wrote something that this version does not know.
    package var misunderstood = false

    private enum CodingKeys: String, CodingKey {
        case number, publicKey, choice
        case acceptedSender = "sender"
    }

    /// Far more than anyone needs, and still room to count on.
    static let highestNumber = 1 << 53

    /// Another sender must not send anything until someone accepts it in the app.
    package func accepts(_ sender: Data) -> Bool { acceptedSender == nil || acceptedSender == sender }

    /// `latest`: the highest number that the sender already knows. Someone has replayed a smaller one.
    package func isValid(after latest: Int) -> Bool { number >= latest }
}

/// Why the sender is not sending anything right now.
public enum SenderTrouble: String, CaseIterable, Sendable {
    case giteaUnreachable = "gitea", tokenInvalid = "token", missingScopes = "missing-scopes", tooManyScopes = "too-many-scopes"
    case publicOnly = "public-only", giteaTooOld = "gitea-too-old"
    case settingsUnreadable = "settings"
    /// The relay takes no more notifications today.
    case limitReached = "limit"
    /// The sender is newer than this app.
    case unknown
}

public struct SenderState: Codable, Equatable, Sendable {
    /// Its public key. Tells two senders with the same setup code apart.
    let id: Data
    /// The name of the account in Gitea. `nil`: The sender has not got through to it yet.
    public let account: String?
    /// When it last ran, in seconds since 1970.
    let at: Int
    let version: String
    let problem: String?
    public let catalog: Catalog?
    /// Number of the settings it works with. `nil`: It has none yet.
    let usedSettings: Int?
    /// It does not know everything that was chosen in the app.
    let misunderstood: Bool
    /// `PairingCode.mark` of the QR code it got its setup code with. `nil`: It was set up with the file, or is older.
    let pairing: String?

    private enum CodingKeys: String, CodingKey {
        case id, account, at, version, problem, catalog, pairing
        case usedSettings = "settings", misunderstood
    }

    public init(from d: any Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = try c.decode(Data.self, forKey: .id)
        guard id.count == 32 else { throw SlotError.unreadable }
        at = try c.decode(Int.self, forKey: .at)
        account = c.readable(.account); version = c.readable(.version) ?? ""; problem = c.readable(.problem); catalog = c.readable(.catalog)
        usedSettings = c.readable(.usedSettings).flatMap { (0...SenderSettings.highestNumber).contains($0) ? $0 : nil }
        misunderstood = c.readable(.misunderstood) ?? false
        pairing = c.readable(.pairing)
    }

    package init(id: Data, account: String?, at: Date, version: String, problem: String?, catalog: Catalog?, usedSettings: Int? = nil, misunderstood: Bool = false, pairing: String? = nil) {
        self.usedSettings = usedSettings; self.misunderstood = misunderstood; self.pairing = pairing
        self.id = id; self.account = account; self.at = Int(at.timeIntervalSince1970); self.version = version
        self.problem = problem; self.catalog = catalog
    }

    public var seen: Date { Date(timeIntervalSince1970: TimeInterval(at)) }
    public var trouble: SenderTrouble? { problem.map { SenderTrouble(rawValue: $0) ?? .unknown } }
}

extension RelayError {
    /// How long the open app waits before it tries again. `nil`: That would not change anything.
    public func pause(after attempts: Int) -> Duration? {
        switch self {
        case .rateLimited(let s): .seconds(min(max(s ?? 60, 1), 3600))
        case .unreachable, .outage: .seconds(min(30 << min(attempts, 5), 900))
        case .deviceUnregistered, .addressBlocked, .deviceBlocked, .wrongCode, .unknownApp, .unknownAddress, .tooLarge, .appleUnreachable, .unreadable, .noCode, .unknownPairing, .pairingUsed: nil
        }
    }
}
