import Foundation

/// The byte layout of Blink's IMMIS relay protocol.
///
/// Documented by blinkpy's API.md (MIT). The STOP message and the names of the
/// message types come from ha-blink-plus (Apache-2.0).
enum ImmisProtocol {
    enum MessageType {
        static let media: UInt8 = 0x00
        static let stop: UInt8 = 0x07
        static let close: UInt8 = 0x08
        static let keepalive: UInt8 = 0x0A
        static let latencyStats: UInt8 = 0x12
    }

    static let headerLength = 9

    /// The 122 bytes that authenticate a viewer.
    static func authHeader(for relay: RelayEndpoint) -> Data {
        var data = Data([0x00, 0x00, 0x00, 0x28])
        data.append(field: relay.serial, length: 16)
        data.append(bigEndian: relay.clientID)
        data.append(contentsOf: [0x01, 0x08])
        data.append(field: relay.token, length: 64)
        data.append(field: relay.connectionID, length: 16)
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
        return data
    }

    static func keepalive(sequence: UInt32) -> Data {
        message(MessageType.keepalive, sequence: sequence)
    }

    /// Latency statistics, all zero. The relay expects them every second.
    static let latencyStats = message(
        MessageType.latencyStats, sequence: 1000, payload: Data(count: 24)
    )

    /// Releases the camera right away instead of when Blink's session times out.
    static let stop = message(MessageType.stop, sequence: 1)

    private static func message(_ type: UInt8, sequence: UInt32, payload: Data = Data()) -> Data {
        var data = Data([type])
        data.append(bigEndian: sequence)
        data.append(bigEndian: UInt32(payload.count))
        data.append(payload)
        return data
    }
}

extension Data {
    fileprivate mutating func append(bigEndian value: UInt32) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    /// Appends a length prefix and the text, cut or zero-padded to `length` bytes.
    fileprivate mutating func append(field text: String, length: Int) {
        append(bigEndian: UInt32(length))
        let bytes = text.utf8.prefix(length)
        append(contentsOf: bytes)
        append(Data(count: length - bytes.count))
    }
}

/// Splits the relay's byte stream into frames, wherever the reads were cut.
struct ImmisFrameParser {
    struct Frame: Equatable {
        let type: UInt8
        let payload: Data
    }

    static let maximumPayload = 4_000_000

    private var buffer = Data()

    mutating func append(_ data: Data) throws(BlinkError) -> [Frame] {
        buffer.append(data)
        var frames: [Frame] = []
        while buffer.count >= ImmisProtocol.headerLength {
            let start = buffer.startIndex
            let length = buffer[(start + 5)..<(start + 9)].reduce(0) { $0 << 8 | Int($1) }
            guard length <= Self.maximumPayload else { throw .relayClosed }
            let end = start + ImmisProtocol.headerLength + length
            guard buffer.endIndex >= end else { break }
            frames.append(
                Frame(
                    type: buffer[start],
                    payload: Data(buffer[(start + ImmisProtocol.headerLength)..<end])
                )
            )
            buffer = buffer[end...]
        }
        buffer = Data(buffer)  // Drop the storage of the consumed bytes.
        return frames
    }
}
