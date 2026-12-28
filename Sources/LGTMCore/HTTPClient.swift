import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The one way to the network. Follows no redirect, because that would receive the token or code as well.
struct HTTPClient: Sendable {
    static let sizeLimit = 8 << 20
    private let owner: Owner?
    var session: URLSession? { owner?.session }
    /// Instead of a network. Only for `CaseFile`.
    private let prepared: (@Sendable (URLRequest) async throws -> (HTTPURLResponse, Data))?

    /// A `URLSession` holds on to its delegate until someone ends it. Running requests may still finish.
    ///
    /// On Linux it stays forever. Swift's library there can crash when a session goes away while a connection is still open
    /// ("_MultiHandle deallocated with non-zero retain count", seen with 6.4.4). So do not create one for every look.
    private final class Owner: Sendable {
        let session: URLSession
        #if os(Linux)
        init(_ s: URLSession) { session = s; _ = Unmanaged.passRetained(s) }
        #else
        init(_ s: URLSession) { session = s }
        deinit { session.finishTasksAndInvalidate() }
        #endif
    }

    init(_ configuration: URLSessionConfiguration, timeout: TimeInterval = 15) {
        configuration.timeoutIntervalForRequest = timeout
        // Keep nothing: An old client ID or an old state of the checks would be worse than one more request.
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        owner = Owner(URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil))
        prepared = nil
    }
    init(prepared: @escaping @Sendable (URLRequest) async throws -> (HTTPURLResponse, Data)) { owner = nil; self.prepared = prepared }

    func fetch(_ request: URLRequest) async throws -> (HTTPURLResponse, Data) {
        if let prepared { return try await prepared(request) }
        guard let session else { throw FetchError.noResponse }
        var request = request
        // Otherwise iOS sends the language of the iPhone. If Gitea ever translated its texts, the app would no longer recognize them.
        request.setValue("en", forHTTPHeaderField: "Accept-Language")
        #if os(Linux)
        // There is no `bytes` on Linux, so the limit only takes effect after loading.
        let (data, response) = try await session.data(for: request)
        guard let h = response as? HTTPURLResponse else { throw FetchError.noResponse }
        guard data.count <= Self.sizeLimit else { throw FetchError.tooLarge }
        return (h, data)
        #else
        let (bytes, response) = try await session.bytes(for: request)
        guard let h = response as? HTTPURLResponse else { throw FetchError.noResponse }
        var data = Data()
        for try await b in bytes {
            data.append(b)
            if data.count > Self.sizeLimit { throw FetchError.tooLarge }
        }
        return (h, data)
        #endif
    }
}

extension URLError {
    /// Nothing was sent for certain. With every other error, a request may have done its work.
    var neverArrived: Bool {
        [.cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .notConnectedToInternet, .secureConnectionFailed, .serverCertificateUntrusted].contains(code)
    }
}

final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse,
                    newRequest: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
}
