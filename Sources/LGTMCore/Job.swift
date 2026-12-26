import Foundation

/// Where a check from Gitea Actions ran.
public struct JobLink: Hashable, Sendable {
    public let run: Int
    public let job: Int
    var path: String { "/actions/runs/\(run)/jobs/\(job)" }
    init(run: Int, job: Int) { self.run = run; self.job = job }

    /// `link` comes from outside. It only counts if it points exactly into this repository, and even then the app takes nothing but the two numbers from
    /// it. It builds the address itself.
    init?(_ link: String?, repo: String) {
        guard let link, link.hasPrefix(repo + "/actions/runs/") else { return nil }
        let parts = link.dropFirst(repo.count).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 6, let run = Int(parts[3]), let job = Int(parts[5]), run >= 0, job >= 0 else { return nil }
        self.init(run: run, job: job)
        // Catches everything else that could be in there: detours, signs, leading zeros.
        guard link == repo + path else { return nil }
    }
}

/// A check the way the view shows it.
public struct CheckCard: Identifiable, Hashable, Sendable {
    /// Stays the same when the check reports again or runs again. `index` separates what would otherwise be equal.
    public struct ID: Hashable, Sendable { public let name: String; let run: Int?; let index: Int }
    public let id: ID
    public let check: Check
    /// `nil`: It does not come from Gitea Actions, so there are no steps.
    public let link: JobLink?
    /// For the browser, without a token.
    public let url: URL?
}

public extension Pull {
    /// What links like "issues/2" in the text are relative to.
    var repoURL: URL { pr.htmlUrl.deletingLastPathComponent().deletingLastPathComponent() }

    /// What needs attention is at the top.
    var cards: [CheckCard] {
        let page = repoURL.absoluteString.trimmingSuffix("/"), path = repoURL.path().trimmingSuffix("/")
        var counts: [CheckCard.ID: Int] = [:]
        // By `id` in a tie, otherwise checks with the same name swap places on the next load.
        let sorted = checks.sorted { ($0.rank, $0.name, $0.id) < ($1.rank, $1.name, $1.id) }
        return sorted.map { c in
            let link = path.hasSuffix("/" + repo) ? JobLink(c.targetUrl, repo: path) : nil
            let base = CheckCard.ID(name: c.context, run: link?.run, index: 0), index = counts[base, default: 0]
            counts[base] = index + 1
            return CheckCard(id: .init(name: c.context, run: link?.run, index: index), check: c, link: link,
                              url: link.flatMap { URL(string: page + $0.path) } ?? c.foreignURL)
        }
    }

    /// This card is open from the start: the only red check, or if none is red, the first one that is running.
    var openAtFirst: CheckCard.ID? {
        let k = cards, redChecks = k.filter { $0.check.state == .red }
        return redChecks.isEmpty ? k.first { $0.check.isRunning }?.id : redChecks.count == 1 ? redChecks[0].id : nil
    }
}

private extension String {
    func trimmingSuffix(_ s: String) -> String { hasSuffix(s) ? String(dropLast(s.count)) : self }
}

public extension Check {
    fileprivate var rank: Int {
        switch state { case .red: 0; case .open: isRunning ? 1 : 2; case .green: 3; case .skipped: 4 }
    }
    /// A link that someone else set. Only web pages, only encrypted.
    fileprivate var foreignURL: URL? {
        guard let u = targetUrl.flatMap(URL.init(string:)), u.scheme?.lowercased() == "https", let h = u.host(), !h.isEmpty,
              u.user() == nil else { return nil }
        return u
    }
    /// The run is often fresher than the check. But it only counts while the check is still open.
    func state(with job: Job?) -> State {
        guard state == .open, let job else { return state }
        return switch job.state { case .green: .green; case .red: .red; case .skipped: .skipped; default: .open }
    }
}

/// A check from the inside: its steps and how far they are.
public struct Job: Decodable, Hashable, Sendable {
    public enum State: Sendable { case waiting, running, green, red, canceled, skipped, unknown }

    public struct Step: Decodable, Hashable, Identifiable, Sendable {
        public let name: String
        let number: Int
        let status: String?
        let conclusion: String?
        let startedAt: Date?
        let completedAt: Date?
        public var id: Int { number }
        public var state: State { State(status, conclusion) }
        public func duration(_ now: Date = .now) -> TimeInterval? { LGTMCore.duration(startedAt, completedAt, state, now) }
    }

