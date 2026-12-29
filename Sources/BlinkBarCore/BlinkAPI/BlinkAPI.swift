import Foundation

/// Opening and ending live views. A protocol so tests can replace Blink.
protocol LiveViewService: Sendable {
    func startLiveView(_ camera: Camera) async throws -> LiveViewSession
    func isFinished(_ session: LiveViewSession) async throws -> Bool
    /// Returns whether Blink confirms that the live view is over.
    func endLiveView(_ session: LiveViewSession) async -> Bool
}

/// Blink's REST API, limited to what this app needs.
///
/// Endpoints follow blinkpy (MIT) and ha-blink-plus (Apache-2.0).
public struct BlinkAPI: LiveViewService {
    private let auth: BlinkAuth
    private let http: HTTPClient

    public init(auth: BlinkAuth) {
        self.init(auth: auth, http: HTTPClient())
    }

    init(auth: BlinkAuth, http: HTTPClient) {
        self.auth = auth
        self.http = http
    }

    /// Reads the camera list. This does not wake any camera.
    public func cameras() async throws -> [Camera] {
        let (data, status) = try await send("GET") { "/api/v3/accounts/\($0)/homescreen" }
        guard status == 200, let home = try? JSONDecoder().decode(HomeScreen.self, from: data) else {
            throw BlinkError.unexpectedResponse(status: status)
        }
        return home.cameras
    }

    /// Downloads the camera's last still image. This does not wake the camera.
    public func thumbnail(of camera: Camera) async throws -> Data? {
        // The request carries the access token, so it must stay on Blink's host.
        guard var path = camera.thumbnailPath, path.hasPrefix("/"), !path.hasPrefix("//") else {
            return nil
        }
        if !path.contains("?ts="), !path.hasSuffix(".jpg") { path += ".jpg" }
        let (data, status) = try await send("GET") { [path] _ in path }
        return status == 200 ? data : nil
    }

    // MARK: - Live view

    func startLiveView(_ camera: Camera) async throws -> LiveViewSession {
        struct Response: Decodable {
            let server: String?
            let liveview_token: String?
            let command_id: Int?
            let polling_interval: Int?
        }
        let id = camera.id
        let body = Data(#"{"intent":"liveview","motion_event_start_time":null}"#.utf8)
        let (data, status) = try await send("POST", body: body) { account in
            let (version, family) =
                switch id.kind {
                case .standard: ("v6", "cameras")
                case .mini: ("v2", "owls")
                case .doorbell: ("v2", "doorbells")
                }
            return "/api/\(version)/accounts/\(account)/networks/\(id.networkID)"
                + "/\(family)/\(id.cameraID)/liveview"
        }
        switch status {
        case 200..<300: break
        case 409: throw BlinkError.cameraBusy
        case 404: throw BlinkError.cameraUnavailable
        default: throw BlinkError.unexpectedResponse(status: status)
        }
        guard let response = try? JSONDecoder().decode(Response.self, from: data) else {
            throw BlinkError.unexpectedResponse(status: status)
        }
        guard let server = response.server,
            let relay = RelayEndpoint(
                server: server,
                token: response.liveview_token ?? "",
                cameraSerial: camera.serial
            )
        else {
            // Blink opened something we cannot play: do not leave it running.
            if let command = response.command_id {
                _ = await endCommand(command, network: id.networkID)
            }
            throw response.server == nil ? BlinkError.cameraUnavailable : .unsupportedStream
        }
        return LiveViewSession(
            relay: relay,
            networkID: id.networkID,
            commandID: response.command_id,
            pollingInterval: .seconds(max(response.polling_interval ?? 15, 5))
        )
    }

    func isFinished(_ session: LiveViewSession) async throws -> Bool {
        guard let command = session.commandID else { return false }
        return try await isFinished(command, network: session.networkID)
    }

    func endLiveView(_ session: LiveViewSession) async -> Bool {
        guard let command = session.commandID else { return false }
        return await endCommand(command, network: session.networkID)
    }

    /// The relay's STOP normally ends the command, and Blink then answers 404 to
    /// "done". So ask first, and only send "done" when it is still running.
    private func endCommand(_ command: Int, network: Int) async -> Bool {
        if (try? await isFinished(command, network: network)) == true { return true }
        let paths: [@Sendable (Int) -> String] = [
            { _ in "/network/\(network)/command/\(command)/done/" },
            { "/api/v1/accounts/\($0)/networks/\(network)/commands/\(command)/done" },
        ]
        for path in paths {
            let result = try? await send("POST", body: Data("{}".utf8), path: path)
            if let result, (200..<300).contains(result.1) { break }
        }
        return (try? await isFinished(command, network: network)) == true
    }

    private func isFinished(_ command: Int, network: Int) async throws -> Bool {
        struct Status: Decodable {
            struct Command: Decodable {
                let id: Int?
                let state_condition: String?
            }
            let complete: Bool?
            let commands: [Command]?
        }
        let (data, status) = try await send("GET") { _ in "/network/\(network)/command/\(command)" }
        guard status == 200, let result = try? JSONDecoder().decode(Status.self, from: data) else {
            throw BlinkError.unexpectedResponse(status: status)
        }
        if let state = result.commands?.first(where: { $0.id == command })?.state_condition {
            return state != "new" && state != "running"
        }
        return result.complete ?? false
    }

    // MARK: - Transport

    /// Sends an authorized request. A 401 leads to one token refresh and one retry.
    private func send(
        _ method: String,
        body: Data? = nil,
        path: @Sendable (_ accountID: Int) -> String
    ) async throws -> (Data, Int) {
        func attempt(_ session: BlinkSession) async throws -> (Data, Int) {
            let host = "https://rest-\(session.region).immedia-semi.com"
            guard let url = URL(string: host + path(session.accountID)) else {
                throw BlinkError.unexpectedResponse(status: 0)
            }
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(session.accessToken)", forHTTPHeaderField: "Authorization")
            let (data, response) = try await http.send(request)
            return (data, response.statusCode)
        }
        let session = try await auth.session()
        let result = try await attempt(session)
        guard result.1 == 401 else { return result }
        let retried = try await attempt(await auth.sessionAfterRejection(of: session))
        if retried.1 == 401 { throw BlinkError.sessionExpired }
        return retried
    }
}
