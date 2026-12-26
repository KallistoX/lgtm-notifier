import Foundation
import Testing

/// How many seconds the processor computed for `work`. Not the time of day: On a busy CI machine a test sometimes waits for seconds without anything in
/// the code being slow.
func cpuTime<T>(_ work: () -> T) -> (result: T, seconds: Double) {
    func state() -> Double {
        var t = timespec()
        precondition(clock_gettime(CLOCK_THREAD_CPUTIME_ID, &t) == 0)
        return Double(t.tv_sec) + Double(t.tv_nsec) / 1e9
    }
    let previously = state()
    let result = work()
    return (result, state() - previously)
}

@Suite struct CPUTimeTests {
    @Test func waitingDoesNotCount() {
        let wait = cpuTime { Thread.sleep(forTimeInterval: 0.3) }.seconds
        #expect(wait < 0.1)
        let (sum, compute) = cpuTime { (0..<1_000_000).reduce(0.0) { $0 + Double($1).squareRoot() } }
        #expect(sum > 0 && compute > 0)
    }
}
