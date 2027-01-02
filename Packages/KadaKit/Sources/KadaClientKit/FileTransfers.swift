import Foundation
import KadaCore
import Network
import Observation

public struct Transfer: Identifiable, Sendable, Equatable {
    public enum Direction: Sendable { case up, down }
    public enum State: Sendable, Equatable { case waiting, running, done, failed(String) }
    public let id: String
    public var name: String
    public var direction: Direction
    public var size: Int64
    public var moved: Int64 = 0
    /// Bytes per second over the last few seconds.
    public var rate = 0.0
    public var state = State.waiting
    /// Where a finished download is, or the source of an upload.
    public var local: URL?
    /// Path on the computer.
    public var remote: String?
    /// The same for all that were on their way together.
    var batch = 0
    public var fraction: Double { size > 0 ? min(1, Double(moved) / Double(size)) : state == .done ? 1 : 0 }
    public var isActive: Bool { state == .waiting || state == .running }
    /// Seconds to go; nil while nothing moves.
    public var remaining: Double? { rate > 0 ? Double(max(0, size - moved)) / rate : nil }
}

/// How fast something moves, judged by the last few seconds.
struct Pace {
    static let span = 4.0
    private var marks: [(at: Double, moved: Int64)] = []

    /// `at` is in seconds and never goes back.
    mutating func mark(_ moved: Int64, at: Double) {
        marks.append((at, moved))
        // The last mark outside the span stays: it is where the span begins.
        while marks.count > 2, marks[1].at <= at - Self.span { marks.removeFirst() }
    }

    var rate: Double {
        guard let first = marks.first, let last = marks.last, last.at - first.at >= 0.4 else { return 0 }
        return Double(last.moved - first.moved) / (last.at - first.at)
    }
}

/// Browses and copies files over a connection of its own.
@MainActor
@Observable
public final class FileTransfers {
    public private(set) var listing: DirectoryListing?
    public private(set) var loading = false
    public private(set) var transfers: [Transfer] = []
    public private(set) var error: String?

    @ObservationIgnored private let session: RemoteSession
    @ObservationIgnored private let store: DeviceStore
    @ObservationIgnored private let identity: DeviceIdentity
    @ObservationIgnored private let me: PeerDescription
    @ObservationIgnored private let destination: URL
    @ObservationIgnored private var link: ControlLink?
    @ObservationIgnored private var opening: Task<ControlLink, any Error>?
    @ObservationIgnored private var writers: [String: (handle: FileHandle, partial: URL)] = [:]
    @ObservationIgnored private var senders: [String: Task<Void, Never>] = [:]
    /// What has arrived or left so far. Shown a few times a second, not for every piece.
    @ObservationIgnored private var counts: [String: (moved: Int64, pace: Pace)] = [:]
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var asked: [String: [CheckedContinuation<Data?, Never>]] = [:]
    /// Pictures of files that were shown before. Empty ones are of files that have none.
    @ObservationIgnored private let pictures = NSCache<NSString, NSData>()

    public init(session: RemoteSession, store: DeviceStore, identity: DeviceIdentity, me: PeerDescription, destination: URL) {
        self.session = session
        self.store = store
        self.identity = identity
        self.me = me
        self.destination = destination
        pictures.totalCostLimit = 24 << 20
    }

    private func connection() async throws -> ControlLink {
        if let link { return link }
        if let opening { return try await opening.value }
        guard let endpoint = session.endpoint, let key = store.device(session.deviceID)?.key else { throw URLError(.notConnectedToInternet) }
        let task = Task { [identity, me] in
            try await ControlLink.connect(to: endpoint, identity: identity, me: me, purpose: .files, expectedKey: key) { _ in nil }
        }
        opening = task
        defer { opening = nil }
        let link = try await task.value
        self.link = link
        Task { [weak self] in
            do { for try await (message, attachment) in link.messages { self?.handle(message, attachment) } } catch {}
            self?.lost(link)
        }
        return link
    }

    private func lost(_ gone: ControlLink) {
        guard link === gone else { return }
        link = nil
        loading = false
        for t in transfers where t.isActive { fail(t.id, "连接断开") }
        for w in writers.values { try? w.handle.close() }
        writers = [:]
        let waiting = asked.values.joined()
        asked = [:]
        for w in waiting { w.resume(returning: nil) }
    }

    public func close() {
        for t in senders.values { t.cancel() }
        senders = [:]
        guard let link else { return }
        link.close()
        lost(link)
    }

    // MARK: Browsing

    public func list(_ path: String) {
        loading = true
        error = nil
        Task {
            do { try await connection().send(.listDirectory(path: path)) } catch {
                loading = false
                self.error = "连不上电脑的文件服务"
            }
        }
    }

