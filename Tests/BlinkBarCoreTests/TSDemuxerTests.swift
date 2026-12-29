import CoreMedia
import Foundation
import Testing

@testable import BlinkBarCore

/// Builds small synthetic transport streams.
private struct TestMuxer {
    var videoPID = 0x100
    var audioFirst = true
    private var counters: [Int: UInt8] = [:]

    init(audioFirst: Bool = true) { self.audioFirst = audioFirst }

    mutating func packets(pid: Int, _ content: [UInt8]) -> [[UInt8]] {
        var rest = content[...]
        var result: [[UInt8]] = []
        while !rest.isEmpty {
            let isFirst = result.isEmpty
            let counter = counters[pid, default: 0]
            counters[pid] = (counter + 1) & 0x0F
            var packet: [UInt8] = [
                0x47, (isFirst ? 0x40 : 0) | UInt8(pid >> 8), UInt8(pid & 0xFF), 0x10 | counter,
            ]
            if rest.count < 184 {
                let length = 183 - rest.count
                packet[3] |= 0x20
                packet.append(UInt8(length))
                if length > 0 { packet += [0] + [UInt8](repeating: 0xFF, count: length - 1) }
            }
            let taken = rest.prefix(188 - packet.count)
            packet += taken
            rest = rest.dropFirst(taken.count)
            result.append(packet)
        }
        return result
    }

    mutating func tables() -> [[UInt8]] {
        let pat: [UInt8] = [0, 0x00, 0xB0, 13, 0, 1, 0xC1, 0, 0, 0, 1, 0xEF, 0xFF, 0, 0, 0, 0]
        let video: [UInt8] = [0x1B, 0xE0 | UInt8(videoPID >> 8), UInt8(videoPID & 0xFF), 0xF0, 0]
        let audio: [UInt8] = [0x0F, 0xE1, 0x01, 0xF0, 2, 0x0A, 0x00]
        let entries = audioFirst ? audio + video : video + audio
        let pmt: [UInt8] =
            [0, 0x02, 0xB0, UInt8(9 + entries.count + 4), 0, 1, 0xC1, 0, 0, 0xE1, 0, 0xF0, 0]
            + entries + [0, 0, 0, 0]
        return packets(pid: 0, pat) + packets(pid: 0xFFF, pmt)
    }

    mutating func video(_ nals: [[UInt8]], pts: Int64, declaresLength: Bool = false) -> [[UInt8]] {
        let payload: [UInt8] = nals.flatMap { (nal: [UInt8]) -> [UInt8] in [0, 0, 0, 1] + nal }
        let length = declaresLength ? payload.count + 8 : 0
        let p = UInt64(pts)
        let header: [UInt8] = [
            0, 0, 1, 0xE0, UInt8(length >> 8), UInt8(length & 0xFF), 0x80, 0x80, 5,
            UInt8(0x21 | (p >> 30 & 7) << 1), UInt8(p >> 22 & 0xFF), UInt8(p >> 14 & 0xFE | 1),
            UInt8(p >> 7 & 0xFF), UInt8(p << 1 & 0xFE | 1),
        ]
        return packets(pid: videoPID, header + payload)
    }
}

private let sps: [UInt8] = [0x67, 0x64, 0x00, 0x28, 0xAC]
private let pps: [UInt8] = [0x68, 0xEE, 0x3C, 0x80]
private let delimiter: [UInt8] = [0x09, 0xF0]
private let idr: [UInt8] = [0x65] + (0..<700).map { UInt8($0 % 250 + 2) }
private let slice: [UInt8] = [0x41, 0x9A, 0x22, 0x11]
private let keyframe = [delimiter, sps, pps, idr]

private func avcc(_ nals: [[UInt8]]) -> Data {
    Data(nals.flatMap { [0, 0, UInt8($0.count >> 8), UInt8($0.count & 0xFF)] + $0 })
}

private func demux(_ packets: [[UInt8]]) -> [AccessUnit] {
    var demuxer = TSDemuxer()
    var units = demuxer.append(Data(packets.joined()))
    if let last = demuxer.finish() { units.append(last) }
    return units
}

@Suite struct TSDemuxerTests {
    @Test(arguments: [true, false]) func extractsPictures(audioFirst: Bool) throws {
        var muxer = TestMuxer(audioFirst: audioFirst)
        let units = demux(
            muxer.tables() + muxer.video(keyframe, pts: 90_000)
                + muxer.packets(pid: 0x101, [0, 0, 1, 0xC0, 0, 0, 0x80, 0, 0, 1, 2, 3])
                + muxer.video([slice], pts: 93_750)
        )
        #expect(units.count == 2)
        #expect(units.map(\.isKeyframe) == [true, false])
        #expect(units.map(\.presentationTime) == [90_000, 93_750])
        #expect(units[0].avcc == avcc([idr]))
        #expect(units[1].avcc == avcc([slice]))
        #expect(units[1].parameterSets == H264ParameterSets(sps: Data(sps), pps: Data(pps)))
    }

