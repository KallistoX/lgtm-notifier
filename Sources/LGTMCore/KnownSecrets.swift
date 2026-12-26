import Foundation

/// What the relay knows about this device. It is remembered before registering and only forgotten once the relay has confirmed the deletion. This way it
/// can be made up for when the relay is unreachable, even after signing out or restarting the app.
public struct KnownSecrets: Sendable {
    private let relay: Relay
    private let read: @Sendable () throws -> [PushSecret]
    private let write: @Sendable ([PushSecret]) throws -> Void

    public init(_ v: Relay, read: @escaping @Sendable () throws -> [PushSecret], write: @escaping @Sendable ([PushSecret]) throws -> Void) {
        relay = v; self.read = read; self.write = write
    }

    @MainActor public func remember(_ g: PushSecret) throws {
        let stored = try read()
        if !stored.contains(g) { try write(stored + [g]) }
    }

    /// Finishes even if the caller cancels. Otherwise it might only arrive after a new registration.
    @MainActor public func delete(_ g: PushSecret) async throws {
        try await Task { try await relay.delete(g) }.value
        // Read again, something may have been added by now.
        try write(read().filter { $0 != g })
    }

    /// Whatever fails stays for the next time.
    @MainActor public func cleanUp(except g: PushSecret? = nil) async {
        for old in (try? read()) ?? [] where old != g {
            if Task.isCancelled { return }
            try? await delete(old)
        }
    }
}