    /// Whether the computer makes pictures of its files. Nil while it isn't connected.
    public var canPreview: Bool? { session.info.map { $0.previews == true } }

    /// A picture of what is in a file, or nil if there is none. `side` is its longest side in pixels.
    public func preview(of entry: DirectoryListing.Entry, at path: String, side: Int) async -> Data? {
        let key = "\(side) \(entry.size) \(entry.modified.timeIntervalSinceReferenceDate) \(path)" as NSString
        if let known = pictures.object(forKey: key) { return known.isEmpty ? nil : known as Data }
        guard canPreview == true, let link = try? await connection(), self.link === link else { return nil }
        let data = await withCheckedContinuation { done in
            let request = Self.request(path, side)
            let first = asked[request] == nil
            asked[request, default: []].append(done)
            if first { link.send(.requestPreview(path: path, side: side)) }
        }
        if let data { pictures.setObject(data as NSData, forKey: key, cost: data.count) }
        return data?.isEmpty == false ? data : nil
    }

    private static func request(_ path: String, _ side: Int) -> String { "\(side) \(path)" }

    // MARK: Transfers

    /// The last download of a file on the computer, unless what it brought is gone or outdated.
    public func download(of path: String, size: Int64) -> Transfer? {
        guard let t = transfers.first(where: { $0.direction == .down && $0.remote == path }) else { return nil }
        guard t.state == .done else { return t }
        return t.size == size && t.local.map { FileManager.default.fileExists(atPath: $0.path) } == true ? t : nil
    }

    /// Everything that is on its way, taken together.
    public var overall: (count: Int, fraction: Double, rate: Double, remaining: Double?)? {
        guard let batch = transfers.first(where: \.isActive)?.batch else { return nil }
        // Those of them that are done still count, or it would fall back with every one that arrives.
        let all = transfers.filter { $0.isActive || $0.state == .done && $0.batch == batch }
        let size = all.reduce(0) { $0 + $1.size }, moved = all.reduce(0) { $0 + $1.moved }, rate = all.reduce(0) { $0 + $1.rate }
        return (all.count(where: \.isActive), size > 0 ? min(1, Double(moved) / Double(size)) : 0, rate, rate > 0 ? Double(max(0, size - moved)) / rate : nil)
    }

    /// Copies a local file into the computer's Downloads folder.
    public func upload(_ url: URL, name: String? = nil) {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        let t = Transfer(id: UUID().uuidString, name: name ?? url.lastPathComponent, direction: .up, size: size, local: url, batch: batch)
        transfers.insert(t, at: 0)
        start(t)
    }

    public func download(_ path: String, size: Int64) {
        guard !transfers.contains(where: { $0.direction == .down && $0.remote == path && $0.isActive }) else { return }
        let t = Transfer(id: UUID().uuidString, name: URL(fileURLWithPath: path).lastPathComponent, direction: .down, size: size, remote: path, batch: batch)
        transfers.insert(t, at: 0)
        start(t)
    }

    /// Which batch one that starts now belongs to.
    private var batch: Int { transfers.first(where: \.isActive)?.batch ?? (transfers.map(\.batch).max() ?? 0) + 1 }

    private func start(_ t: Transfer) {
        Task {
            do {
                let link = try await connection()
                switch t.direction {
                case .up: link.send(.uploadBegin(FileOffer(id: t.id, name: t.name, size: t.size)))
                case .down: link.send(.downloadBegin(id: t.id, path: t.remote ?? "", offset: partialSize(t.id)))
                }
            } catch { fail(t.id, "连不上电脑的文件服务") }
        }
    }

    /// Picks up where the failed attempt stopped.
    public func retry(_ id: String) {
        guard let t = transfers.first(where: { $0.id == id }) else { return }
        let batch = batch
        update(id) { $0.state = .waiting; $0.batch = batch }
        start(t)
    }

    public func cancel(_ id: String) {
        senders.removeValue(forKey: id)?.cancel()
        link?.send(.fileFailed(id: id, message: "cancelled"))
        if let w = writers.removeValue(forKey: id) { try? w.handle.close() }
        counts[id] = nil
        try? FileManager.default.removeItem(at: partial(id))
        transfers.removeAll { $0.id == id }
    }

    public func clearFinished() { transfers.removeAll { $0.state == .done } }

    private func update(_ id: String, _ change: (inout Transfer) -> Void) {
        if let i = transfers.firstIndex(where: { $0.id == id }) { change(&transfers[i]) }
    }

    private func fail(_ id: String, _ why: String) {
        // The first reason counts: after a lost connection, every writer and reader fails as well.
        guard transfers.contains(where: { $0.id == id && $0.isActive }) else { return }
        let count = counts.removeValue(forKey: id)
        update(id) {
            if let count { $0.moved = count.moved }
            $0.rate = 0
            $0.state = .failed(why)
        }
    }

