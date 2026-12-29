import Foundation

/// A minimal MPEG-TS demuxer: PAT, PMT and one H.264 stream. Audio is ignored.
public struct TSDemuxer {
    static let syncByte: UInt8 = 0x47
    static let packetSize = 188
    private static let h264StreamType: UInt8 = 0x1B

    private var pending: [UInt8] = []
    private var pmtPID: Int?
    private var videoPID: Int?
    private var sections: [Int: [UInt8]] = [:]
    private var continuity: UInt8?
    private var pes: [UInt8]?
    private var lastPTS: Int64?
    private var converter = AnnexBConverter()
    /// After lost data nothing is decodable until the next keyframe.
    private var needsKeyframe = true

    public init() {}

    /// Accepts any amount of data and returns the pictures it completes.
    public mutating func append(_ data: Data) -> [AccessUnit] {
        pending.append(contentsOf: data)
        var units: [AccessUnit] = []
        var offset = 0
        while pending.count - offset >= Self.packetSize {
            guard pending[offset] == Self.syncByte else {
                offset += 1  // Look for the next packet boundary.
                continue
            }
            units += handle(packet: pending[offset..<(offset + Self.packetSize)])
            offset += Self.packetSize
        }
        pending.removeFirst(offset)
        return units
    }

    /// Returns the last picture, which has no successor to complete it.
    public mutating func finish() -> AccessUnit? {
        completePES()
    }

    private mutating func handle(packet: ArraySlice<UInt8>) -> [AccessUnit] {
        let start = packet.startIndex
        let hasError = packet[start + 1] & 0x80 != 0
        let startsUnit = packet[start + 1] & 0x40 != 0
        let pid = Int(packet[start + 1] & 0x1F) << 8 | Int(packet[start + 2])
        let hasAdaptation = packet[start + 3] & 0x20 != 0
        let hasPayload = packet[start + 3] & 0x10 != 0
        guard !hasError, hasPayload else { return [] }

        let payloadStart = start + 4 + (hasAdaptation ? Int(packet[start + 4]) + 1 : 0)
        guard payloadStart < packet.endIndex else { return [] }
        let payload = packet[payloadStart...]

        if pid == 0 {
            if let section = section(pid: pid, payload, startsUnit: startsUnit) { readPAT(section) }
        } else if pid == pmtPID {
            if let section = section(pid: pid, payload, startsUnit: startsUnit) { readPMT(section) }
        } else if pid == videoPID {
            return handleVideo(payload, startsUnit: startsUnit, counter: packet[start + 3] & 0x0F)
        }
        return []
    }

    // MARK: - Program tables

    /// Collects a table that may span packets. The CRC is not checked because
    /// the data arrives over TLS.
    private mutating func section(
        pid: Int, _ payload: ArraySlice<UInt8>, startsUnit: Bool
    ) -> [UInt8]? {
        if startsUnit {
            let pointer = Int(payload[payload.startIndex])
            sections[pid] = Array(payload.dropFirst(1 + pointer))
        } else {
            sections[pid]?.append(contentsOf: payload)
        }
        guard let bytes = sections[pid], bytes.count >= 3 else { return nil }
        let length = 3 + (Int(bytes[1] & 0x0F) << 8 | Int(bytes[2]))
        guard bytes.count >= length else { return nil }
        sections[pid] = nil
        return Array(bytes[..<length])
    }

    private mutating func readPAT(_ section: [UInt8]) {
        guard section[0] == 0x00 else { return }
        for entry in stride(from: 8, to: section.count - 7, by: 4) {
            let program = Int(section[entry]) << 8 | Int(section[entry + 1])
            if program != 0 {
                pmtPID = Int(section[entry + 2] & 0x1F) << 8 | Int(section[entry + 3])
                return
            }
        }
    }

    private mutating func readPMT(_ section: [UInt8]) {
        guard section[0] == 0x02, section.count >= 16 else { return }
        var entry = 12 + (Int(section[10] & 0x0F) << 8 | Int(section[11]))
        while entry + 5 <= section.count - 4 {
            let pid = Int(section[entry + 1] & 0x1F) << 8 | Int(section[entry + 2])
            if section[entry] == Self.h264StreamType {
                if videoPID != pid {
                    videoPID = pid
                    loseSync()
                }
                return
            }
            entry += 5 + (Int(section[entry + 3] & 0x0F) << 8 | Int(section[entry + 4]))
        }
    }

    // MARK: - Video

    private mutating func handleVideo(
        _ payload: ArraySlice<UInt8>, startsUnit: Bool, counter: UInt8
    ) -> [AccessUnit] {
        if let continuity {
            if counter == continuity { return [] }  // Repeated packet.
            if counter != (continuity + 1) & 0x0F { loseSync() }
        }
        continuity = counter

        var units: [AccessUnit] = []
        if startsUnit {
            // Without a declared length a picture ends when the next one starts.
            if let previous = completePES() { units.append(previous) }
            pes = Array(payload)
        } else {
            pes?.append(contentsOf: payload)
        }
        if let pes, pes.count >= 6 {
            let length = Int(pes[4]) << 8 | Int(pes[5])
            if length > 0, pes.count >= 6 + length, let unit = completePES() { units.append(unit) }
        }
        return units
    }

    private mutating func loseSync() {
        continuity = nil
        pes = nil
        needsKeyframe = true
    }

    private mutating func completePES() -> AccessUnit? {
        guard let pes else { return nil }
        self.pes = nil
        guard pes.count >= 14, pes[0] == 0, pes[1] == 0, pes[2] == 1,
            pes[7] & 0x80 != 0  // A presentation time is present.
        else { return nil }
        let headerEnd = 9 + Int(pes[8])
        guard headerEnd < pes.count else { return nil }

        let unit = converter.accessUnit(
            from: Array(pes[headerEnd...]),
            presentationTime: unwrap(Self.timestamp(pes[9..<14]))
        )
        guard let unit, unit.isKeyframe || !needsKeyframe else { return nil }
        needsKeyframe = false
        return unit
    }

    private static func timestamp(_ bytes: ArraySlice<UInt8>) -> Int64 {
        let b = bytes.map(Int64.init)
        return (b[0] >> 1 & 0x07) << 30 | b[1] << 22 | (b[2] >> 1) << 15 | b[3] << 7 | b[4] >> 1
    }

    /// Continues counting past the 33-bit limit (about 26.5 hours).
    private mutating func unwrap(_ pts: Int64) -> Int64 {
        let modulus: Int64 = 1 << 33
        guard let lastPTS else {
            self.lastPTS = pts
            return pts
        }
        var difference = (pts - lastPTS) % modulus
        if difference > modulus / 2 { difference -= modulus }
        if difference < -modulus / 2 { difference += modulus }
        self.lastPTS = lastPTS + difference
        return lastPTS + difference
    }
}
