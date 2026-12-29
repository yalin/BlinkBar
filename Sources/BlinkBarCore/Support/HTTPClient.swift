import Foundation

/// A thin wrapper around `URLSession` that maps failures and honours HTTP 429.
struct HTTPClient: Sendable {
    let session: URLSession
    let rateLimit: RateLimitGate

    /// Each client gets its own in-memory cookies and no cache on disk.
    init(configuration: URLSessionConfiguration = .ephemeral, rateLimit: RateLimitGate = .shared) {
        configuration.timeoutIntervalForRequest = 15
        configuration.waitsForConnectivity = false
        configuration.urlCache = nil
        session = URLSession(configuration: configuration)
        self.rateLimit = rateLimit
    }

    func send(_ request: URLRequest, followRedirects: Bool = true) async throws -> (Data, HTTPURLResponse) {
        try await rateLimit.check()
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(
                for: request,
                delegate: followRedirects ? nil : RedirectBlocker()
            )
        } catch let error as URLError {
            switch error.code {
            case .cancelled: throw CancellationError()
            case .notConnectedToInternet, .dataNotAllowed: throw BlinkError.offline
            default: throw BlinkError.network
            }
        }
        guard let http = response as? HTTPURLResponse else {
            throw BlinkError.unexpectedResponse(status: 0)
        }
        if http.statusCode == 429 {
            await rateLimit.block(retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
            throw BlinkError.rateLimited
        }
        return (data, http)
    }
}

/// Refuses requests locally until the pause requested by an HTTP 429 is over.
actor RateLimitGate {
    static let shared = RateLimitGate()

    private var blockedUntil = Date.distantPast

    func check() throws {
        if Date.now < blockedUntil { throw BlinkError.rateLimited }
    }

    func block(retryAfter: String?) {
        let seconds = retryAfter.flatMap(TimeInterval.init) ?? 60
        blockedUntil = Date.now.addingTimeInterval(min(max(seconds, 1), 3600))
    }
}

private final class RedirectBlocker: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}

/// Encodes `application/x-www-form-urlencoded` values, including `+` and `&`.
func formEncode(_ fields: KeyValuePairs<String, String>) -> String {
    let allowed = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )
    func escape(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }
    return fields.map { "\(escape($0.key))=\(escape($0.value))" }.joined(separator: "&")
}
