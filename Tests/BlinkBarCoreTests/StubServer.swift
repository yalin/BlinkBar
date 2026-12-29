import Foundation
import os

@testable import BlinkBarCore

/// Answers `URLSession` requests inside the test process.
final class StubServer: Sendable {
    struct Request: Sendable {
        let method: String
        let url: URL
        let headers: [String: String]
        let body: String
        var line: String { "\(method) \(url.path)" }
    }

    struct Reply: Sendable {
        var status = 200
        var headers: [String: String] = [:]
        var body = "{}"
    }

    typealias Handler = @Sendable (Request) -> Reply

    private static let servers = OSAllocatedUnfairLock<[String: StubServer]>(initialState: [:])
    private let id = UUID().uuidString
    private let handler: Handler
    private let log = OSAllocatedUnfairLock<[Request]>(initialState: [])
    let rateLimit = RateLimitGate()

    var requests: [Request] { log.withLock { $0 } }

    init(_ handler: @escaping Handler) {
        self.handler = handler
        Self.servers.withLock { $0[id] = self }
    }

    func makeHTTP() -> HTTPClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Stub": id]
        return HTTPClient(configuration: configuration, rateLimit: rateLimit)
    }

    fileprivate static func answer(_ request: URLRequest) -> Reply {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let count = stream.read(&buffer, maxLength: 4096), count > 0 {
                body.append(contentsOf: buffer[..<count])
            }
        }
        let headers = request.allHTTPHeaderFields ?? [:]
        let server = servers.withLock { $0[headers["X-Stub"] ?? ""] }!
        let received = Request(
            method: request.httpMethod ?? "", url: request.url!, headers: headers,
            body: String(decoding: body, as: UTF8.self)
        )
        server.log.withLock { $0.append(received) }
        return server.handler(received)
    }
}

private final class StubProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let reply = StubServer.answer(request)
        let response = HTTPURLResponse(
            url: request.url!, statusCode: reply.status, httpVersion: nil, headerFields: reply.headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class MemoryStore: CredentialStore {
    private let content: OSAllocatedUnfairLock<StoredCredentials?>

    init(_ credentials: StoredCredentials? = nil) {
        content = OSAllocatedUnfairLock(initialState: credentials)
    }

    func load() -> StoredCredentials? { content.withLock { $0 } }
    func save(_ credentials: StoredCredentials) { content.withLock { $0 = credentials } }

    static func signedIn(expiresIn: TimeInterval = 3600) -> MemoryStore {
        MemoryStore(
            StoredCredentials(
                hardwareID: "HARDWARE",
                session: BlinkSession(
                    accessToken: "OLD", refreshToken: "REFRESH",
                    expiresAt: .now.addingTimeInterval(expiresIn), accountID: 42, region: "u001"
                )
            )
        )
    }
}
