#if os(macOS)
import CoreMedia
import KadaCore
@preconcurrency import ScreenCaptureKit

/// ScreenCaptureKit sometimes never calls back when several captures start at
/// once. Gives up waiting after `seconds` so the caller can try again.
func limited<T: Sendable>(_ seconds: Double, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    let lock = NSLock()
    nonisolated(unsafe) var answered = false
    return try await withCheckedThrowingContinuation { (done: CheckedContinuation<T, any Error>) in
        @Sendable func finish(_ result: Result<T, any Error>) {
            let first = lock.sync { () -> Bool in defer { answered = true }; return !answered }
            if first { done.resume(with: result) }
        }
        Task {
            do { finish(.success(try await body())) } catch { finish(.failure(error)) }
        }
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            finish(.failure(HostError("系统的屏幕采集服务没有响应")))
        }
    }
}

/// Runs async work one piece at a time, in order.
final class Turns: @unchecked Sendable {
    private let lock = NSLock()
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func run<T: Sendable>(_ body: @Sendable () async throws -> T) async rethrows -> T {
        await withCheckedContinuation { (go: CheckedContinuation<Void, Never>) in
            let free = lock.sync { () -> Bool in
                if busy { waiting.append(go); return false }
                busy = true
                return true
            }
            if free { go.resume() }
        }
        defer {
            let next = lock.sync { () -> CheckedContinuation<Void, Never>? in
                if waiting.isEmpty { busy = false; return nil }
                return waiting.removeFirst()
            }
            next?.resume()
        }
        return try await body()
    }
}

/// Captures one display (and system audio) with ScreenCaptureKit.
final class ScreenCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let queue: DispatchQueue
    /// Called on `queue`.
    var onFrame: ((CVPixelBuffer, _ captured: UInt64) -> Void)?
    var onAudio: ((CMSampleBuffer) -> Void)?
    var onStop: ((Error) -> Void)?

    /// The stream whose pictures count. Others may linger while they shut down.
    private let lock = NSLock()
    nonisolated(unsafe) private var _current: SCStream?
    private var current: SCStream? {
        get { lock.sync { _current } }
        set { lock.sync { _current = newValue } }
    }
    private(set) var pixelSize = CGSize.zero
    private var display: CGDirectDisplayID = 0
    var isRunning: Bool { current != nil }
    nonisolated(unsafe) private var _wanted: CGDirectDisplayID = 0
    /// Set as soon as another display is asked for; work for an older one then gives up.
    var wanted: CGDirectDisplayID {
        get { lock.sync { _wanted } }
        set { lock.sync { _wanted = newValue } }
    }

    init(queue: DispatchQueue) { self.queue = queue }

    static func encodedSize(of display: CGDirectDisplayID, maxDimension: Int) -> CGSize {
        let mode = CGDisplayCopyDisplayMode(display)
        let bounds = CGDisplayBounds(display)
        var w = Double(mode?.pixelWidth ?? Int(bounds.width)), h = Double(mode?.pixelHeight ?? Int(bounds.height))
        if maxDimension > 0, max(w, h) > Double(maxDimension) {
            let scale = Double(maxDimension) / max(w, h)
            w *= scale
            h *= scale
        }
        return CGSize(width: (w / 2).rounded() * 2, height: (h / 2).rounded() * 2)
    }

    private func configuration(_ display: CGDirectDisplayID, _ settings: StreamSettings) -> SCStreamConfiguration {
        let c = SCStreamConfiguration()
        let size = Self.encodedSize(of: display, maxDimension: settings.maxDimension)
        pixelSize = size
        c.width = Int(size.width)
        c.height = Int(size.height)
        c.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(settings.fps))
        c.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        c.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        c.colorSpaceName = CGColorSpace.sRGB
        c.showsCursor = false
        c.queueDepth = 6
        c.scalesToFit = true
        c.capturesAudio = settings.audio
        c.sampleRate = 48_000
        c.channelCount = 2
        c.excludesCurrentProcessAudio = true
        return c
    }

    private static func filter(_ display: CGDirectDisplayID, while wanted: () -> Bool = { true }) async throws -> SCContentFilter {
        // A display that was just created takes a moment to show up here.
        for attempt in 0..<20 {
            let filter = try? await limited(1.5) { () -> SCContentFilter? in
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                let covers = PrivacyShield.windows, hidden = content.windows.filter { covers.contains($0.windowID) }
                // Covers that are just coming up are waited for, or the viewer would see only them.
                guard hidden.count == covers.count || attempt > 8 else { return nil }
                return content.displays.first { $0.displayID == display }.map { SCContentFilter(display: $0, excludingWindows: hidden) }
            }
            if let filter = filter ?? nil { return filter }
            guard CGDisplayIsActive(display) != 0, wanted() else { throw HostError("显示器已经断开") }
            guard Permissions.screenRecording else { throw HostError("没有屏幕录制权限") }
            if attempt < 19 { try await Task.sleep(for: .milliseconds(100)) }
        }
        throw HostError("找不到要共享的显示器")
    }

    func start(display: CGDirectDisplayID, settings: StreamSettings) async throws {
        self.display = display
        for attempt in 1...3 {
            let stream = SCStream(filter: try await Self.filter(display, while: { self.wanted == display }), configuration: configuration(display, settings), delegate: self)
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
            current = stream
            do { return try await limited(3) { try await stream.startCapture() } } catch {
                trace("采集第 \(attempt) 次启动失败：\(error.localizedDescription)")
                current = nil
                // It may still come up late; nobody would be left to stop it then.
                Task { try? await stream.stopCapture() }
                if attempt == 3 { throw error }
            }
        }
    }

    func update(display: CGDirectDisplayID, settings: StreamSettings) async throws {
        // A stream made for one display ends with it, even if it was pointed at another.
        guard let stream = current, display == self.display else {
            // Not waited for: stopping one whose display is gone takes seconds.
            if let old = current { Task { try? await old.stopCapture() } }
            current = nil
            return try await start(display: display, settings: settings)
        }
        let filter = try await Self.filter(display, while: { self.wanted == display }), new = configuration(display, settings)
        do {
            try await limited(3) {
                try await stream.updateContentFilter(filter)
                try await stream.updateConfiguration(new)
            }
        } catch {
            // A stream that refuses the change is replaced.
            trace("采集不接受新设置，重新启动：\(error.localizedDescription)")
            await stop()
            try await start(display: display, settings: settings)
        }
    }

    func stop() async {
        let old = current
        current = nil
        if let old { try? await limited(2) { try await old.stopCapture() } }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard stream === current else { return }
        if type == .audio { onAudio?(buffer); return }
        guard type == .screen,
              let info = (CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pixels = buffer.imageBuffer else { return }
        let time = (info[.displayTime] as? UInt64).map { CMTimeGetSeconds(CMClockMakeHostTimeFromSystemUnits($0)) }
        onFrame?(pixels, time.map { UInt64($0 * 1e6) } ?? MonoClock.micros())
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        let stopped = ObjectIdentifier(stream)
        queue.async { [self] in
            guard let running = current, ObjectIdentifier(running) == stopped else { return }
            trace("采集被系统停止：\(error.localizedDescription)")
            current = nil
            onStop?(error)
        }
    }

    static func screenshot(maxWidth: Int) async throws -> Data {
        let display = CGMainDisplayID()
        let c = SCStreamConfiguration()
        let size = encodedSize(of: display, maxDimension: maxWidth)
        c.width = Int(size.width)
        c.height = Int(size.height)
        c.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: try await filter(display), configuration: c)
        guard let jpeg = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.7])
        else { throw HostError("截图失败") }
        return jpeg
    }
}
#endif