    let htmlUrl: String?
    let status: String?
    let conclusion: String?
    let startedAt: Date?
    let completedAt: Date?
    let steps: [Step]?

    public var allSteps: [Step] { steps ?? [] }
    public var state: State { State(status, conclusion) }
    public var finished: Bool { status == ForeignText.Run.completed }
    /// Only then does the log say what went wrong, and it no longer grows.
    public var needsLog: Bool { finished && state == .red }
    /// While it is running, this counts up to now. `nil`: not started yet.
    public func duration(_ now: Date = .now) -> TimeInterval? { LGTMCore.duration(startedAt, completedAt, state, now) }
    public var redStep: Step? { allSteps.first { $0.state == .red } }

    /// How far is it, what is the problem? The app words the sentence.
    public enum Standing: Hashable, Sendable {
        case notStarted, running, green, canceled, skipped, unknown
        case step(Int, of: Int, String), redAt(String)
        /// Red, but none of the steps is.
        case setupFailed
    }
    public var standing: Standing {
        if let r = redStep { return .redAt(r.name) }
        switch state {
        case .waiting: return .notStarted
        case .running:
            guard let i = allSteps.firstIndex(where: { $0.state == .running }) else { return .running }
            return .step(i + 1, of: allSteps.count, allSteps[i].name)
        case .green: return .green
        case .red: return .setupFailed
        case .canceled: return .canceled
        case .skipped: return .skipped
        case .unknown: return .unknown
        }
    }

    /// This many green steps before the red one fit into one line. Summing up a single one saves nothing.
    public var greenBefore: Int {
        guard let r = allSteps.firstIndex(where: { $0.state == .red }), r > 1, allSteps[..<r].allSatisfy({ $0.state == .green }) else { return 0 }
        return r
    }
}

extension Job {
    /// All times later, only for the sample data.
    func shifted(by s: TimeInterval) -> Job {
        func moved(_ d: Date?) -> Date? { d.map { $0.timeIntervalSince1970 > 0 ? $0 + s : $0 } }
        return Job(htmlUrl: htmlUrl, status: status, conclusion: conclusion, startedAt: moved(startedAt), completedAt: moved(completedAt), steps: steps?.map {
            Step(name: $0.name, number: $0.number, status: $0.status, conclusion: $0.conclusion, startedAt: moved($0.startedAt), completedAt: moved($0.completedAt))
        })
    }
}

private extension Job.State {
    /// Only what we know is green.
    init(_ status: String?, _ result: String?) {
        self = switch (status, result) {
        case (let s, _) where ForeignText.Run.waiting.contains(s): .waiting
        case (ForeignText.Run.running, _): .running
        case (ForeignText.Run.completed, ForeignText.Run.success): .green
        case (ForeignText.Run.completed, ForeignText.Run.failure): .red
        case (ForeignText.Run.completed, ForeignText.Run.canceled): .canceled
        case (ForeignText.Run.completed, ForeignText.Run.skipped): .skipped
        default: .unknown
        }
    }
}

/// Gitea reports times that are not set as 1970.
private func duration(_ from: Date?, _ until: Date?, _ state: Job.State, _ now: Date) -> TimeInterval? {
    guard let from, from.timeIntervalSince1970 > 0 else { return nil }
    let end = state == .running ? now : until
    guard let end, end.timeIntervalSince1970 > 0 else { return nil }
    return max(0, end.timeIntervalSince(from))
}

/// When the app looks at a running job again.
public struct JobPolling: Sendable {
    private var failures = 0
    private var stopped = false
    public init() {}
    public mutating func read() { failures = 0 }
    public mutating func failed(_ e: any Error) {
        failures += 1
        // Waiting does not make this any better.
        if let e = e as? FetchError, e == .noActions || e == .noDetails || e == .noLog || e == .notInSample { stopped = true }
        if e is SignInError { stopped = true }
    }
    public func pause(_ job: Job?, logMissing: Bool = false) -> Duration? {
        if stopped || job?.finished == true && !logMissing { return nil }
        return .seconds(min(5 << min(failures, 4), 60))
    }
}
