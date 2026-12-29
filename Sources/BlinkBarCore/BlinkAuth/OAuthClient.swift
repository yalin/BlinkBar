import CryptoKit
import Foundation

/// Blink's hosted OAuth 2.0 + PKCE sign-in.
///
/// The flow and its constants follow blinkpy (MIT, Kevin Fronczak):
/// https://github.com/fronzbot/blinkpy
struct OAuthClient: Sendable {
    struct Tokens: Equatable, Sendable {
        var accessToken: String
        var refreshToken: String
        var expiresAt: Date
    }

    /// A sign-in that waits for its verification code. Never persisted.
    struct Pending: Sendable {
        fileprivate let http: HTTPClient
        fileprivate let csrfToken: String
        fileprivate let verifier: String
        fileprivate let hardwareID: String
    }

    enum Step: Sendable {
        case signedIn(Tokens)
        case needsCode(Pending)
    }

    private static let base = "https://api.oauth.blink.com"
    private static let authorizeURL = "\(base)/oauth/v2/authorize"
    private static let signInURL = "\(base)/oauth/v2/signin"
    private static let verifyURL = "\(base)/oauth/v2/2fa/verify"
    private static let tokenURL = "\(base)/oauth/token"
    private static let clientID = "ios"
    private static let scope = "client"
    private static let redirectURI = "immedia-blink://applinks.blink.com/signin/callback"
    private static let browserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 "
        + "(KHTML, like Gecko) Version/26.1 Mobile/15E148 Safari/604.1"
    private static let tokenAgent = "Blink/2511191620 CFNetwork/3860.200.71 Darwin/25.1.0"

    /// Creates a client with an empty cookie jar for each sign-in.
    let makeHTTP: @Sendable () -> HTTPClient

    // MARK: - Sign-in

    func signIn(email: String, password: String, hardwareID: String) async throws -> Step {
        let http = makeHTTP()
        let verifier = Self.randomVerifier()

        var components = URLComponents(string: Self.authorizeURL)!
        components.queryItems = [
            .init(name: "app_brand", value: "blink"),
            .init(name: "app_version", value: "50.1"),
            .init(name: "client_id", value: Self.clientID),
            .init(name: "code_challenge", value: Self.challenge(for: verifier)),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "device_brand", value: "Apple"),
            .init(name: "device_model", value: "iPhone16,1"),
            .init(name: "device_os_version", value: "26.1"),
            .init(name: "hardware_id", value: hardwareID),
            .init(name: "redirect_uri", value: Self.redirectURI),
            .init(name: "response_type", value: "code"),
            .init(name: "scope", value: Self.scope),
        ]
        _ = try await page(components.url!, http: http)
        let html = try await page(URL(string: Self.signInURL)!, http: http)
        guard let csrfToken = Self.csrfToken(in: html) else {
            throw BlinkError.signInFailed(status: 200)
        }

