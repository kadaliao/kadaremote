#if os(macOS)
import AVFAudio
import CoreMedia
import KadaCore

/// System audio to 20 ms Opus packets.
final class AudioEncoder {
    private var converter: AVAudioConverter?
    private var pending: [AVAudioPCMBuffer] = []
    private var silentFrames = 0
    private static let opus: AVAudioFormat = {
        var d = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
                                            mFramesPerPacket: 960, mBytesPerFrame: 0, mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
        return AVAudioFormat(streamDescription: &d)!
    }()

    func encode(_ sample: CMSampleBuffer) -> [Data] {
        guard let description = sample.formatDescription, sample.numSamples > 0 else { return [] }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        if converter?.inputFormat != format {
            converter = AVAudioConverter(from: format, to: Self.opus)
            converter?.bitRate = 96_000
            pending = []
        }
        guard let converter, let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sample.numSamples)) else { return [] }
        pcm.frameLength = pcm.frameCapacity
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(sample.numSamples), into: pcm.mutableAudioBufferList) == noErr
        else { return [] }

        // After half a second of silence stop sending until there is sound again.
        if Self.isSilent(pcm) { silentFrames += Int(pcm.frameLength) } else { silentFrames = 0 }
        if silentFrames > 24_000 { return [] }

        pending.append(pcm)
        let out = AVAudioCompressedBuffer(format: Self.opus, packetCapacity: 8, maximumPacketSize: max(1500, converter.maximumOutputPacketSize))
        var error: NSError?
        converter.convert(to: out, error: &error) { [self] _, status in
            guard !pending.isEmpty else { status.pointee = .noDataNow; return nil }
            status.pointee = .haveData
            return pending.removeFirst()
        }
        guard error == nil, let descriptions = out.packetDescriptions else { return [] }
        return (0..<Int(out.packetCount)).map {
            Data(bytes: out.data + Int(descriptions[$0].mStartOffset), count: Int(descriptions[$0].mDataByteSize))
        }
    }

    private static func isSilent(_ pcm: AVAudioPCMBuffer) -> Bool {
        UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList).allSatisfy { buffer in
            guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { return true }
            return !(0..<Int(buffer.mDataByteSize) / 4).contains { abs(data[$0]) > 1e-5 }
        }
    }
}
#endif