    @Test(arguments: [1, 7, 100, 188, 189, 1000]) func acceptsAnyChunkSize(size: Int) {
        var muxer = TestMuxer()
        let packets =
            muxer.tables() + muxer.video(keyframe, pts: 0) + muxer.video([slice], pts: 3750)
        let data = Data(packets.joined())
        var demuxer = TSDemuxer()
        var units: [AccessUnit] = []
        for start in stride(from: 0, to: data.count, by: size) {
            units += demuxer.append(data[start..<min(start + size, data.count)])
        }
        if let last = demuxer.finish() { units.append(last) }
        #expect(units == demux(packets))
        #expect(units.count == 2)
    }

    @Test func pictureWithDeclaredLengthNeedsNoSuccessor() {
        var muxer = TestMuxer()
        let packets = muxer.tables() + muxer.video(keyframe, pts: 0, declaresLength: true)
        var demuxer = TSDemuxer()
        #expect(demuxer.append(Data(packets.joined())).count == 1)
    }

    @Test func waitsForTheFirstKeyframe() {
        var muxer = TestMuxer()
        let units = demux(
            muxer.tables() + muxer.video([sps, pps, slice], pts: 0) + muxer.video(keyframe, pts: 3750)
        )
        #expect(units.map(\.isKeyframe) == [true])
    }

    @Test func lostPacketSkipsToTheNextKeyframe() {
        var muxer = TestMuxer()
        var packets = muxer.tables() + muxer.video(keyframe, pts: 0)
        packets.remove(at: 4)  // The middle of the first keyframe.
        packets += muxer.video([slice], pts: 3750) + muxer.video(keyframe, pts: 7500)
        #expect(demux(packets).map(\.presentationTime) == [7500])
    }

    @Test func repeatedPacketIsIgnored() {
        var muxer = TestMuxer()
        var packets = muxer.tables() + muxer.video(keyframe, pts: 0)
        packets.insert(packets[3], at: 4)
        #expect(demux(packets).map(\.avcc) == [avcc([idr])])
    }

    @Test func findsPacketsAfterGarbage() {
        var muxer = TestMuxer()
        let packets = muxer.tables() + muxer.video(keyframe, pts: 0)
        #expect(demux([[1, 2, 3]] + packets).count == 1)
    }

    @Test func timeKeepsRisingWhenTheCounterWraps() {
        var muxer = TestMuxer()
        let end: Int64 = 1 << 33
        let units = demux(
            muxer.tables() + muxer.video(keyframe, pts: end - 1000)
                + muxer.video([slice], pts: 2750) + muxer.video([slice], pts: 6500)
        )
        #expect(units.map(\.presentationTime) == [end - 1000, end + 2750, end + 6500])
    }

    @Test func survivesRandomData() {
        var generator = SystemRandomNumberGenerator()
        var demuxer = TSDemuxer()
        for _ in 0..<2000 {
            // Valid sync bytes and table PIDs, so the damage reaches every parser.
            var packet = (0..<188).map { _ in UInt8.random(in: 0...255, using: &generator) }
            packet[0] = 0x47
            packet[1] = [0x40, 0x4F, 0x41, 0x01].randomElement()!
            packet[2] = [0x00, 0xFF].randomElement()!
            _ = demuxer.append(Data(packet))
        }
    }
}

@Suite struct AnnexBTests {
    @Test func splitsAtBothStartCodeLengths() {
        let bytes: [UInt8] = [0, 0, 0, 1, 0x67, 1, 0, 0, 1, 0x68, 2, 0, 0, 3, 5, 0, 0, 0, 1, 0x65, 7, 0]
        let units = AnnexBConverter.nalUnits(in: bytes).map { Array(bytes[$0]) }
        #expect(units == [[0x67, 1], [0x68, 2, 0, 0, 3, 5], [0x65, 7]])
    }

    @Test(arguments: [[], [0, 0, 1], [0, 0, 0, 1], [1, 2, 3]] as [[UInt8]])
    func emptyInputHasNoUnits(bytes: [UInt8]) {
        #expect(AnnexBConverter.nalUnits(in: bytes).isEmpty)
    }
}

@Suite struct SampleBufferFactoryTests {
    @Test func unusableParameterSetsGiveNoSample() {
        var factory = SampleBufferFactory()
        let unit = AccessUnit(
            parameterSets: .init(sps: Data([0x67]), pps: Data([0x68])), avcc: avcc([slice]),
            presentationTime: 0, isKeyframe: false
        )
        let sample = factory.sampleBuffer(for: unit)
        #expect(sample == nil)
    }

    @Test func createsTimedSamples() throws {
        // Parameter sets of a synthetic 1280x720 High profile stream.
        let sps = Data(base64Encoded: "Z2QAH6zZQFAFuwEQAAADABAAAAMDAPGDGWA=")!
        let pps = Data(base64Encoded: "aOvjyyLA")!
        var factory = SampleBufferFactory()
        let unit = AccessUnit(
            parameterSets: .init(sps: sps, pps: pps), avcc: avcc([slice]),
            presentationTime: 45_000, isKeyframe: false
        )
        let created = factory.sampleBuffer(for: unit)
        let sample = try #require(created)
        let size = CMVideoFormatDescriptionGetDimensions(try #require(sample.formatDescription))
        #expect(size.width == 1280 && size.height == 720)
        #expect(sample.presentationTimeStamp.seconds == 0.5)
        #expect(sample.dataBuffer?.dataLength == 8)
        #expect(sample.sampleAttachments[0][.notSync] as? Bool == true)
    }
}
