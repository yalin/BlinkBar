import Foundation
import Testing

@testable import BlinkBarCore

private let server = "immis://192.0.2.1:443/CONN0123__IMDS_G8T1TEST00000001?client_id=258"

@Suite struct RelayEndpointTests {
    @Test func parsesTheRelayAddress() throws {
        let relay = try #require(RelayEndpoint(server: server, token: "T", cameraSerial: "OTHER"))
        #expect(relay.host == "192.0.2.1")
        #expect(relay.port == 443)
        #expect(relay.clientID == 258)
        #expect(relay.connectionID == "CONN0123")
        #expect(relay.serial == "G8T1TEST00000001")
    }

    @Test func fallsBackToDefaults() throws {
        let relay = try #require(
            RelayEndpoint(server: "immis://relay.example/CONN", token: "T", cameraSerial: "SERIAL")
        )
        #expect(relay.port == 443)
        #expect(relay.clientID == 0)
        #expect(relay.serial == "SERIAL")
    }

    @Test(arguments: [
        "", "rtsps://host/x", "immis://host", "immis://host/", "immis://host/a?client_id=x",
        "immis://host:99999/a",
    ])
    func rejectsUnusableAddresses(server: String) {
        #expect(RelayEndpoint(server: server, token: "T", cameraSerial: "S") == nil)
    }

    @Test func neverPrintsSecrets() throws {
        let relay = try #require(RelayEndpoint(server: server, token: "SECRET", cameraSerial: ""))
        #expect("\(relay)" == "RelayEndpoint(redacted)")
        #expect(String(reflecting: relay) == "RelayEndpoint(redacted)")
    }
}

@Suite struct ImmisMessageTests {
    @Test func authHeaderHasTheExactBytes() throws {
        let relay = try #require(RelayEndpoint(server: server, token: "TOKEN", cameraSerial: ""))
        var expected: [UInt8] = [0x00, 0x00, 0x00, 0x28]
        expected += [0x00, 0x00, 0x00, 0x10] as [UInt8]
        expected += Array("G8T1TEST00000001".utf8)
        expected += [0x00, 0x00, 0x01, 0x02] as [UInt8]  // Client ID 258
        expected += [0x01, 0x08] as [UInt8]
        expected += [0x00, 0x00, 0x00, 0x40] as [UInt8]
        expected += Array("TOKEN".utf8) + [UInt8](repeating: 0, count: 59)
        expected += [0x00, 0x00, 0x00, 0x10] as [UInt8]
        expected += Array("CONN0123".utf8) + [UInt8](repeating: 0, count: 8)
        expected += [0x00, 0x00, 0x00, 0x01] as [UInt8]
        let header = ImmisProtocol.authHeader(for: relay)
        #expect(header.count == 122)
        #expect(Array(header) == expected)
    }

    @Test func authHeaderCutsLongFields() throws {
        let relay = try #require(
            RelayEndpoint(
                server: "immis://h/\(String(repeating: "c", count: 40))",
                token: String(repeating: "t", count: 100),
                cameraSerial: String(repeating: "s", count: 40)
            )
        )
        #expect(ImmisProtocol.authHeader(for: relay).count == 122)
    }

    @Test func controlMessages() {
        #expect(Array(ImmisProtocol.keepalive(sequence: 2)) == [0x0A, 0, 0, 0, 2, 0, 0, 0, 0])
        #expect(Array(ImmisProtocol.stop) == [0x07, 0, 0, 0, 1, 0, 0, 0, 0])
        #expect(
            Array(ImmisProtocol.latencyStats)
                == [0x12, 0, 0, 0x03, 0xE8, 0, 0, 0, 0x18] + [UInt8](repeating: 0, count: 24)
        )
    }
}

@Suite struct ImmisFrameParserTests {
    private let stream = Data(
        [0x00, 0, 0, 0, 1, 0, 0, 0, 3, 0x47, 1, 2]
            + [0x0A, 0, 0, 0, 2, 0, 0, 0, 0]
            + [0x00, 0, 0, 0, 3, 0, 0, 0, 2, 0x47, 9]
    )
    private let frames = [
        ImmisFrameParser.Frame(type: 0x00, payload: Data([0x47, 1, 2])),
        ImmisFrameParser.Frame(type: 0x0A, payload: Data()),
        ImmisFrameParser.Frame(type: 0x00, payload: Data([0x47, 9])),
    ]

    @Test func parsesSeveralFramesInOneRead() throws {
        var parser = ImmisFrameParser()
        #expect(try parser.append(stream) == frames)
    }

    @Test(arguments: 1...31) func parsesFramesSplitAcrossReads(chunkSize: Int) throws {
        var parser = ImmisFrameParser()
        var parsed: [ImmisFrameParser.Frame] = []
        for start in stride(from: 0, to: stream.count, by: chunkSize) {
            // A slice, because its indices do not start at zero.
            parsed += try parser.append(stream[start..<min(start + chunkSize, stream.count)])
        }
        #expect(parsed == frames)
    }

    @Test func rejectsAbsurdLengths() {
        var parser = ImmisFrameParser()
        #expect(throws: BlinkError.relayClosed) {
            try parser.append(Data([0, 0, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF]))
        }
    }
}
