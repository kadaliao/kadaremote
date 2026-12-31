#if os(macOS)
import CoreMedia
import Foundation
import KadaCore
import VideoToolbox

struct EncodedFrame: @unchecked Sendable {
    var data: Data
    var flags: FrameFlags
    var ltrToken: NSNumber?
}

enum EncodeResult: Sendable {
    case frame(EncodedFrame)
    /// Left out by the rate control to stay within the bitrate. Later frames do not depend on it.
    case dropped
    case failed
}

/// Hardware HEVC without reordering or periodic keyframes.
final class VideoEncoder {
    let size: CGSize
    /// Low-latency rate control also gives long-term references, but above about
    /// four megapixels it takes twice as long per frame as the regular encoder.
    let lowLatency: Bool
    private let session: VTCompressionSession
    private var kbps = 0

    init(size: CGSize, fps: Int, kbps: Int) throws {
        self.size = size
        lowLatency = size.width * size.height <= 4_400_000
        var spec: [CFString: Any] = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true]
        if lowLatency { spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true }
        var made: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(size.width), height: Int32(size.height), codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: spec as CFDictionary, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &made)
        guard status == noErr, let made else { throw HostError("视频编码器启动失败（\(status)）") }
        session = made
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main_AutoLevel)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, fps as CFNumber)
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, Int32.max as CFNumber)
        set(kVTCompressionPropertyKey_ColorPrimaries, kCMFormatDescriptionColorPrimaries_ITU_R_709_2)
        set(kVTCompressionPropertyKey_TransferFunction, kCMFormatDescriptionTransferFunction_sRGB)
        set(kVTCompressionPropertyKey_YCbCrMatrix, kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2)
        if lowLatency {
            set(kVTCompressionPropertyKey_EnableLTR, kCFBooleanTrue)
        } else {
            set(kVTCompressionPropertyKey_MaxFrameDelayCount, 0 as CFNumber)
            set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue)
        }
        setBitrate(kbps)
        VTCompressionSessionPrepareToEncodeFrames(session)
    }

    deinit { VTCompressionSessionInvalidate(session) }

    private func set(_ key: CFString, _ value: CFTypeRef) { VTSessionSetProperty(session, key: key, value: value) }

    func setBitrate(_ kbps: Int) {
        // Small steps are not worth disturbing the encoder's rate control.
        guard abs(kbps - self.kbps) * 20 > self.kbps else { return }
        self.kbps = kbps
        set(kVTCompressionPropertyKey_AverageBitRate, kbps * 1000 as CFNumber)
        if !lowLatency {
            // At most a quarter second's worth over budget in any half second.
            set(kVTCompressionPropertyKey_DataRateLimits, [kbps * 1000 / 8 * 3 / 4, 0.5] as CFArray)
        }
    }

    func encode(_ pixels: CVPixelBuffer, time: UInt64, keyframe: Bool, recovery: Bool, acknowledged: [NSNumber],
                done: @escaping @Sendable (EncodeResult) -> Void) {
        var options: [CFString: Any] = [:]
        if keyframe { options[kVTEncodeFrameOptionKey_ForceKeyFrame] = true }
        if recovery, lowLatency, !keyframe { options[kVTEncodeFrameOptionKey_ForceLTRRefresh] = true }
        if !acknowledged.isEmpty { options[kVTEncodeFrameOptionKey_AcknowledgedLTRTokens] = acknowledged }
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: pixels, presentationTimeStamp: CMTime(value: Int64(time), timescale: 1_000_000), duration: .invalid,
            frameProperties: options as CFDictionary, infoFlagsOut: nil
        ) { status, _, sample in
            guard status == noErr else { return done(.failed) }
            guard let sample else { return done(.dropped) }
            done(Self.package(sample, recovery: recovery).map { .frame($0) } ?? .failed)
        }
        if status != noErr { done(.failed) }
    }

    /// Keyframes carry the parameter sets in front: count, then length and bytes of each.
    private static func package(_ sample: CMSampleBuffer, recovery: Bool) -> EncodedFrame? {
        guard let block = sample.dataBuffer, let format = sample.formatDescription else { return nil }
        let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]])?.first
        let key = !(info?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        let token = info?[kVTSampleAttachmentKey_RequireLTRAcknowledgementToken] as? NSNumber
        var flags: FrameFlags = key ? .key : recovery ? .recovery : []
        if token != nil { flags.insert(.wantsAck) }

        var w = ByteWriter(capacity: block.dataLength + 256)
        if key {
            var count = 0
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                               parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            w.u8(UInt8(count))
            for i in 0..<count {
                var pointer: UnsafePointer<UInt8>?, size = 0
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: i, parameterSetPointerOut: &pointer,
                                                                   parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                guard let pointer else { return nil }
                w.u16(UInt16(size))
                w.bytes(Data(bytes: pointer, count: size))
            }
        } else {
            w.u8(0)
        }
        guard let bytes = try? block.dataBytes() else { return nil }
        w.bytes(bytes)
        return EncodedFrame(data: w.data, flags: flags, ltrToken: token)
    }
}
#endif
