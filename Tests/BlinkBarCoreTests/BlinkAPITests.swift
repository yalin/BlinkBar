import Foundation
import Testing

@testable import BlinkBarCore

private func makeAPI(_ server: StubServer, store: MemoryStore = .signedIn()) -> BlinkAPI {
    let auth = BlinkAuth(store: store, makeHTTP: { server.makeHTTP() })
    return BlinkAPI(auth: auth, http: server.makeHTTP())
}

private func camera(_ kind: Camera.Kind) -> Camera {
    Camera(id: .init(kind: kind, networkID: 7, cameraID: 9), name: "C", model: "m", isOnline: true, serial: "S")
}

private let liveView = #"{"server":"immis://192.0.2.1:443/CONN__IMDS_S?client_id=3","liveview_token":"T","command_id":5,"polling_interval":15}"#

@Suite struct BlinkAPITests {
    @Test func listsCamerasAndSkipsBrokenOnes() async throws {
        let server = StubServer { _ in
            .init(
                body: """
                    {"cameras":[{"id":1,"network_id":7,"name":"Yard","type":"catalina","status":"done","serial":"A"}],
                     "owls":[{"id":2,"network_id":7,"name":"Room","type":"owl","status":"offline"},{"name":"broken"},
                             {"id":3,"network_id":7,"name":"Room","type":"chickadee","status":"online"}],
                     "doorbells":[{"id":2,"network_id":7,"name":"Door","type":"lotus","status":"done"}]}
                    """
            )
        }
        let cameras = try await makeAPI(server).cameras()
        #expect(cameras.map(\.name) == ["Yard", "Room", "Room", "Door"])
        #expect(cameras.map(\.isOnline) == [true, false, true, true])
        #expect(Set(cameras.map(\.id)).count == 4)
        let request = try #require(server.requests.first)
        #expect(request.url.absoluteString == "https://rest-u001.immedia-semi.com/api/v3/accounts/42/homescreen")
        #expect(request.headers["Authorization"] == "Bearer OLD")
    }

    @Test(arguments: [
        ("/media/a/b.jpg?ts=1&ext=", "/media/a/b.jpg?ts=1&ext="), ("/media/a/b", "/media/a/b.jpg"),
        ("https://evil.example/x", nil), ("//evil.example/x", nil), ("@evil.example/x", nil), (nil, nil),
    ] as [(String?, String?)])
    func thumbnailsStayOnBlinksHost(path: String?, expected: String?) async throws {
        let server = StubServer { _ in .init(body: "JPEG") }
        var camera = camera(.mini)
        camera.thumbnailPath = path
        let data = try await makeAPI(server).thumbnail(of: camera)
        #expect(data == expected.map { _ in Data("JPEG".utf8) })
        #expect(
            server.requests.map(\.url.absoluteString)
                == [expected].compactMap { $0 }.map { "https://rest-u001.immedia-semi.com" + $0 }
        )
    }

    @Test(arguments: [
        (Camera.Kind.standard, "/api/v6/accounts/42/networks/7/cameras/9/liveview"),
        (.mini, "/api/v2/accounts/42/networks/7/owls/9/liveview"),
        (.doorbell, "/api/v2/accounts/42/networks/7/doorbells/9/liveview"),
    ])
    func usesTheEndpointOfTheCameraType(kind: Camera.Kind, path: String) async throws {
        let server = StubServer { _ in .init(body: liveView) }
        let session = try await makeAPI(server).startLiveView(camera(kind))
        #expect(server.requests.map(\.line) == ["POST \(path)"])
        #expect(session.commandID == 5)
        #expect(session.relay.clientID == 3)
        #expect(session.pollingInterval == .seconds(15))
    }

    @Test(arguments: [(409, BlinkError.cameraBusy), (404, .cameraUnavailable), (500, .unexpectedResponse(status: 500))])
    func mapsLiveViewErrors(status: Int, error: BlinkError) async {
        let server = StubServer { _ in .init(status: status) }
        await #expect(throws: error) { try await makeAPI(server).startLiveView(camera(.mini)) }
        #expect(server.requests.count == 1)
    }

    @Test func endsASessionItCannotPlay() async {
        let server = StubServer { request in
            request.method == "GET"
                ? .init(body: #"{"complete":true}"#)
                : .init(body: #"{"server":"rtsps://host/x","command_id":5}"#)
        }
        await #expect(throws: BlinkError.unsupportedStream) {
            try await makeAPI(server).startLiveView(camera(.mini))
        }
        #expect(server.requests.last?.line == "GET /network/7/command/5")
    }

    @Test func refreshesOnceAfterA401() async throws {
        let server = StubServer { request in
            if request.line == "POST /oauth/token" { return .init(body: #"{"access_token":"NEW"}"#) }
            return request.headers["Authorization"] == "Bearer NEW" ? .init() : .init(status: 401)
        }
        #expect(try await makeAPI(server).cameras().isEmpty)
        #expect(server.requests.count == 3)
    }

    @Test func persistent401MeansTheSessionExpired() async {
        let server = StubServer { request in
            request.line == "POST /oauth/token" ? .init(body: #"{"access_token":"NEW"}"#) : .init(status: 401)
        }
        await #expect(throws: BlinkError.sessionExpired) { try await makeAPI(server).cameras() }
        #expect(server.requests.count == 3)
    }

    @Test func pausesAfterA429() async {
        let server = StubServer { _ in .init(status: 429, headers: ["Retry-After": "30"]) }
        let api = makeAPI(server)
        await #expect(throws: BlinkError.rateLimited) { try await api.cameras() }
        await #expect(throws: BlinkError.rateLimited) { try await api.cameras() }
        #expect(server.requests.count == 1)
    }
}

@Suite struct EndLiveViewTests {
    private func session() -> LiveViewSession {
        LiveViewSession(
            relay: RelayEndpoint(server: "immis://h/C", token: "T", cameraSerial: "S")!,
            networkID: 7, commandID: 5, pollingInterval: .seconds(15)
        )
    }

    private func status(_ state: String) -> StubServer.Reply {
        .init(body: #"{"commands":[{"id":5,"state_condition":"\#(state)"}]}"#)
    }

    @Test func onlyChecksWhenStopWasEnough() async {
        let server = StubServer { _ in status("done") }
        #expect(await makeAPI(server).endLiveView(session()))
        #expect(server.requests.map(\.line) == ["GET /network/7/command/5"])
    }

    @Test func sendsDoneWhileStillRunning() async {
        let server = StubServer { request in
            request.method == "GET" ? status("running") : .init(status: 404)
        }
        #expect(await !makeAPI(server).endLiveView(session()))
        #expect(
            server.requests.map(\.line) == [
                "GET /network/7/command/5",
                "POST /network/7/command/5/done",
                "POST /api/v1/accounts/42/networks/7/commands/5/done",
                "GET /network/7/command/5",
            ]
        )
    }
}
