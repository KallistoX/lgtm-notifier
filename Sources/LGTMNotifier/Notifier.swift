import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import LGTMCore

/// Looks at Gitea, compares with what it knows and passes on what is new. Only ever one look at a time.
package actor Notifier {
    /// More than this at once become a single notification.
    static let many = 5
    /// Without a look that worked, the container counts as unhealthy after this time.
    static let grace: TimeInterval = 1800
    private static let longestPause: TimeInterval = 900
    /// Many commits in a row must not use up the ten requests a minute that the relay allows.
    private static let shortestPause: TimeInterval = 10
    /// A token can lose its scopes only by being deleted, but an account can be locked.
    private static let checkInterval: TimeInterval = 3600
    private static let signOfLife: TimeInterval = 300

    private let settings: Settings, log: Log, version: String, clock: @Sendable () -> Date
    private let configuration: @Sendable () -> URLSessionConfiguration, recheckDelay: Duration
    private let files: SecretFiles, keeper: Keeper

    private var code: SetupCode?, channel: (any Channel)?
    private var token: String?, access: ReadAccess?, account: ReadAccess.Account?, checked: Date?
    private var labels: [String] = [], labelsRead: Date?
    /// No look at Gitea before this.
    private var nextLook = Date.distantPast, failures = 0
    private var problem: Problem?, said: Date?, alive: Date?

    package init(_ settings: Settings, version: String, log: Log = .output, clock: @escaping @Sendable () -> Date = { .now },
                 recheckDelay: Duration = .seconds(2), configuration: @escaping @Sendable () -> URLSessionConfiguration = { .ephemeral }) {
        self.settings = settings; self.version = version; self.log = log; self.clock = clock
        self.configuration = configuration; self.recheckDelay = recheckDelay
        files = SecretFiles(folder: settings.secrets); keeper = Keeper(folder: settings.state)
    }

    package func run() async {
        while !Task.isCancelled {
            let next = await round()
            try? await Task.sleep(for: .seconds(max(1, next.timeIntervalSince(clock()))))
        }
    }

    /// One look with everything around it. Returns when to come back.
    package func round() async -> Date {
        let now = clock()
        // The settings and the state are also due while Gitea needs a break.
        let regular = now + TimeInterval(min(settings.interval, 900))
        do {
            let channel = try await currentChannel()
            switch await channel.choice(at: now) {
            case .unavailable(let p):
                await note(p, at: now)
                await channel.report(report(p), at: now)
            case .off:
                problem = nil; said = nil
                // Whatever happens meanwhile is not reported later.
                try await keeper.change { $0.state.mute(); $0.healthyUntil = regular + Self.grace }
                nextLook = .distantPast
                running("Notifications are turned off.", at: now)
            case .ready(let choice, let sending):
                // A new token is worth a try at once.
                if now >= nextLook || token != nil && (try? files.giteaToken()) != token { await look(choice, sending, channel, at: now) }
                await channel.report(report(problem), at: now)
                return min(regular, max(nextLook, now + Self.shortestPause))
            }
        } catch { await note(error as? Problem ?? .stateFolder, at: now) }
        return regular
    }

    // MARK: Setup code and token

    private func currentChannel() async throws -> any Channel {
        let c = try files.setupCode()
        if c == code, let channel { return channel }
        let print = c.fingerprint
        try await keeper.change { m in
            // Another code can mean another Gitea. Nothing from before applies there.
            if m.app?.code != print { m = Memory(); m.app = AppMemory(code: print) }
        }
        guard let new = AppChannel(c, keeper: keeper, log: log, version: version, configuration: configuration()) else { throw Problem.badSetupCode }
        code = c; channel = new; token = nil; access = nil; labelsRead = nil; nextLook = .distantPast
        return new
    }

    private func currentAccess() throws -> ReadAccess {
        let t = try files.giteaToken()
        if t == token, let access { return access }
        let a: ReadAccess
        do {
            a = try ReadAccess(gitea: code?.gitea ?? "", internalURL: settings.internalURL, token: t, configuration: configuration(), recheckDelay: recheckDelay)
        } catch { throw Problem(gitea: error) }
        token = t; access = a; account = nil; checked = nil; failures = 0
        return a
    }

    // MARK: Gitea

    private func look(_ choice: SenderChoice, _ sending: Sending, _ channel: any Channel, at now: Date) async {
        do {
            let access = try currentAccess()
            if checked.map({ now.timeIntervalSince($0) >= Self.checkInterval }) ?? true { try await check(access, at: now) }
            let s = await access.snapshot(choice)
            schedule(slower: s.pause != nil, after: s.pause?.after, at: now)
            let overview: Overview
            do { overview = try s.result.get() } catch { throw Problem(gitea: error) }

            if s.pause == nil, labelsRead.map({ now.timeIntervalSince($0) >= Self.checkInterval }) ?? true {
                labels = await access.labels(overview).sorted(); labelsRead = now
            }
            let healthy = sending == .needsConsent ? nil : max(nextLook, now) + Self.grace, catalog = catalog
            let outcome = try await keeper.change { m in
                m.accessReported = false; m.healthyUntil = healthy
                return m.state.compare(overview, choice, catalog, now: now)
            }
            solved()
            // Until someone agrees it sends nothing, so it does not claim to run either.
            if sending != .needsConsent { running("Open pull requests: \(overview.pulls.count).", at: now) }
            if s.pause == nil, let again = outcome.lookAgain { nextLook = min(nextLook, again) }
            if sending == .on, await channel.deliver(.setUp, at: now) != .later { try await deliver(outcome.due, channel, at: now) }
        } catch {
            let p = error as? Problem ?? Problem(gitea: error)
            // Asking every minute with a token that does not work can look like an attack. A new one is used at once.
            if case .access = p, p.needsSomeone { nextLook = max(nextLook, now + Self.longestPause) }
            await note(p, at: now)
            if p.isAboutToken, sending == .on, await keeper.memory.accessReported == false, await channel.deliver(.accessTrouble, at: now) == .accepted {
                _ = try? await keeper.change { $0.accessReported = true }
            }
        }
    }

    private func check(_ access: ReadAccess, at now: Date) async throws {
        let (result, pause) = await access.check()
        let a: ReadAccess.Account
        do { a = try result.get() } catch {
            let p = Problem(gitea: error)
            schedule(slower: pause != nil || !p.needsSomeone, after: pause?.after, at: now)
            throw p
        }
        checked = now
        if a != account { log("Reading Gitea as \(a.name).") }
        account = a
        // Someone else sees other pull requests. Those are not new, only unknown so far.
        try await keeper.change { m in if m.account != a.id { if m.account != nil { m.state.mute() }; m.account = a.id } }
    }

    /// `slower`: The server asked for a break or does not answer. The break gets longer each time.
    private func schedule(slower: Bool, after: Int?, at now: Date) {
        guard slower else {
            failures = 0; nextLook = now + TimeInterval(settings.interval)
            return
        }
        failures = min(failures + 1, 10)
        let doubled = min(TimeInterval(settings.interval << failures), max(Self.longestPause, TimeInterval(settings.interval)))
        nextLook = now + max(doubled, TimeInterval(min(after ?? 0, 86_400)))
    }

    private func deliver(_ due: [DueNotification], _ channel: any Channel, at now: Date) async throws {
        if due.count > Self.many {
            let d = await channel.deliver(.several(Set(due.map(\.id)).count), at: now)
            try await keeper.change { m in for n in due { m.state.take(d, n) } }
            return
        }
        for n in due {
            let d = await channel.deliver(.pull(n), at: now)
            // After each one: After a crash at most one arrives twice, and the second replaces the first.
            try await keeper.change { $0.state.take(d, n) }
            if d == .later { return }
        }
    }

    // MARK: What others see

    private var catalog: Catalog {
        Catalog(reasons: [.init(key: Reason.ready.rawValue, name: "Ready to merge", onByDefault: true), .init(key: Reason.red.rawValue, name: "Checks failed", onByDefault: false),
                          .init(key: Reason.new.rawValue, name: "New pull request", onByDefault: false)], labels: labels)
    }
    private func report(_ p: Problem?) -> Report { Report(account: account?.name, trouble: p?.trouble, catalog: catalog) }

    /// Says it once, and again every hour as long as it lasts.
    private func note(_ p: Problem, at now: Date) async {
        if p != problem || said.map({ now.timeIntervalSince($0) >= 3600 }) ?? true { log("PROBLEM: \(p.text)"); said = now }
        problem = p; alive = nil
        if p.needsSomeone { _ = try? await keeper.change { $0.healthyUntil = nil } }
    }
    /// For whoever watches the log: While everything is fine, this line never stays away for long.
    private func running(_ text: String, at now: Date) {
        guard alive.map({ now.timeIntervalSince($0) >= Self.signOfLife }) ?? true else { return }
        log("Running. \(text)"); alive = now
    }
    private func solved() {
        if problem != nil { log("Works again.") }
        problem = nil; said = nil
    }
}

extension NotificationState {
    mutating func take(_ d: Delivery, _ n: DueNotification) {
        switch d { case .accepted: accepted(n); case .dropped: dropped(n); case .later: break }
    }
}
