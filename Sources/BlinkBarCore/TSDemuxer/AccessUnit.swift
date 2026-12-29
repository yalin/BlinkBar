import Foundation

/// One H.264 picture, ready for Apple's decoders.
public struct AccessUnit: Equatable, Sendable {
    /// SPS and PPS that apply to this picture.
    public let parameterSets: H264ParameterSets
    /// NAL units with 4-byte big-endian length prefixes (AVCC).
    public let avcc: Data
    /// Presentation time in 90 kHz ticks. It keeps rising when the 33-bit
    /// counter in the stream wraps around.
    public let presentationTime: Int64
    public let isKeyframe: Bool
}

public struct H264ParameterSets: Equatable, Sendable {
    public let sps: Data
    public let pps: Data
}

/// Converts Annex B byte streams (start codes) to AVCC (length prefixes).
struct AnnexBConverter {
    private enum NALType {
        static let idr: UInt8 = 5
        static let sps: UInt8 = 7
        static let pps: UInt8 = 8
        static let delimiter: UInt8 = 9
    }

    private var sps: Data?
    private var pps: Data?

    /// Returns `nil` when there is no picture, or no SPS and PPS for it yet.
    mutating func accessUnit(from annexB: [UInt8], presentationTime: Int64) -> AccessUnit? {
        var avcc = Data(capacity: annexB.count + 16)
        var isKeyframe = false
        var hasPicture = false
        for range in Self.nalUnits(in: annexB) {
            let nal = annexB[range]
            let type = nal[range.lowerBound] & 0x1F
            switch type {
            case NALType.sps: sps = Data(nal)
            case NALType.pps: pps = Data(nal)
            case NALType.delimiter: break
            default:
                if (1...5).contains(type) { hasPicture = true }
                if type == NALType.idr { isKeyframe = true }
                withUnsafeBytes(of: UInt32(nal.count).bigEndian) { avcc.append(contentsOf: $0) }
                avcc.append(contentsOf: nal)
            }
        }
        guard hasPicture, let sps, let pps else { return nil }
        return AccessUnit(
            parameterSets: H264ParameterSets(sps: sps, pps: pps),
            avcc: avcc,
            presentationTime: presentationTime,
            isKeyframe: isKeyframe
        )
    }

    /// Finds the NAL units between 3- or 4-byte start codes.
    static func nalUnits(in bytes: [UInt8]) -> [Range<Int>] {
        var units: [Range<Int>] = []
        var unitStart: Int?
        func finish(at end: Int) {
            guard let start = unitStart else { return }
            var end = end
            // Zeros before a start code belong to it or are padding.
            while end > start, bytes[end - 1] == 0 { end -= 1 }
            if end > start { units.append(start..<end) }
        }
        var index = 0
        while index + 2 < bytes.count {
            if bytes[index + 2] > 1 {
                index += 3
            } else if bytes[index] == 0, bytes[index + 1] == 0, bytes[index + 2] == 1 {
                finish(at: index)
                unitStart = index + 3
                index += 3
            } else {
                index += 1
            }
        }
        finish(at: bytes.count)
        return units
    }
}
