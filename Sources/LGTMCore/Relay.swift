import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What the relay refuses. The word in its answer counts, not the status.
public enum RelayError: CoreError {
    case unreachable, deviceUnregistered, addressBlocked, deviceBlocked, wrongCode, unknownApp, unknownAddress
    /// `after`: how many seconds the app should wait.
    case rateLimited(after: Int?)
    case tooLarge, outage, appleUnreachable, unreadable
    /// The relay has sent it, but it has not arrived.
    case noCode
    public var kind: ErrorKind { .relay(self) }
    /// Then the app tries again without anyone tapping. According to `docs/api.md` it should not do so after a block.
    public var mayResolveItself: Bool {
        switch self {
        case .unreachable, .outage, .appleUnreachable, .noCode: true
        case .deviceUnregistered, .addressBlocked, .deviceBlocked, .wrongCode, .unknownApp, .unknownAddress, .tooLarge, .rateLimited, .unreadable: false
        }
    }

    init(_ code: Int, _ data: Data, wait: Int? = nil) {
        struct Refusal: Decodable { let error: String }
        self = switch (try? JSONDecoder().decode(Refusal.self, from: data))?.error {
        case "device_unregistered": .deviceUnregistered
        case "address_blocked": .addressBlocked
        case "device_blocked": .deviceBlocked
        case "wrong_code": .wrongCode
        case "unknown_app": .unknownApp
        case "unknown_address": .unknownAddress
        case "too_large": .tooLarge
        case "rate_limited": .rateLimited(after: wait)
        case "internal": .outage
        case "apns_unavailable": .appleUnreachable
        default: code >= 500 ? .outage : .unreadable
        }
    }
}

/// Apple's server for apps from Xcode and the one for TestFlight and the App Store. A device token is only valid for one of them.
public enum PushEnvironment: String, Sendable { case sandbox, production }

/// Passes encrypted notifications on to Apple. The interface is described in `docs/api.md` in push-relay.
public struct Relay: Sendable {
    /// Also part of the setup code.
    public let host: String
    private let base: URL
    private let network: HTTPClient

    /// `host` without "https://", but with the port if it is a different one.
    public init?(host: String, configuration: URLSessionConfiguration = .ephemeral) {
        guard let s = Server(input: host) else { return nil }
        self.host = s.display; base = s.base; network = HTTPClient(configuration)
    }

    struct Registration: Decodable { let status: String; let deviceDigest: String? }

    func register(_ g: PushSecret, app: String, environment: PushEnvironment, device: DeviceToken) async throws {
        struct Body: Encodable { let app, environment, device: String }
        _ = try await ask("POST", "registration", g.text, Body(app: app, environment: environment.rawValue, device: device.hex), expected: 202)
    }
    func confirm(_ g: PushSecret, code: String) async throws {
        _ = try await ask("POST", "registration/confirm", g.text, ["code": code], expected: 204)
    }
    func status(_ g: PushSecret) async throws -> Registration {
        let d = try await ask("GET", "registration", g.text, String?.none, expected: 200)
        guard let s = try? giteaDecoder().decode(Registration.self, from: d) else { throw RelayError.unreadable }
        return s
    }
    /// Also works if the address no longer exists. After that nothing arrives through it any more.
    public func delete(_ g: PushSecret) async throws {
        _ = try await ask("DELETE", "registration", g.text, String?.none, expected: 204)
    }
    /// `lifetime`: how many seconds Apple keeps trying if the device cannot be reached.
    /// `collapseID`: A later notification with the same one replaces this one.
    public func send(_ sealed: Data, to a: DeliveryAddress, lifetime: Int, collapseID: String? = nil) async throws {
        struct Body: Encodable {
            let payload: String, ttl: Int, collapseID: String?
            enum CodingKeys: String, CodingKey { case payload, ttl, collapseID = "collapse_id" }
        }
        _ = try await ask("POST", "notification", a.text, Body(payload: sealed.base64url, ttl: lifetime, collapseID: collapseID), expected: 201)
    }

    package enum Answer: Equatable, Sendable {
        case none, unchanged
        /// `tag`: to ask next time whether this is still the latest.
        case found(Data, tag: String?)
    }
    /// The settings for the sender. It only knows the address.
    package func settings(for a: DeliveryAddress, tag: String? = nil) async throws -> Answer {
        let (h, d) = try await ask("GET", "slots/" + Slot.settings.rawValue, a.text, nil, tag: tag, expected: [200, 204, 304])
        return switch h.statusCode {
        case 204: .none
        case 304: .unchanged
        default: .found(d, tag: h.value(forHTTPHeaderField: "ETag"))
        }
    }
    package func put(state sealed: Data, for a: DeliveryAddress) async throws {
        _ = try await ask("PUT", "slots/" + Slot.state.rawValue, a.text, (sealed, "application/octet-stream"), expected: [204])
    }

