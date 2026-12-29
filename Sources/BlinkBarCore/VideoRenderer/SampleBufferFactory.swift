import CoreMedia
import Foundation

/// Wraps access units in the `CMSampleBuffer`s that Apple's video APIs expect.
public struct SampleBufferFactory {
    private var parameterSets: H264ParameterSets?
    private var format: CMVideoFormatDescription?

    public init() {}

    /// Returns `nil` if the stream's parameter sets are unusable.
    public mutating func sampleBuffer(for unit: AccessUnit) -> CMSampleBuffer? {
        if unit.parameterSets != parameterSets {
            parameterSets = unit.parameterSets
            format = Self.format(for: unit.parameterSets)
        }
        guard let format else { return nil }

        var block: CMBlockBuffer?
        let size = unit.avcc.count
        guard
            CMBlockBufferCreateWithMemoryBlock(
                allocator: nil, memoryBlock: nil, blockLength: size, blockAllocator: nil,
                customBlockSource: nil, offsetToData: 0, dataLength: size,
                flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
            ) == noErr, let block,
            unit.avcc.withUnsafeBytes({
                CMBlockBufferReplaceDataBytes(
                    with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0,
                    dataLength: size
                )
            }) == noErr
        else { return nil }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: unit.presentationTime, timescale: 90_000),
            decodeTimeStamp: .invalid
        )
        var sampleSize = size
        var sample: CMSampleBuffer?
        guard
            CMSampleBufferCreateReady(
                allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
                sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
                sampleSizeArray: &sampleSize, sampleBufferOut: &sample
            ) == noErr, let sample
        else { return nil }

        if !unit.isKeyframe,
            let attachments = CMSampleBufferGetSampleAttachmentsArray(
                sample, createIfNecessary: true
            ) as? [NSMutableDictionary]
        {
            attachments.first?[kCMSampleAttachmentKey_NotSync] = true
        }
        return sample
    }

    private static func format(for sets: H264ParameterSets) -> CMVideoFormatDescription? {
        sets.sps.withUnsafeBytes { sps in
            sets.pps.withUnsafeBytes { pps in
                let pointers = [sps, pps].map { $0.bindMemory(to: UInt8.self).baseAddress! }
                var format: CMVideoFormatDescription?
                CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: nil, parameterSetCount: 2, parameterSetPointers: pointers,
                    parameterSetSizes: [sps.count, pps.count], nalUnitHeaderLength: 4,
                    formatDescriptionOut: &format
                )
                return format
            }
        }
    }
}
