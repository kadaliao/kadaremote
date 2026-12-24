import AVFoundation
import CoreImage
import KadaCore
import VideoToolbox

/// Decodes the host's HEVC frames in hardware.
final class VideoDecoder {
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?

    /// Returns false when a keyframe is needed to go on.
    func decode(_ frame: AssembledFrame, done: @escaping @Sendable (Result<CVPixelBuffer?, any Error>) -> Void) -> Bool {
        var r = ByteReader(frame.data)
        guard let sets = try? parameterSets(&r) else { return false }
        if !sets.isEmpty, !configure(sets) { return false }
        guard let session, let format else { return false }
        let bytes = r.rest()
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes.count, blockAllocator: nil, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: bytes.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block,
              bytes.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes.count) }) == noErr
        else { return false }
        var sample: CMSampleBuffer?, size = bytes.count
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0,
                                        sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
              let sample else { return false }
        return VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [._EnableAsynchronousDecompression, ._1xRealTimePlayback], infoFlagsOut: nil) { status, _, image, _, _ in
            done(status == noErr ? .success(image) : .failure(NSError(domain: NSOSStatusErrorDomain, code: Int(status))))
        } == noErr
    }

    func invalidate() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        format = nil
    }

    deinit { invalidate() }

    private func parameterSets(_ r: inout ByteReader) throws -> [Data] {
        let count = Int(try r.u8())
        return try (0..<count).map { _ in try r.bytes(Int(try r.u16())) }
    }

    private func configure(_ sets: [Data]) -> Bool {
        let buffers = sets.map { [UInt8]($0) }
        var new: CMVideoFormatDescription?
        let status = withPointers(buffers) { pointers in
            CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: buffers.count, parameterSetPointers: pointers,
                                                                parameterSetSizes: buffers.map(\.count), nalUnitHeaderLength: 4, extensions: nil,
                                                                formatDescriptionOut: &new)
        }
        guard status == noErr, let new else { return false }
        if let session, VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: new) { format = new; return true }
        invalidate()
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var made: VTDecompressionSession?
        guard VTDecompressionSessionCreate(allocator: nil, formatDescription: new, decoderSpecification: nil,
                                           imageBufferAttributes: attributes as CFDictionary, outputCallback: nil, decompressionSessionOut: &made) == noErr,
              let made else { return false }
        VTSessionSetProperty(made, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        session = made
        format = new
        return true
    }

    private func withPointers<T>(_ buffers: [[UInt8]], _ body: ([UnsafePointer<UInt8>]) -> T) -> T {
        func go(_ i: Int, _ acc: [UnsafePointer<UInt8>]) -> T {
            i == buffers.count ? body(acc) : buffers[i].withUnsafeBufferPointer { go(i + 1, acc + [$0.baseAddress!]) }
        }
        return go(0, [])
    }
}

/// Shows decoded pictures as soon as they are ready. The layer is also what picture in picture displays.
public final class VideoSurface: @unchecked Sendable {
    public let layer: AVSampleBufferDisplayLayer
    private let renderer: AVSampleBufferVideoRenderer
    private let lock = NSLock()
    private var last: CVPixelBuffer?

    @MainActor
    public init() {
        layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = .resize
        layer.preventsDisplaySleepDuringVideoPlayback = true
        renderer = layer.sampleBufferRenderer
    }

    func show(_ pixels: CVPixelBuffer) {
        lock.sync { last = pixels }
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels, formatDescriptionOut: &format) == noErr, let format else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixels, formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample) == noErr,
              let sample else { return }
        if let info = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary], let first = info.first {
            first[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding { renderer.flush() }
        renderer.enqueue(sample)
    }

    /// Shows the last picture again, after the layer lost it in the background.
    public func refresh() {
        if let pixels = lock.sync({ last }) { show(pixels) }
    }

    public func snapshot(maxWidth: CGFloat) -> CGImage? {
        guard let pixels = lock.sync({ last }) else { return nil }
        let image = CIImage(cvPixelBuffer: pixels), scale = min(1, maxWidth / image.extent.width)
        let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return CIContext().createCGImage(small, from: small.extent)
    }
}
