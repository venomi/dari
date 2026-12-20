import CoreMedia
import CoreVideo
import Foundation
import IOSurface
import VideoToolbox

/// Decodes the phone's H.264 or H.265 stream (Annex B, as MediaCodec writes it)
/// with VideoToolbox into IOSurface-backed frames that RemoteDesktopView shows
/// without copying. Packets come from one thread; frames are read from the main thread.
final class AndroidVideoDecoder {
    enum Codec { case h264, h265 }

    /// Called on the decoding thread after a new frame is ready.
    var onFrame: (() -> Void)?

    private let codec: Codec
    /// Parameter sets (H.265: VPS, SPS, PPS; H.264: SPS, PPS), keyed by NAL type.
    private var parameterSets: [UInt8: [UInt8]] = [:]
    private var formatDescription: CMVideoFormatDescription?
    private var session: VTDecompressionSession?

    private let frameLock = NSLock()
    /// The newest frames. The older ones stay alive a little while Core Animation
    /// may still be drawing them, so the decoder does not reuse their surfaces.
    private var frames: [CVPixelBuffer] = []

    init(codec: Codec) {
        self.codec = codec
    }

    deinit { invalidate() }

    func invalidate() {
        if let session {
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
        formatDescription = nil
    }

    /// The newest frame, or nil before the first one.
    func latestSurface() -> IOSurfaceRef? {
        frameLock.lock()
        defer { frameLock.unlock() }
        guard let frame = frames.last else { return nil }
        return CVPixelBufferGetIOSurface(frame)?.takeUnretainedValue()
    }

    // MARK: - Decoding

    /// Decodes one packet: a config packet (parameter sets) or a frame.
    func decode(_ bytes: [UInt8], pts: UInt64) {
        var sample: [UInt8] = []
        sample.reserveCapacity(bytes.count + 16)
        var setsChanged = false

        for range in Self.nalUnits(in: bytes) where !range.isEmpty {
            let type = nalType(bytes[range.lowerBound])
            if isParameterSet(type) {
                let unit = Array(bytes[range])
                if parameterSets[type] != unit {
                    parameterSets[type] = unit
                    setsChanged = true
                }
            } else if !isAccessUnitDelimiter(type) {
                // AVCC: each NAL unit prefixed by its length, big endian.
                let length = UInt32(range.count)
                sample += [UInt8(length >> 24), UInt8(length >> 16 & 0xFF), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF)]
                sample += bytes[range]
            }
        }

        if setsChanged || formatDescription == nil { rebuildFormat() }
        guard !sample.isEmpty, let formatDescription else { return }
        if session == nil { createSession(formatDescription) }
        guard let session else { return }

        guard let buffer = Self.sampleBuffer(sample, format: formatDescription, pts: pts) else { return }
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: buffer, flags: [],
                                                       frameRefcon: nil, infoFlagsOut: nil)
        if status == kVTInvalidSessionErr {
            // The decoder went away (e.g. the Mac slept); the next key frame recovers.
            invalidate()
            rebuildFormat()
        } else if status != noErr {
            ADB.log.error("Video decode failed: \(status)")
        }
    }

    private func nalType(_ header: UInt8) -> UInt8 {
        codec == .h264 ? header & 0x1F : (header >> 1) & 0x3F
    }

    private func isParameterSet(_ type: UInt8) -> Bool {
        codec == .h264 ? (type == 7 || type == 8) : (32...34).contains(type)
    }

    private func isAccessUnitDelimiter(_ type: UInt8) -> Bool {
        codec == .h264 ? type == 9 : type == 35
    }

    /// The ranges of the NAL units in an Annex B stream, without start codes.
    static func nalUnits(in bytes: [UInt8]) -> [Range<Int>] {
        var starts: [(code: Int, payload: Int)] = []
        var i = 0
        while i + 2 < bytes.count {
            if bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 {
                starts.append((i > 0 && bytes[i - 1] == 0 ? i - 1 : i, i + 3))
                i += 3
            } else {
                i += 1
            }
        }
        if starts.isEmpty { return bytes.isEmpty ? [] : [0..<bytes.count] }
        return starts.indices.map { index in
            let end = index + 1 < starts.count ? starts[index + 1].code : bytes.count
            return starts[index].payload..<max(starts[index].payload, end)
        }
    }

    // MARK: - Format and session

    private func rebuildFormat() {
        let order: [UInt8] = codec == .h264 ? [7, 8] : [32, 33, 34]
        let sets = order.compactMap { parameterSets[$0] }
        guard sets.count == order.count else { return }

        let pointers = sets.map { set -> UnsafeMutablePointer<UInt8> in
            let pointer = UnsafeMutablePointer<UInt8>.allocate(capacity: set.count)
            pointer.initialize(from: set, count: set.count)
            return pointer
        }
        defer { pointers.forEach { $0.deallocate() } }
        let constPointers = pointers.map { UnsafePointer($0) }
        let sizes = sets.map(\.count)

        var description: CMFormatDescription?
        let status: OSStatus
        switch codec {
        case .h264:
            status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: kCFAllocatorDefault, parameterSetCount: sets.count,
                parameterSetPointers: constPointers, parameterSetSizes: sizes,
                nalUnitHeaderLength: 4, formatDescriptionOut: &description)
        case .h265:
            status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: kCFAllocatorDefault, parameterSetCount: sets.count,
                parameterSetPointers: constPointers, parameterSetSizes: sizes,
                nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &description)
        }
        guard status == noErr, let description else {
            ADB.log.error("Video format rejected: \(status)")
            return
        }
        // A new size (the phone rotated) needs a new session.
        if let session, !VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: description) {
            invalidate()
        }
        formatDescription = description
    }

    private func createSession(_ format: CMVideoFormatDescription) {
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any]() as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var callback = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: { refcon, _, status, _, imageBuffer, _, _ in
                guard let refcon, status == noErr, let imageBuffer else { return }
                Unmanaged<AndroidVideoDecoder>.fromOpaque(refcon).takeUnretainedValue().received(imageBuffer)
            },
            decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque())
        var created: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: format,
                                                  decoderSpecification: nil,
                                                  imageBufferAttributes: attributes as CFDictionary,
                                                  outputCallback: &callback, decompressionSessionOut: &created)
        guard status == noErr, let created else {
            ADB.log.error("Video decoder could not start: \(status)")
            return
        }
        VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        session = created
    }

    private func received(_ frame: CVPixelBuffer) {
        frameLock.lock()
        frames.append(frame)
        if frames.count > 3 { frames.removeFirst(frames.count - 3) }
        frameLock.unlock()
        onFrame?()
    }

    private static func sampleBuffer(_ bytes: [UInt8], format: CMVideoFormatDescription, pts: UInt64) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
                                                 blockLength: bytes.count, blockAllocator: kCFAllocatorDefault,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: bytes.count,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag,
                                                 blockBufferOut: &block) == noErr, let block else { return nil }
        let copied = bytes.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block,
                                          offsetIntoDestination: 0, dataLength: bytes.count)
        }
        guard copied == noErr else { return nil }

        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMTime(value: CMTimeValue(pts), timescale: 1_000_000),
                                        decodeTimeStamp: .invalid)
        var size = bytes.count
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block,
                                        formatDescription: format, sampleCount: 1,
                                        sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &size,
                                        sampleBufferOut: &sample) == noErr else { return nil }
        return sample
    }
}