    private func run(_ id: String, from offset: Int64) {
        var pace = Pace()
        pace.mark(offset, at: Self.now)
        counts[id] = (offset, pace)
        update(id) { $0.moved = offset; $0.rate = 0; $0.state = .running }
        guard ticker == nil else { return }
        ticker = Task { [weak self] in
            while self?.tick() == true { try? await Task.sleep(for: .milliseconds(250)) }
            self?.ticker = nil
        }
    }

    /// Shows how far everything is. Also runs while nothing arrives, so that a standstill shows.
    private func tick() -> Bool {
        for (id, count) in counts {
            var count = count
            count.pace.mark(count.moved, at: Self.now)
            counts[id] = count
            update(id) { $0.moved = count.moved; $0.rate = count.pace.rate }
        }
        return !counts.isEmpty
    }

    private static var now: Double { ProcessInfo.processInfo.systemUptime }

    private func partial(_ id: String) -> URL { URL.temporaryDirectory.appending(path: "\(id).kadapart") }
    private func partialSize(_ id: String) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: partial(id).path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    private func handle(_ message: ControlMessage, _ attachment: Data) {
        switch message {
        case .directory(let new):
            listing = new
            loading = false
        case .uploadReady(let id, let offset): send(id, from: offset)
        case .preview(let path, let side): for w in asked.removeValue(forKey: Self.request(path, side)) ?? [] { w.resume(returning: attachment) }
        case .downloadInfo(let offer):
            // It may have been cancelled meanwhile.
            guard transfers.contains(where: { $0.id == offer.id }) else { return }
            do {
                let file = partial(offer.id)
                if !FileManager.default.fileExists(atPath: file.path) { FileManager.default.createFile(atPath: file.path, contents: nil) }
                let handle = try FileHandle(forWritingTo: file)
                let offset = Int64(try handle.seekToEnd())
                writers[offer.id] = (handle, file)
                update(offer.id) { $0.size = offer.size }
                run(offer.id, from: offset)
            } catch { fail(offer.id, error.localizedDescription) }
        case .fileChunk(let id):
            guard let w = writers[id] else { return }
            do {
                try w.handle.write(contentsOf: attachment)
                counts[id]?.moved += Int64(attachment.count)
            } catch {
                writers[id] = nil
                try? w.handle.close()
                link?.send(.fileFailed(id: id, message: "cancelled"))
                fail(id, error.localizedDescription)
            }
        case .fileEnd(let id): finishDownload(id)
        case .fileDone(let id, let path): finish(id) { $0.remote = path }
        case .fileFailed(let id, let why):
            senders.removeValue(forKey: id)?.cancel()
            if let w = writers.removeValue(forKey: id) { try? w.handle.close() }
            fail(id, why)
        default: break
        }
    }

    private func finish(_ id: String, _ change: (inout Transfer) -> Void) {
        counts[id] = nil
        update(id) { $0.moved = $0.size; $0.rate = 0; $0.state = .done; change(&$0) }
    }

    private func finishDownload(_ id: String) {
        guard let w = writers.removeValue(forKey: id), let t = transfers.first(where: { $0.id == id }) else { return }
        do {
            try w.handle.close()
            guard partialSize(id) == t.size else { throw URLError(.networkConnectionLost) }
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            let base = URL(fileURLWithPath: t.name).deletingPathExtension().lastPathComponent, ext = URL(fileURLWithPath: t.name).pathExtension
            var target = destination.appending(path: t.name), n = 2
            while FileManager.default.fileExists(atPath: target.path) {
                target = destination.appending(path: ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
                n += 1
            }
            try FileManager.default.moveItem(at: w.partial, to: target)
            finish(id) { $0.local = target }
        } catch { fail(id, error.localizedDescription) }
    }

    private func send(_ id: String, from offset: Int64) {
        guard let link, let url = transfers.first(where: { $0.id == id })?.local else { return }
        run(id, from: offset)
        senders[id] = Task.detached { [weak self] in
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                try handle.seek(toOffset: UInt64(offset))
                while let data = try handle.read(upToCount: 256 << 10), !data.isEmpty {
                    try Task.checkCancellation()
                    try await link.sendAndWait(.fileChunk(id: id), attachment: data)
                    await self?.sent(id, data.count)
                }
                link.send(.fileEnd(id: id))
            } catch is CancellationError {} catch {
                await self?.fail(id, error.localizedDescription)
            }
        }
    }

    private func sent(_ id: String, _ count: Int) { counts[id]?.moved += Int64(count) }
}
