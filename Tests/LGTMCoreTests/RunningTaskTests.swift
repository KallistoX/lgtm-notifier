import LGTMCore
import Testing

@MainActor @Suite(.timeLimit(.minutes(1))) struct RunningTaskTests {
    /// Reports the start and the end of a task that only ends when it is canceled.
    private func wait(_ a: RunningTask, _ name: String, _ report: AsyncStream<String>.Continuation) {
        a.start {
            report.yield("\(name) on")
            try? await Task.sleep(for: .seconds(5))
            report.yield("\(name) \(Task.isCancelled ? "canceled" : "done")")
        }
    }

    @Test func aNewStartCancelsTheOldOne() async {
        let (stream, report) = AsyncStream.makeStream(of: String.self)
        var i = stream.makeAsyncIterator()
        let a = RunningTask()
        wait(a, "one", report)
        #expect(await i.next() == "one on")
        wait(a, "two", report)
        let afterwards = [await i.next(), await i.next()]
        #expect(Set(afterwards) == ["one canceled", "two on"])
        withExtendedLifetime(a) {}
    }

    @Test func endsWithItsOwner() async {
        let (stream, report) = AsyncStream.makeStream(of: String.self)
        var i = stream.makeAsyncIterator()
        var a: RunningTask? = RunningTask()
        wait(a!, "one", report)
        #expect(await i.next() == "one on")
        a = nil
        #expect(await i.next() == "one canceled")
    }
}
