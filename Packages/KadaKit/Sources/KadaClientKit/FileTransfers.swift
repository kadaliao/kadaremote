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
    public var state = State.waiting
    /// Where a finished download is, or the source of an upload.
    public var local: URL?
    /// Path on the computer.
    public var remote: String?
    public var fraction: Double { size > 0 ? min(1, Double(moved) / Double(size)) : state == .done ? 1 : 0 }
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

    public init(session: RemoteSession, store: DeviceStore, identity: DeviceIdentity, me: PeerDescription, destination: URL) {
        self.session = session
        self.store = store
        self.identity = identity
        self.me = me
        self.destination = destination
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
        for i in transfers.indices where transfers[i].state == .running || transfers[i].state == .waiting { transfers[i].state = .failed("连接断开") }
        for w in writers.values { try? w.handle.close() }
        writers = [:]
    }

    public func close() {
        for t in senders.values { t.cancel() }
        link?.close()
        link = nil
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

    // MARK: Transfers

    /// Copies a local file into the computer's Downloads folder.
    public func upload(_ url: URL, name: String? = nil) {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        let t = Transfer(id: UUID().uuidString, name: name ?? url.lastPathComponent, direction: .up, size: size, local: url)
        transfers.insert(t, at: 0)
        start(t)
    }

    public func download(_ path: String, size: Int64) {
        let t = Transfer(id: UUID().uuidString, name: URL(fileURLWithPath: path).lastPathComponent, direction: .down, size: size, remote: path)
        transfers.insert(t, at: 0)
        start(t)
    }

    private func start(_ t: Transfer) {
        Task {
            do {
                let link = try await connection()
                switch t.direction {
                case .up: link.send(.uploadBegin(FileOffer(id: t.id, name: t.name, size: t.size)))
                case .down: link.send(.downloadBegin(id: t.id, path: t.remote ?? "", offset: partialSize(t.id)))
                }
            } catch { update(t.id) { $0.state = .failed("连不上电脑的文件服务") } }
        }
    }

    /// Picks up where the failed attempt stopped.
    public func retry(_ id: String) {
        guard let t = transfers.first(where: { $0.id == id }) else { return }
        update(id) { $0.state = .waiting }
        start(t)
    }

    public func cancel(_ id: String) {
        senders.removeValue(forKey: id)?.cancel()
        link?.send(.fileFailed(id: id, message: "cancelled"))
        if let w = writers.removeValue(forKey: id) { try? w.handle.close() }
        try? FileManager.default.removeItem(at: partial(id))
        transfers.removeAll { $0.id == id }
    }

    public func clearFinished() { transfers.removeAll { $0.state == .done } }

    private func update(_ id: String, _ change: (inout Transfer) -> Void) {
        if let i = transfers.firstIndex(where: { $0.id == id }) { change(&transfers[i]) }
    }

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
        case .downloadInfo(let offer):
            do {
                let file = partial(offer.id)
                if !FileManager.default.fileExists(atPath: file.path) { FileManager.default.createFile(atPath: file.path, contents: nil) }
                let handle = try FileHandle(forWritingTo: file)
                let offset = Int64(try handle.seekToEnd())
                writers[offer.id] = (handle, file)
                update(offer.id) { $0.size = offer.size; $0.moved = offset; $0.state = .running }
            } catch { update(offer.id) { $0.state = .failed(error.localizedDescription) } }
        case .fileChunk(let id):
            guard let w = writers[id] else { return }
            do {
                try w.handle.write(contentsOf: attachment)
                update(id) { $0.moved += Int64(attachment.count) }
            } catch { update(id) { $0.state = .failed(error.localizedDescription) } }
        case .fileEnd(let id): finishDownload(id)
        case .fileDone(let id, let path): update(id) { $0.state = .done; $0.moved = $0.size; $0.remote = path }
        case .fileFailed(let id, let why):
            senders.removeValue(forKey: id)?.cancel()
            if let w = writers.removeValue(forKey: id) { try? w.handle.close() }
            update(id) { $0.state = .failed(why) }
        default: break
        }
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
            update(id) { $0.local = target; $0.moved = $0.size; $0.state = .done }
        } catch { update(id) { $0.state = .failed(error.localizedDescription) } }
    }

    private func send(_ id: String, from offset: Int64) {
        guard let link, let url = transfers.first(where: { $0.id == id })?.local else { return }
        update(id) { $0.state = .running; $0.moved = offset }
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
                    await self?.update(id) { $0.moved += Int64(data.count) }
                }
                link.send(.fileEnd(id: id))
            } catch is CancellationError {} catch {
                await self?.update(id) { $0.state = .failed(error.localizedDescription) }
            }
        }
    }
}
