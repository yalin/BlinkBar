import Foundation

/// Owns the signed-in session: sign-in, token refresh and storage.
public actor BlinkAuth {
    public enum SignInResult: Equatable, Sendable {
        case signedIn
        case needsCode
    }

    private static let refreshMargin: TimeInterval = 5 * 60

    private let store: any CredentialStore
    private let oauth: OAuthClient
    private let http: HTTPClient
    private var loaded: StoredCredentials?
    private var pending: OAuthClient.Pending?
    private var refreshTask: Task<BlinkSession, any Error>?

    public init(store: any CredentialStore) {
        self.init(store: store, makeHTTP: { HTTPClient() })
    }

    init(store: any CredentialStore, makeHTTP: @escaping @Sendable () -> HTTPClient) {
        self.store = store
        oauth = OAuthClient(makeHTTP: makeHTTP)
        http = makeHTTP()
    }

    public func isSignedIn() throws -> Bool {
        try credentials().session != nil
    }

    // MARK: - Sign-in

    /// Makes exactly one login attempt. The password is not kept.
    public func signIn(email: String, password: String) async throws -> SignInResult {
        pending = nil
        let hardwareID = try credentials().hardwareID
        switch try await oauth.signIn(email: email, password: password, hardwareID: hardwareID) {
        case .signedIn(let tokens):
            try await adopt(tokens)
            return .signedIn
        case .needsCode(let pending):
            self.pending = pending
            return .needsCode
        }
    }

    /// Completes a sign-in. After `.invalidCode` the user may enter another one.
    public func submit(code: String) async throws {
        guard let pending else { throw BlinkError.notSignedIn }
        let tokens = try await oauth.submit(code: code, for: pending)
        self.pending = nil
        try await adopt(tokens)
    }

    /// Forgets the tokens but keeps the hardware ID of this install.
    public func signOut() throws {
        refreshTask?.cancel()
        refreshTask = nil
        pending = nil
        var credentials = try credentials()
        credentials.session = nil
        try save(credentials)
    }

    // MARK: - Session

    /// Returns a usable session and refreshes it first when it is about to expire.
    func session() async throws -> BlinkSession {
        guard let session = try credentials().session else { throw BlinkError.notSignedIn }
        if session.expiresAt.timeIntervalSinceNow > Self.refreshMargin { return session }
        return try await refresh(session)
    }

    /// Called when Blink answered 401 although the token looked valid.
    func sessionAfterRejection(of rejected: BlinkSession) async throws -> BlinkSession {
        guard let session = try credentials().session else { throw BlinkError.notSignedIn }
        if session.accessToken != rejected.accessToken { return session }
        return try await refresh(session)
    }

    /// Refreshes once, however many callers wait: refresh tokens can rotate, so
    /// two parallel refreshes could sign the user out.
    private func refresh(_ session: BlinkSession) async throws -> BlinkSession {
        if let refreshTask { return try await refreshTask.value }
        let hardwareID = try credentials().hardwareID
        let task = Task {
            let tokens = try await oauth.refresh(session.refreshToken, hardwareID: hardwareID)
            // The user may have signed out in the meantime.
            guard !Task.isCancelled, var credentials = try? self.credentials(),
                credentials.session == session
            else { throw BlinkError.notSignedIn }
            var updated = session
            updated.accessToken = tokens.accessToken
            updated.refreshToken = tokens.refreshToken
            updated.expiresAt = tokens.expiresAt
            credentials.session = updated
            try self.save(credentials)
            return updated
        }
        refreshTask = task
        defer { if refreshTask == task { refreshTask = nil } }
        return try await task.value
    }

    /// Looks up the account's region, then stores the new session.
    private func adopt(_ tokens: OAuthClient.Tokens) async throws {
        struct Tier: Decodable {
            let tier: String
            let account_id: Int
        }
        var request = URLRequest(
            url: URL(string: "https://rest-prod.immedia-semi.com/api/v1/users/tier_info")!
        )
        request.setValue("Bearer \(tokens.accessToken)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await http.send(request)
        // The region becomes part of a host name that receives the token.
        guard response.statusCode == 200,
            let tier = try? JSONDecoder().decode(Tier.self, from: data),
            tier.tier.wholeMatch(of: /[a-z0-9]+/) != nil
        else { throw BlinkError.signInFailed(status: response.statusCode) }

        var credentials = try credentials()
        credentials.session = BlinkSession(
            accessToken: tokens.accessToken,
            refreshToken: tokens.refreshToken,
            expiresAt: tokens.expiresAt,
            accountID: tier.account_id,
            region: tier.tier
        )
        try save(credentials)
    }

    // MARK: - Storage

    private func credentials() throws -> StoredCredentials {
        if let loaded { return loaded }
        if let stored = try store.load() {
            loaded = stored
            return stored
        }
        let new = StoredCredentials.new()
        try save(new)
        return new
    }

    private func save(_ credentials: StoredCredentials) throws {
        loaded = credentials  // Keep rotated tokens usable even if saving fails.
        try store.save(credentials)
    }
}
