#if os(macOS)
import Foundation
import KadaCore

/// Serves one file connection: browsing, pictures of files, uploads into Downloads, downloads.
actor FileChannel {
    private struct Upload {
        var handle: FileHandle
        var partial: URL
        var target: URL
        var size: Int64
        var received: Int64
    }

    private let link: ControlLink
    private var uploads: [String: Upload] = [:]
    private var downloads: [String: Task<Void, Never>] = [:]
    static let chunk = 256 << 10

    init(link: ControlLink) { self.link = link }

    func run() async {
        do { for try await (message, attachment) in link.messages { handle(message, attachment) } } catch {}
        for task in downloads.values { task.cancel() }
        // Partial uploads stay on disk so the viewer can resume them.
        for upload in uploads.values { try? upload.handle.close() }
    }

    private func handle(_ message: ControlMessage, _ attachment: Data) {
        switch message {
        case .listDirectory(let path): link.send(.directory(Self.list(path)))
        case .uploadBegin(let offer): begin(offer)
        case .fileChunk(let id): append(id, attachment)
        case .fileEnd(let id): finish(id)
        case .downloadBegin(let id, let path, let offset):
            downloads[id] = Task { [link] in await Self.send(id: id, path: path, offset: offset, over: link) }
        case .requestPreview(let path, let side):
            Task { [link] in link.send(.preview(path: path, side: side), attachment: await FilePicture.jpeg(of: path, side: side) ?? Data()) }
        case .fileFailed(let id, _):
            downloads.removeValue(forKey: id)?.cancel()
            if let upload = uploads.removeValue(forKey: id) {
                try? upload.handle.close()
                try? FileManager.default.removeItem(at: upload.partial)
            }
        default: break
        }
    }

    private static func list(_ path: String) -> DirectoryListing {
        let url = URL(fileURLWithPath: NSString(string: path.isEmpty ? "~" : path).expandingTildeInPath)
        do {
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .isPackageKey]
            let entries = try FileManager.default.contentsOfDirectory(at: url.resolvingSymlinksInPath(), includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles).map { item in
                // Folders are often links to another disk; describe what they lead to.
                let v = try? item.resolvingSymlinksInPath().resourceValues(forKeys: keys)
                return DirectoryListing.Entry(name: item.lastPathComponent, isDirectory: v?.isDirectory == true && v?.isPackage != true,
                                              size: Int64(v?.fileSize ?? 0), modified: v?.contentModificationDate ?? .distantPast)
            }.sorted { a, b in
                a.isDirectory == b.isDirectory ? a.name.localizedStandardCompare(b.name) == .orderedAscending : a.isDirectory
            }
            return DirectoryListing(path: url.path, entries: entries)
        } catch {
            return DirectoryListing(path: url.path, entries: [], error: error.localizedDescription)
        }
    }

    private func begin(_ offer: FileOffer) {
        do {
            // Only the last component: a viewer must not choose the folder.
            let name = URL(fileURLWithPath: offer.name).lastPathComponent
            guard !name.isEmpty, name != "/", name != "..", !name.hasPrefix(".") else { throw HostError("文件名不合法") }
            let downloads = URL.downloadsDirectory
            let safeID = offer.id.filter { $0.isLetter || $0.isNumber || $0 == "-" }
            let partial = downloads.appending(path: ".\(name).\(safeID).kadapart")
            if !FileManager.default.fileExists(atPath: partial.path) { FileManager.default.createFile(atPath: partial.path, contents: nil) }
            let handle = try FileHandle(forWritingTo: partial)
            let offset = Int64(try handle.seekToEnd())
            uploads[offer.id] = Upload(handle: handle, partial: partial, target: downloads.appending(path: name), size: offer.size, received: offset)
            link.send(.uploadReady(id: offer.id, offset: offset))
        } catch { link.send(.fileFailed(id: offer.id, message: error.localizedDescription)) }
    }

    private func append(_ id: String, _ data: Data) {
        guard var upload = uploads[id] else { return }
        do {
            guard upload.received + Int64(data.count) <= upload.size else { throw HostError("收到的数据比声明的多") }
            try upload.handle.write(contentsOf: data)
            upload.received += Int64(data.count)
            uploads[id] = upload
        } catch {
            uploads[id] = nil
            try? upload.handle.close()
            link.send(.fileFailed(id: id, message: error.localizedDescription))
        }
    }

    private func finish(_ id: String) {
        guard let upload = uploads.removeValue(forKey: id) else { return }
        do {
            try upload.handle.close()
            guard upload.received == upload.size else { throw HostError("文件不完整") }
            let target = Self.unused(upload.target)
            try FileManager.default.moveItem(at: upload.partial, to: target)
            link.send(.fileDone(id: id, path: target.path))
        } catch { link.send(.fileFailed(id: id, message: error.localizedDescription)) }
    }

    /// "a.txt", then "a 2.txt", "a 3.txt"…
    static func unused(_ url: URL) -> URL {
        var candidate = url, n = 2
        let base = url.deletingPathExtension().lastPathComponent, ext = url.pathExtension
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = url.deletingLastPathComponent().appending(path: ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            n += 1
        }
        return candidate
    }

    private static func send(id: String, path: String, offset: Int64, over link: ControlLink) async {
        do {
            let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
            defer { try? handle.close() }
            let size = Int64(try handle.seekToEnd())
            guard offset <= size else { throw HostError("断点超出文件大小") }
            try handle.seek(toOffset: UInt64(offset))
            link.send(.downloadInfo(FileOffer(id: id, name: URL(fileURLWithPath: path).lastPathComponent, size: size)))
            while let data = try handle.read(upToCount: chunk), !data.isEmpty {
                try Task.checkCancellation()
                try await link.sendAndWait(.fileChunk(id: id), attachment: data)
            }
            link.send(.fileEnd(id: id))
        } catch is CancellationError {} catch {
            link.send(.fileFailed(id: id, message: error.localizedDescription))
        }
    }
}
#endif
