import Foundation
import Testing

@testable import BlinkBarCore

private let page = #"<html><script id="oauth-args" type="application/json">{"csrf-token": "CSRF"}</script>"#
private let tokens = #"{"access_token":"NEW","refresh_token":"ROTATED","expires_in":14400}"#

/// Behaves like Blink's sign-in. The right code is 123456.
private func signInServer(signIn: StubServer.Reply, region: String = "u001") -> StubServer {
    StubServer { request in
        switch request.line {
        case "GET /oauth/v2/authorize" where request.url.query?.contains("code_challenge") == true:
            return .init(body: page)
        case "GET /oauth/v2/authorize":
            return .init(status: 302, headers: ["Location": "immedia-blink://applinks.blink.com/cb?code=CODE"])
        case "GET /oauth/v2/signin":
            return .init(body: page)
        case "POST /oauth/v2/signin":
            return signIn
        case "POST /oauth/v2/2fa/verify":
            return request.body.contains("2fa_code=123456")
                ? .init(status: 201, body: #"{"status":"auth-completed"}"#) : .init(status: 401)
        case "POST /oauth/token":
            return .init(body: tokens)
        case "GET /api/v1/users/tier_info":
            return .init(body: #"{"tier":"\#(region)","account_id":42}"#)
        default:
            return .init(status: 404)
        }
    }
}

private func makeAuth(_ server: StubServer, _ store: MemoryStore) -> BlinkAuth {
    BlinkAuth(store: store, makeHTTP: { server.makeHTTP() })
}

@Suite struct BlinkAuthTests {
    @Test func signsInWithACode() async throws {
        let server = signInServer(signIn: .init(status: 202, body: #"{"tsv_state":"sent"}"#))
        let store = MemoryStore()
        let auth = makeAuth(server, store)

        #expect(try await auth.signIn(email: "a+b@example.com", password: "p&w=%+") == .needsCode)
        let hardwareID = try #require(store.load()?.hardwareID)
        #expect(UUID(uuidString: hardwareID) != nil)

        // A typo does not start a new login.
        await #expect(throws: BlinkError.invalidCode) { try await auth.submit(code: "000000") }
        try await auth.submit(code: "123456")

        let session = try #require(store.load()?.session)
        #expect(session.accessToken == "NEW")
        #expect(session.refreshToken == "ROTATED")
        #expect(session.accountID == 42)
        #expect(session.region == "u001")
        #expect(store.load()?.hardwareID == hardwareID)

        let logins = server.requests.filter { $0.line == "POST /oauth/v2/signin" }
        #expect(logins.map(\.body) == ["username=a%2Bb%40example.com&password=p%26w%3D%25%2B&csrf-token=CSRF"])
        let exchange = try #require(server.requests.first { $0.line == "POST /oauth/token" })
        #expect(exchange.body.contains("code=CODE"))
        #expect(exchange.body.contains("hardware_id=\(hardwareID)"))
    }

    @Test func signsInWithoutACode() async throws {
        let server = signInServer(signIn: .init(status: 302, headers: ["Location": "/next"]))
        let auth = makeAuth(server, MemoryStore())
        #expect(try await auth.signIn(email: "a", password: "b") == .signedIn)
        #expect(try await auth.isSignedIn())
    }

    @Test(arguments: [(401, BlinkError.invalidCredentials), (406, .signInFailed(status: 406)), (429, .rateLimited)])
    func failedLoginIsNotRepeated(status: Int, error: BlinkError) async throws {
        let server = signInServer(signIn: .init(status: status))
        let auth = makeAuth(server, MemoryStore())
        await #expect(throws: error) { try await auth.signIn(email: "a", password: "b") }
        #expect(server.requests.filter { $0.line == "POST /oauth/v2/signin" }.count == 1)
        #expect(try await !auth.isSignedIn())
    }

    @Test func rejectsARegionThatIsNotAHostLabel() async throws {
        let server = signInServer(signIn: .init(status: 302), region: "x.evil.example/")
        let auth = makeAuth(server, MemoryStore())
        await #expect(throws: BlinkError.self) { try await auth.signIn(email: "a", password: "b") }
        #expect(try await !auth.isSignedIn())
    }

    @Test func parallelCallersShareOneRefresh() async throws {
        let server = StubServer { _ in .init(body: tokens) }
        let store = MemoryStore.signedIn(expiresIn: 10)
        let auth = makeAuth(server, store)
        try await withThrowingTaskGroup(of: BlinkSession.self) { group in
            for _ in 0..<5 { group.addTask { try await auth.session() } }
            for try await session in group { #expect(session.accessToken == "NEW") }
        }
        #expect(server.requests.count == 1)
        #expect(store.load()?.session?.refreshToken == "ROTATED")
    }

    @Test func refreshKeepsTheTokenIfBlinkSendsNoNewOne() async throws {
        let server = StubServer { _ in .init(body: #"{"access_token":"NEW"}"#) }
        let store = MemoryStore.signedIn(expiresIn: 10)
        _ = try await makeAuth(server, store).session()
        #expect(store.load()?.session?.refreshToken == "REFRESH")
    }

    @Test func signOutForgetsTokensButKeepsTheHardwareID() async throws {
        let store = MemoryStore.signedIn()
        let auth = makeAuth(StubServer { _ in .init() }, store)
        try await auth.signOut()
        #expect(store.load() == StoredCredentials(hardwareID: "HARDWARE", session: nil))
        await #expect(throws: BlinkError.notSignedIn) { try await auth.session() }
    }

    @Test func neverPrintsTokens() throws {
        let credentials = try #require(MemoryStore.signedIn().load())
        for text in ["\(credentials)", String(reflecting: credentials), "\(credentials.session!)"] {
            #expect(!text.contains("OLD") && !text.contains("REFRESH"))
        }
    }

    @Test func pkceChallengeMatchesTheRFC() {
        #expect(
            OAuthClient.challenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
                == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
        )
    }
}
