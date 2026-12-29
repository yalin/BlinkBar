import Foundation

/// A live view that Blink has opened. It must always be ended again.
struct LiveViewSession: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let relay: RelayEndpoint
    let networkID: Int
    let commandID: Int?
    let pollingInterval: Duration

    var description: String { "LiveViewSession(redacted)" }
    var debugDescription: String { description }
}

/// Where and how to connect to the video relay, parsed from
/// `immis://host:443/<connection>__IMDS_<serial>?client_id=<n>`.
struct RelayEndpoint: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let host: String
    let port: UInt16
    let serial: String
    let clientID: UInt32
    let connectionID: String
    let token: String

    var description: String { "RelayEndpoint(redacted)" }
    var debugDescription: String { description }

    init?(server: String, token: String, cameraSerial: String) {
        guard let url = URLComponents(string: server), url.scheme == "immis",
            let host = url.host, !host.isEmpty,
            let port = UInt16(exactly: url.port ?? 443),
            let path = url.path.split(separator: "/").last
        else { return nil }
        let parts = path.split(separator: "__", maxSplits: 1)
        guard let connectionID = parts.first else { return nil }
        let clientID = url.queryItems?.first { $0.name == "client_id" }?.value ?? "0"
        guard let clientID = UInt32(clientID) else { return nil }

        self.host = host
        self.port = port
        self.clientID = clientID
        self.connectionID = String(connectionID)
        self.token = token
        // The relay compares the serial with the one in its own address.
        if parts.count == 2, parts[1].hasPrefix("IMDS_"), parts[1].count > 5 {
            serial = String(parts[1].dropFirst(5))
        } else {
            serial = cameraSerial
        }
    }
}
