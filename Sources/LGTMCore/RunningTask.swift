/// Holds a running task. Starting a new one cancels the old one, and it also ends when its owner goes away.
@MainActor public final class RunningTask {
    private var running: Task<Void, Never>?
    public init() {}
    deinit { running?.cancel() }

    public func start(_ work: @escaping @MainActor () async -> Void) {
        running?.cancel()
        running = Task { await work() }
    }
}
