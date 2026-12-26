import Foundation

/// Whether someone wants notifications on this device, and whether it can receive them.
public enum NotificationSetup: Equatable, Sendable {
    case off, on
    /// Wanted, but the keys are gone. That happens on a new iPhone.
    case missing

    /// After signing in. `wanted`: They were on when this device, or the one before it, was last signed in.
    public init(wanted: Bool, hasKeys: Bool) { self = !wanted ? .off : hasKeys ? .on : .missing }
}

/// One line on the first screen, because silence looks the same whether there is nothing to do or something is broken.
public enum NotificationHint: Equatable, Sendable {
    case notSetUp, notArriving, newSender

    /// `running`: Neither turned off here nor in the iOS settings. `failed`: This device could not sign up and will not get there on its own.
    public init?(_ setup: NotificationSetup, running: Bool, failed: Bool, _ m: SenderMemory?) {
        switch (setup, m?.health) {
        case (.missing, _): self = .notSetUp
        case (.on, _) where !running: return nil
        case (.on, _) where m?.newcomer != nil: self = .newSender
        case (.on, _) where failed: self = .notArriving
        case (.on, .silent), (.on, .trouble): self = .notArriving
        default: return nil
        }
    }
}