        let request = Self.formRequest(
            Self.signInURL,
            ["username": email, "password": password, "csrf-token": csrfToken]
        )
        let (data, response) = try await http.send(request, followRedirects: false)
        let pending = Pending(
            http: http, csrfToken: csrfToken, verifier: verifier, hardwareID: hardwareID
        )
        switch response.statusCode {
        case 300..<400:
            return .signedIn(try await finish(pending))
        case 412:
            return .needsCode(pending)
        case 202 where Self.asksForCode(data):
            return .needsCode(pending)
        case 400, 401, 403:
            throw BlinkError.invalidCredentials
        default:
            throw BlinkError.signInFailed(status: response.statusCode)
        }
    }

    func submit(code: String, for pending: Pending) async throws -> Tokens {
        let request = Self.formRequest(
            Self.verifyURL,
            ["2fa_code": code, "csrf-token": pending.csrfToken, "remember_me": "false"]
        )
        let (data, response) = try await pending.http.send(request)
        if (400..<500).contains(response.statusCode) { throw BlinkError.invalidCode }
        struct Result: Decodable { let status: String? }
        guard response.statusCode == 201,
            (try? JSONDecoder().decode(Result.self, from: data))?.status == "auth-completed"
        else { throw BlinkError.signInFailed(status: response.statusCode) }
        return try await finish(pending)
    }

    /// Fetches the authorization code from the redirect and trades it for tokens.
    private func finish(_ pending: Pending) async throws -> Tokens {
        var request = URLRequest(url: URL(string: Self.authorizeURL)!)
        request.setValue(Self.browserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(Self.signInURL, forHTTPHeaderField: "Referer")
        let (_, response) = try await pending.http.send(request, followRedirects: false)
        guard let location = response.value(forHTTPHeaderField: "Location"),
            let code = URLComponents(string: location)?
                .queryItems?.first(where: { $0.name == "code" })?.value
        else { throw BlinkError.signInFailed(status: response.statusCode) }

        let (data, tokenResponse) = try await requestTokens(
            [
                "app_brand": "blink",
                "client_id": Self.clientID,
                "code": code,
                "code_verifier": pending.verifier,
                "grant_type": "authorization_code",
                "hardware_id": pending.hardwareID,
                "redirect_uri": Self.redirectURI,
                "scope": Self.scope,
            ],
            http: pending.http
        )
        guard tokenResponse.statusCode == 200, let tokens = Self.tokens(from: data, previous: nil) else {
            throw BlinkError.signInFailed(status: tokenResponse.statusCode)
        }
        return tokens
    }

    // MARK: - Refresh

    func refresh(_ refreshToken: String, hardwareID: String) async throws -> Tokens {
        let (data, response) = try await requestTokens(
            [
                "grant_type": "refresh_token",
                "refresh_token": refreshToken,
                "client_id": Self.clientID,
                "scope": Self.scope,
                "hardware_id": hardwareID,
            ],
            http: makeHTTP()
        )
        switch response.statusCode {
        case 200:
            guard let tokens = Self.tokens(from: data, previous: refreshToken) else {
                throw BlinkError.unexpectedResponse(status: 200)
            }
            return tokens
        case 400, 401, 403:
            throw BlinkError.sessionExpired
        default:
            throw BlinkError.unexpectedResponse(status: response.statusCode)
        }
    }

    // MARK: - Helpers

    private func page(_ url: URL, http: HTTPClient) async throws -> String {
        var request = URLRequest(url: url)
        request.setValue(Self.browserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(
            "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            forHTTPHeaderField: "Accept"
        )
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        let (data, response) = try await http.send(request)
        guard response.statusCode == 200 else {
            throw BlinkError.signInFailed(status: response.statusCode)
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func requestTokens(
        _ fields: KeyValuePairs<String, String>, http: HTTPClient
    ) async throws -> (Data, HTTPURLResponse) {
        var request = Self.formRequest(Self.tokenURL, fields)
        request.setValue(Self.tokenAgent, forHTTPHeaderField: "User-Agent")
        return try await http.send(request)
    }

    private static func formRequest(_ url: String, _ fields: KeyValuePairs<String, String>) -> URLRequest {
        var request = URLRequest(url: URL(string: url)!)
        request.httpMethod = "POST"
        request.httpBody = Data(formEncode(fields).utf8)
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue(browserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(base, forHTTPHeaderField: "Origin")
        request.setValue(signInURL, forHTTPHeaderField: "Referer")
        return request
    }

    private static func asksForCode(_ data: Data) -> Bool {
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        return ["tsv_state", "tsv_methods", "next_time_in_secs"].contains { body[$0] != nil }
    }

    private static func tokens(from data: Data, previous: String?) -> Tokens? {
        struct Response: Decodable {
            let access_token: String
            let refresh_token: String?
            let expires_in: Double?
        }
        guard let response = try? JSONDecoder().decode(Response.self, from: data),
            let refreshToken = response.refresh_token ?? previous
        else { return nil }
        return Tokens(
            accessToken: response.access_token,
            refreshToken: refreshToken,
            expiresAt: Date.now.addingTimeInterval(response.expires_in ?? 3600)
        )
    }

    /// Reads the token from `<script id="oauth-args" type="application/json">`.
    static func csrfToken(in html: String) -> String? {
        let pattern = /<script[^>]*\bid="oauth-args"[^>]*>(.*?)<\/script>/.dotMatchesNewlines()
        guard let match = html.firstMatch(of: pattern),
            let json = try? JSONSerialization.jsonObject(with: Data(match.1.utf8)) as? [String: Any]
        else { return nil }
        return json["csrf-token"] as? String
    }

    private static func randomVerifier() -> String {
        SymmetricKey(size: .bits256).withUnsafeBytes { base64URL(Data($0)) }
    }

    static func challenge(for verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacing("+", with: "-")
            .replacing("/", with: "_")
            .replacing("=", with: "")
    }
}
