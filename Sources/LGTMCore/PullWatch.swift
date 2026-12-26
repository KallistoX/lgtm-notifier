import Foundation

/// The open pull request, for as long as something is still going on there: when the app asks again and when it stops. It does not ask on its own. The
/// user interface does that, because only it knows whether someone is watching.
public struct PullWatch: Sendable {
    public private(set) var pull: Pull
    /// The way Gitea last delivered it, without our own judgement about the conflict.
    private var raw: Pull
    private var readAt: Date?
    /// Consecutive rounds in which nothing happened.
    private var quietRounds = 0
    private var failures = 0
    /// This many more rounds in any case: Right after a push checks are missing, and `mergeable` is false for a moment.
    private var grace = 0

    /// `readAt`: how old the state is. An old one is refreshed right away.
    public init(_ v: Pull, readAt: Date?) { pull = v; raw = v; self.readAt = readAt }

    /// How long until the next question. `nil`: Nothing is going on any more, so leave it alone.
    public func pause(_ now: Date = .now) -> Duration? {
        guard raw.pr.isOpen, grace > 0 || raw.stillWaiting(now) else { return nil }
        if failures > 0 { return .seconds(min(30 << min(failures - 1, 4), 300)) }
        let interval: Double = switch quietRounds {
        case 0: 10
        case 1: 15
        case 2: 20
        case ..<20: 30
        case ..<50: 60
        default: 300
        }
        // Never at once: Whoever flips through the pull requests quickly should not trigger any requests.
        return .seconds(max(1, interval - max(0, readAt.map { now.timeIntervalSince($0) } ?? interval)))
    }

    public mutating func read(_ new: Pull, at now: Date = .now) {
        let pullChanged = new.pr.head.sha != raw.pr.head.sha || new.pr.base.ref != raw.pr.base.ref
        grace = pullChanged || new.conflict && !raw.conflict ? 3 : max(0, grace - 1)
        quietRounds = new == raw ? quietRounds + 1 : 0
        failures = 0
        readAt = now
        raw = new
        pull = new
        pull.stillChecking = new.conflict && grace > 0
    }

    public mutating func failed() { failures += 1 }
}

public enum PullNews: Equatable, Sendable { case commits, target(String) }

/// Which state of a pull request someone has looked at. If the app loads a different one, they have to look at it before they can merge.
public struct SeenPulls: Sendable {
    private struct State: Equatable { let sha: String; let target: String }
    private var states: [Pull.ID: State] = [:]
    public init() {}

    /// Only counts the first time: Opening it again does not mean that anyone noticed the new part.
    public mutating func opened(_ v: Pull) { if states[v.id] == nil { confirmed(v) } }
    public mutating func confirmed(_ v: Pull) { states[v.id] = State(sha: v.pr.head.sha, target: v.pr.base.ref) }

    public func news(_ v: Pull) -> PullNews? {
        guard let s = states[v.id] else { return nil }
        if s.sha != v.pr.head.sha { return .commits }
        return s.target != v.pr.base.ref ? .target(v.pr.base.ref) : nil
    }
}
