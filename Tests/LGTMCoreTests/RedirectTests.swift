#if os(macOS) || os(Linux)
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import LGTMCore

private func httpDate() -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(identifier: "GMT")
    f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
    return f.string(from: .now)
}

/// Redirects every request on 127.0.0.1 to `/target`, answers `/target` with 200 (may be kept for 6 hours) and remembers what arrived.
private final class RedirectServer: @unchecked Sendable {
    let port: UInt16
    private let listener: Int32
    private let lock = NSLock()
    private var list: [String] = []
    var requests: [String] { lock.withLock { list } }

    init(code: Int) throws {
        #if os(Linux)
        let s = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let s = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(s, $0, length) == 0 && listen(s, 8) == 0 && getsockname(s, $0, &length) == 0
            }
        }
        try #require(s >= 0 && ok)
        listener = s
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread { [self] in
            while case let c = accept(listener, nil, nil), c >= 0 {
                var buffer = [UInt8](repeating: 0, count: 8192)
                let n = max(0, read(c, &buffer, buffer.count))
                let request = String(decoding: buffer.prefix(n), as: UTF8.self)
                lock.withLock { list.append(request) }
                let now = httpDate()
                let header = request.contains(" /target ") ? "200 OK\r\nCache-Control: public, max-age=21600\r\nDate: \(now)" : "\(code) Elsewhere\r\nLocation: http://127.0.0.1:\(port)/target"
                let answer = Array("HTTP/1.1 \(header)\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}".utf8)
                _ = write(c, answer, answer.count)
                close(c)
            }
        }
    }
    func stop() { shutdown(listener, Int32(SHUT_RDWR)); close(listener) }
}

/// Without the fake, over real HTTP: A redirect must carry on neither token nor code.
@Suite struct RedirectTests {
    @Test(.timeLimit(.minutes(1)), arguments: [301, 302, 303, 307, 308]) func staysPut(code: Int) async throws {
        let u = try RedirectServer(code: code)
        defer { u.stop() }
        var r = URLRequest(url: URL(string: "http://127.0.0.1:\(u.port)/start")!)
        r.setValue("token secret", forHTTPHeaderField: "Authorization")
        let (answer, _) = try await HTTPClient(.ephemeral).fetch(r)
        #expect(answer.statusCode == code)
        #expect(u.requests.count == 1 && u.requests.first?.hasPrefix("GET /start ") == true)
    }

    /// iOS sends the language of the iPhone on its own. But the app only recognizes Gitea's texts in English.
    @Test(.timeLimit(.minutes(1))) func alwaysAsksForEnglish() async throws {
        let u = try RedirectServer(code: 302)
        defer { u.stop() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpAdditionalHeaders = ["Accept-Language": "de-DE"]
        _ = try await HTTPClient(configuration).fetch(URLRequest(url: URL(string: "http://127.0.0.1:\(u.port)/target")!))
        let languages = u.requests.flatMap { $0.components(separatedBy: "\r\n") }.filter { $0.lowercased().hasPrefix("accept-language:") }
        #expect(languages.map { $0.lowercased() } == ["accept-language: en"])
    }

    /// Gitea allows keeping `lgtm.json` for 6 hours. But a new client ID has to arrive at once.
    @Test(.timeLimit(.minutes(1))) func asksEveryTime() async throws {
        let u = try RedirectServer(code: 302)
        defer { u.stop() }
        let configuration = URLSessionConfiguration.ephemeral
        for _ in 1...2 { _ = try await HTTPClient(configuration).fetch(URLRequest(url: URL(string: "http://127.0.0.1:\(u.port)/target")!)) }
        #expect(u.requests.count == 2)
    }
}
#endif
