import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import LGTMCore

/// Through our relay to LGTM on the iPhone. The app stores the settings there, encrypted, and reads the state of the notifier.
actor AppChannel: Channel {
    /// The state says at least this often that the notifier is still running. The app gets suspicious after an hour.
    private static let reportInterval: TimeInterval = 900
    /// A notifier that is not in charge must not cover up what the other one says.
    private static let newcomerInterval: TimeInterval = 3600
    /// A longer break is not about the last minute but about the whole day.
    private static let dayLimit: TimeInterval = 300
    private static let lifetime = 86_400

    private struct Off { let since: Date; var next: Date; let blocked: Bool }

    private let code: SetupCode, server: Server, relay: Relay, keeper: Keeper, log: Log, version: String
    private var latest: SenderSettings?, tag: String?
    private var off: Off?
    private var fullUntil: Date?
    /// The relay does not answer or wants a break.
    private var waitUntil = Date.distantPast, attempts = 0
    private var isNewcomer = false
    private var reported: (Report, number: Int?, at: Date)?, tried: Date?

    /// `nil`: The code names no usable address.
    init?(_ code: SetupCode, keeper: Keeper, log: Log, version: String, configuration: URLSessionConfiguration) {
        guard let s = Server(input: code.gitea), let r = Relay(host: code.relay, configuration: configuration) else { return nil }
        self.code = code; server = s; relay = r; self.keeper = keeper; self.log = log; self.version = version
    }

    // MARK: Settings

    func choice(at now: Date) async -> Choice {
        if let off, now < off.next { return off.blocked ? .unavailable(.relayBlocked) : .off }
        guard now >= waitUntil else { return .unavailable(.relayUnreachable) }
        do {
            let answer = try await relay.settings(for: code.address, tag: tag)
            attempts = 0
            if off != nil {
                off = nil
                // The app waits for a sign of life now.
                reported = nil
                log("Notifications are on again.")
            }
            switch answer {
            case .none: latest = nil; tag = nil; return .unavailable(.settingsMissing)
            case .unchanged: break
            case .found(let d, let t): try await use(d, tag: t)
            }
        } catch let e as RelayError { return refused(e, at: now) } catch SlotError.tooNew { return .unavailable(.settingsTooNew) } catch let p as Problem {
            return .unavailable(p)
        } catch { return .unavailable(.settingsUnreadable) }
        guard let latest, let key = await keeper.memory.app?.key else { return .unavailable(.settingsUnreadable) }

        let newcomer = !latest.accepts(key.id)
        if newcomer != isNewcomer {
            isNewcomer = newcomer; reported = nil
            log(newcomer ? "Another notifier already uses this setup code. Open LGTM on your iPhone and let this one take over. Until then it sends nothing." : "This notifier has taken over.")
        }
        if newcomer { await announce(at: now) } else if await keeper.memory.app?.announced == true { try? await keeper.change { $0.app?.announced = false } }
        if let fullUntil, now >= fullUntil { self.fullUntil = nil }
        return .ready(latest.choice, newcomer ? .needsConsent : fullUntil == nil ? .on : .paused)
    }

    private func use(_ d: Data, tag t: String?) async throws {
        // Whatever cannot be read is asked for in full again next time.
        tag = nil
        let e = try code.settings(d), highest = await keeper.memory.app?.number ?? 0
        guard e.isValid(after: highest) else {
            // Someone has replayed old ones, or the relay comes from a backup. The newer ones still apply if they are known.
            guard latest != nil else { throw SlotError.unreadable }
            return
        }
        if e.number > highest { try await keeper.change { $0.app?.number = e.number } }
        latest = e; tag = t
    }

    private func refused(_ e: RelayError, at now: Date) -> Choice {
        switch e {
        case .unknownAddress:
            let since = off?.since ?? now
            if off == nil { log("Notifications are turned off on the iPhone. Asking again every few minutes, after a day every hour.") }
            off = Off(since: since, next: now + (now.timeIntervalSince(since) < 86_400 ? 300 : 3600), blocked: false)
            forget()
            return .off
        case .addressBlocked, .deviceBlocked:
            off = Off(since: off?.since ?? now, next: now + 86_400, blocked: true)
            forget()
            return .unavailable(.relayBlocked)
        default:
            if let p = e.pause(after: attempts) { waitUntil = now + TimeInterval(p.components.seconds) }
            attempts += 1
            return .unavailable(.relayUnreachable)
        }
    }
    private func forget() { latest = nil; tag = nil }

    // MARK: Notifications

    func deliver(_ m: Message, at now: Date) async -> Delivery {
        switch m {
        case .pull(let n): await send(n.content(server), n.place, at: now)
        case .several(let n): await send(.several(n), "several", at: now)
        case .accessTrouble: await send(.notice(PushMessage.accessTrouble), "access", at: now)
        case .setUp:
            if await keeper.memory.app?.welcomed == true { .dropped } else {
                await remember(await send(.notice(PushMessage.setUp), "set-up", at: now)) { $0.welcomed = true }
            }
        }
    }

    private func announce(at now: Date) async {
        guard await keeper.memory.app?.announced == false else { return }
        _ = await remember(await send(.notice(PushMessage.newSender), "new-sender", at: now)) { $0.announced = true }
    }
    private func remember(_ d: Delivery, _ f: @Sendable (inout AppMemory) -> Void) async -> Delivery {
        if d == .accepted { try? await keeper.change { if $0.app != nil { f(&$0.app!) } } }
        return d
    }

    private func send(_ c: PushMessage.Content, _ place: String, at now: Date) async -> Delivery {
        guard let latest, off == nil, fullUntil == nil else { return .later }
        do {
            let d = try PushMessage(to: code.address, at: now, c).sealed(for: latest.publicKey)
            try await relay.send(d, to: code.address, lifetime: Self.lifetime, collapseID: code.collapseID(place))
            return .accepted
        } catch RelayError.deviceUnregistered {
            // Stays valid, the iPhone just does not want anything right now.
            return .dropped
        } catch RelayError.rateLimited(let after) {
            if let after, TimeInterval(after) > Self.dayLimit {
                fullUntil = now + TimeInterval(min(after, 86_400))
                log("The relay takes no more notifications today. What still applies later is sent then.")
            }
            return .later
        } catch let e as RelayError {
            switch e {
            case .unknownAddress, .addressBlocked, .deviceBlocked: _ = refused(e, at: now); return .later
            case .unreachable, .outage, .appleUnreachable, .unreadable: return .later
            default: break
            }
        } catch {}
        // Would fail again every minute.
        log("A notification could not be sent, and it would not work later either. Please report this.")
        return .dropped
    }

    // MARK: State

    func report(_ r: Report, at now: Date) async {
        guard off == nil, now >= waitUntil, let key = await keeper.memory.app?.key else { return }
        var r = r
        if r.trouble == nil, fullUntil != nil { r.trouble = .limitReached }
        let number = latest?.number
        if let reported {
            let age = now.timeIntervalSince(reported.at)
            guard age >= (isNewcomer ? Self.newcomerInterval : Self.reportInterval) || !isNewcomer && (reported.0 != r || reported.number != number) else { return }
        }
        do {
            try await relay.put(state: try sealed(r, key, at: now), for: code.address)
            reported = (r, number, now)
        } catch RelayError.unknownAddress { _ = refused(.unknownAddress, at: now) } catch {}
    }

    /// The state always has the same length. If a Gitea has more labels than fit, some are left out.
    private func sealed(_ r: Report, _ key: SenderKey, at now: Date) throws -> Data {
        var catalog = r.catalog
        while true {
            let s = SenderState(id: key.id, account: r.account, at: now, version: version, problem: r.trouble?.rawValue, catalog: catalog,
                                usedSettings: latest?.number, misunderstood: latest?.misunderstood ?? false)
            do { return try code.sealed(s, by: key) } catch RelayError.tooLarge {
                guard let c = catalog, !c.labels.isEmpty else { throw RelayError.tooLarge }
                catalog = Catalog(reasons: c.reasons, labels: Array(c.labels.prefix(c.labels.count * 3 / 4)))
            }
        }
    }
}
