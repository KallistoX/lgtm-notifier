import Foundation

/// The start screen as a value: what was typed, what the app found on the server and what went wrong. The view only displays it.
public struct SignInForm: Sendable {
    public enum Choice: Hashable, Sendable, CaseIterable { case automatic, own }
    /// Where an error is shown.
    public enum Field: Hashable, Sendable { case address, choice, readingID, mergingID }

    public var address: String { didSet { if address != oldValue { self = SignInForm(address: address, run: run + 1) } } }
    public var choice = Choice.automatic { didSet { if choice != oldValue { error = nil } } }
    public var readingID = "" { didSet { if readingID != oldValue { error = nil } } }
    public var mergingID = "" { didSet { if mergingID != oldValue { error = nil } } }
    /// `nil`: Nobody has checked yet.
    public private(set) var configured: Bool?
    public private(set) var error: (any Error)?
    public private(set) var running = false
    /// Counts along so that a late answer is not taken for one about a new address.
    private var run: Int

    public init(address: String) { self.init(address: address, run: 0) }
    private init(address: String, run: Int) { self.address = address; self.run = run }

    /// The button says "Continue" before this and "Sign in" after it.
    public var checked: Bool { configured != nil }
    public var showsChoice: Bool { configured == false }
    public var ready: Bool {
        guard !running, !Self.isBlank(address) else { return false }
        return !showsChoice || choice == .automatic || !Self.isBlank(readingID) && !Self.isBlank(mergingID)
    }
    /// `nil`: check first.
    public var method: SignInMethod? {
        switch (configured, choice) {
        case (nil, _): nil
        case (true?, _): .configured
        case (false?, .automatic): .automatic
        case (false?, .own): .own(reading: readingID, merging: mergingID)
        }
    }
    public var field: Field? {
        guard let error else { return nil }
        switch error as? SignInError {
        case .appMissing(.giteaApp): return .choice
        case .appMissing(let a), .confidential(let a), .redirectMissing(let a):
            return a.name != nil ? .address : a == OAuthApp(clientID: mergingID) ? .mergingID : .readingID
        case .notYourOwn: return OAuthApp.builtIn.contains(OAuthApp(clientID: readingID).clientID) ? .readingID : .mergingID
        default: return .address
        }
    }

    /// Someone taps the button. The number belongs to the answer. `nil`: Not possible right now.
    public mutating func begin() -> Int? {
        guard ready else { return nil }
        run += 1
        running = true
        error = nil
        return run
    }
    public mutating func found(_ configured: Bool, _ number: Int) {
        guard end(number) else { return }
        self.configured = configured
    }
    public mutating func failed(_ e: any Error, _ number: Int) {
        guard end(number) else { return }
        switch e as? SignInError {
        // Signing in did its own check. Now there is a choice to make, it does not silently go on.
        case .noLongerConfigured: configured = false; return
        // The file has to be right first, then the app checks again.
        case .fileBroken: configured = nil
        case .appMissing(.giteaApp): choice = .own
        default: break
        }
        error = e
    }
    /// Signed in, or someone closed the window.
    public mutating func finished(_ number: Int) { _ = end(number) }

    private mutating func end(_ number: Int) -> Bool {
        guard number == run, running else { return false }
        running = false
        return true
    }
    private static func isBlank(_ s: String) -> Bool { s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}
