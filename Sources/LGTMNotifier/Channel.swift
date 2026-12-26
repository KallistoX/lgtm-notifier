import Foundation
import LGTMCore

/// Something the user should hear about.
enum Message: Equatable, Sendable {
    case pull(DueNotification)
    /// Too many to send them one by one. The number of pull requests.
    case several(Int)
    /// The first look worked.
    case setUp
    case accessTrouble
}

enum Delivery: Equatable, Sendable {
    case accepted
    /// Nobody wants this one any more. The next one may be different.
    case dropped
    /// Again later, if it still applies then. The next one would not get through now either.
    case later
}

enum Choice: Equatable, Sendable {
    case ready(SenderChoice, Sending)
    /// Notifications are turned off. What happens meanwhile is never reported.
    case off
    case unavailable(Problem)
}

enum Sending: Equatable, Sendable {
    case on
    /// The notifier only keeps track. What still applies later is sent then.
    case paused
    /// The same, but it stays that way until someone agrees.
    case needsConsent
}

/// What the user can see about the notifier without reading its log.
struct Report: Equatable, Sendable {
    var account: String?
    var trouble: SenderTrouble?
    var catalog: Catalog?
}

/// The way to the user. Looking at Gitea, the rules and the memory know nothing about it. So far there is only the one through LGTM.
protocol Channel: Sendable {
    /// What is chosen, asked before every look.
    func choice(at now: Date) async -> Choice
    func deliver(_ m: Message, at now: Date) async -> Delivery
    func report(_ r: Report, at now: Date) async
}
