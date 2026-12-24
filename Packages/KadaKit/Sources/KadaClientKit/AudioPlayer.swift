import AVFAudio
import KadaCore

/// For `kadactl`: receives the decoded sound, which is then not played.
public enum AudioProbe {
    nonisolated(unsafe) public static var onSamples: (@Sendable ([Float]) -> Void)?
}

/// Opus packets to the speaker through a small adaptive buffer.
final class AudioPlayer: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var ring = [Float](repeating: 0, count: 48_000 * 2)
    private var readIndex = 0
    private var writeIndex = 0
    private var playing = false
    private var running = false
    private var muted = false
    private var expected: UInt32 = 0
    private var decoder: AVAudioConverter?
    /// Frames buffered before starting: 60 ms.
    private static let target = 2880

    private static let pcm = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: true)!
    private static let opus: AVAudioFormat = {
        var d = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 960,
                                            mBytesPerFrame: 0, mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
        return AVAudioFormat(streamDescription: &d)!
    }()

    func start() {
        guard !running else { return }
        decoder = AVAudioConverter(from: Self.opus, to: Self.pcm)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let node = AVAudioSourceNode(format: format) { [weak self] _, _, frames, buffers in
            self?.render(Int(frames), UnsafeMutableAudioBufferListPointer(buffers))
            return noErr
        }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = muted ? 0 : 1
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: .mixWithOthers)
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
        running = (try? engine.start()) != nil
    }

    func setMuted(_ value: Bool) {
        muted = value
        if running { engine.mainMixerNode.outputVolume = value ? 0 : 1 }
    }

    /// Restarts after an interruption or a route change stopped the engine.
    func resume() { if running, !engine.isRunning { try? engine.start() } }

    func stop() {
        guard running else { return }
        engine.stop()
        running = false
    }

    /// `payload`: sequence, length, packet, then a copy of the packet before it.
    func receive(_ payload: Data) {
        var r = ByteReader(payload)
        guard running, let seq = try? r.u32(), let count = try? r.u16(), let current = try? r.bytes(Int(count)) else { return }
        let previous = r.rest(), gap = seqDiff(seq, expected)
        guard expected == 0 || gap >= 0 else { return }
        if expected != 0, gap >= 1, !previous.isEmpty { play(previous) }
        play(current)
        expected = seq &+ 1
    }

    private func play(_ packet: Data) {
        guard let decoder, !packet.isEmpty, let out = AVAudioPCMBuffer(pcmFormat: Self.pcm, frameCapacity: 5760) else { return }
        let input = AVAudioCompressedBuffer(format: Self.opus, packetCapacity: 1, maximumPacketSize: packet.count)
        packet.copyBytes(to: input.data.assumingMemoryBound(to: UInt8.self), count: packet.count)
        input.byteLength = UInt32(packet.count)
        input.packetCount = 1
        input.packetDescriptions?.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(packet.count))
        var fed = false, error: NSError?
        decoder.convert(to: out, error: &error) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return input
        }
        guard error == nil, out.frameLength > 0, let samples = out.floatChannelData?[0] else { return }
        if let probe = AudioProbe.onSamples { return probe(Array(UnsafeBufferPointer(start: samples, count: Int(out.frameLength) * 2))) }
        lock.sync {
            for i in 0..<Int(out.frameLength) * 2 { ring[(writeIndex + i) % ring.count] = samples[i] }
            writeIndex += Int(out.frameLength) * 2
            // The two clocks drift; jump ahead when the buffer has grown too long.
            if (writeIndex - readIndex) / 2 > Self.target * 3 { readIndex = writeIndex - Self.target * 2 }
        }
    }

    private func render(_ frames: Int, _ buffers: UnsafeMutableAudioBufferListPointer) {
        lock.sync {
            let available = (writeIndex - readIndex) / 2
            if !playing, available >= Self.target { playing = true }
            for (channel, buffer) in buffers.enumerated() {
                guard let out = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                for i in 0..<frames { out[i] = playing && i < available ? ring[(readIndex + i * 2 + min(channel, 1)) % ring.count] : 0 }
            }
            guard playing else { return }
            readIndex += min(frames, available) * 2
            if available < frames { playing = false }
        }
    }
}