    /// `nil`: There is none.
    func stored(_ slot: Slot, _ g: PushSecret) async throws -> Data? {
        let (h, d) = try await ask("GET", "slots/" + slot.rawValue, g.text, nil, expected: [200, 204])
        return h.statusCode == 204 ? nil : d
    }
    /// Replaces the settings. The app may not write the state of the sender.
    func put(_ sealed: Data, _ g: PushSecret) async throws {
        _ = try await ask("PUT", "slots/" + Slot.settings.rawValue, g.text, (sealed, "application/octet-stream"), expected: [204])
    }

    private func ask(_ method: String, _ path: String, _ credential: String, _ body: (some Encodable)?, expected: Int) async throws -> Data {
        try await ask(method, path, credential, body.map { (try JSONEncoder().encode($0), "application/json") }, expected: [expected]).1
    }
    /// The credential is only in the header, because addresses end up in access logs.
    private func ask(_ method: String, _ path: String, _ credential: String, _ body: (Data, type: String)?, tag: String? = nil, expected: Set<Int>) async throws -> (HTTPURLResponse, Data) {
        var a = URLRequest(url: base.appending(path: "v1/" + path))
        a.httpMethod = method
        a.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        if let tag { a.setValue(tag, forHTTPHeaderField: "If-None-Match") }
        if let body {
            a.httpBody = body.0
            a.setValue(body.type, forHTTPHeaderField: "Content-Type")
        }
        let h: HTTPURLResponse, d: Data
        do { (h, d) = try await network.fetch(a) } catch {
            // Cancelling is not an error of the relay.
            try Task.checkCancellation()
            throw RelayError.unreachable
        }
        guard expected.contains(h.statusCode) else {
            throw RelayError(h.statusCode, d, wait: h.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init))
        }
        return (h, d)
    }
}

/// What the relay writes into a notification next to Apple's "aps".
public enum RelayPart: Equatable, Sendable {
    /// Proves during the handshake that this device is really behind the token.
    case code(String)
    /// Encrypted.
    case message(Data)

    public init?(_ userInfo: [AnyHashable: Any]) {
        guard let r = userInfo["relay"] as? [String: Any], r["v"] as? Int == 1 else { return nil }
        switch r["type"] as? String {
        case "handshake":
            guard let c = r["code"] as? String else { return nil }
            self = .code(c)
        case "notification":
            guard let d = (r["payload"] as? String).flatMap(Data.init(base64url:)) else { return nil }
            self = .message(d)
        default: return nil
        }
    }
}

/// Registers this device with the relay, which sends a code as a notification. The open app returns it.
public actor Handshake {
    private let relay: Relay
    private let app: String
    private let environment: PushEnvironment
    private let patience: Duration
    private let interval: Duration
    /// Arrived and not returned yet. A code can be here before the answer to the request.
    private var codes: [String] = []

    /// `patience`: The slowest of ten measured deliveries took 3.3 seconds.
    public init(_ v: Relay, app: String, environment: PushEnvironment, patience: Duration = .seconds(15), interval: Duration = .milliseconds(100)) {
        relay = v; self.app = app; self.environment = environment; self.patience = patience; self.interval = interval
    }

    public func arrived(_ code: String) { codes.append(code) }

    /// After this the relay knows this device under the secret. If it already does, one request is enough. Only one at a time, otherwise they take the
    /// codes away from each other.
    public func sync(_ g: PushSecret, device: DeviceToken) async throws {
        if try await isKnown(g, device) { return }
        codes = []
        var wrong: Set<String> = []
        // The second time it sends the same code. So a late notification still fits.
        for _ in 1...2 {
            try await relay.register(g, app: app, environment: environment, device: device)
            let deadline = ContinuousClock.now + patience
            repeat {
                while !codes.isEmpty {
                    let c = codes.removeFirst()
                    if !wrong.contains(c), try await giveBack(c, g, device, &wrong) { return }
                }
                try await Task.sleep(for: interval)
            } while ContinuousClock.now < deadline
        }
        throw RelayError.noCode
    }

    private func giveBack(_ code: String, _ g: PushSecret, _ device: DeviceToken, _ wrong: inout Set<String>) async throws -> Bool {
        do {
            try await relay.confirm(g, code: code)
            return true
        } catch RelayError.wrongCode {
            // It may belong to someone else's handshake. Or it was already accepted, and the answer got lost.
            wrong.insert(code)
            return try await isKnown(g, device)
        } catch RelayError.unreachable {
            if try await isKnown(g, device) { return true }
            codes.append(code)
            // Otherwise this would go around in circles without a pause.
            try await Task.sleep(for: interval)
            return false
        }
    }

    private func isKnown(_ g: PushSecret, _ device: DeviceToken) async throws -> Bool {
        do {
            let s = try await relay.status(g)
            return s.status == "active" && s.deviceDigest == sha256(device.bytes).base64url
        } catch RelayError.unknownAddress { return false }
    }
}
