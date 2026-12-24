import KadaClientKit
import KadaCore
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct FilesView: View {
    let files: FileTransfers
    let session: RemoteSession
    @Environment(\.dismiss) private var dismiss
    @State private var photos: [PhotosPickerItem] = []
    @State private var importing = false
    @State private var browsing = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 0) {
                        PhotosPicker(selection: $photos, matching: .any(of: [.images, .videos])) { ActionTile(title: "发送照片和视频", symbol: "photo.on.rectangle") }.buttonStyle(.plain)
                        Button { importing = true } label: { ActionTile(title: "发送文件", symbol: "doc.badge.arrow.up") }.buttonStyle(.plain)
                        Button { browsing = true } label: { ActionTile(title: "从电脑下载", symbol: "desktopcomputer.and.arrow.down") }.buttonStyle(.plain)
                    }
                }
                Section {
                    if files.transfers.isEmpty { Text("还没有传输记录").foregroundStyle(.secondary) }
                    ForEach(files.transfers) { t in
                        VStack(alignment: .leading, spacing: 8) {
                            TransferRow(transfer: t, retry: { files.retry(t.id) }, cancel: { files.cancel(t.id) })
                            if t.state == .done, t.direction == .down, let url = t.local { ShareLink(item: url) { Label("打开或分享", systemImage: "square.and.arrow.up") }.font(.subheadline) }
                        }
                    }
                } header: { HStack { Text("传输"); Spacer(); if files.transfers.contains(where: { $0.state == .done }) { Button("清除已完成") { files.clearFinished() }.font(.caption) } } } footer: {
                    Text("发送的文件在电脑的“下载”文件夹里。下载的文件在“文件”App 的 KadaRemote 文件夹里。")
                }
            }
            .navigationTitle("文件传输").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成") { dismiss() } }
            .navigationDestination(isPresented: $browsing) { RemoteBrowser(files: files, home: session.info?.home ?? "~") }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            for url in (try? result.get()) ?? [] { files.upload(url) }
        }
        .onChange(of: photos) { _, items in
            photos = []
            for item in items { Task { await send(item) } }
        }
    }

    private func send(_ item: PhotosPickerItem) async {
        guard let media = try? await item.loadTransferable(type: PickedMedia.self) else { return }
        files.upload(media.url)
    }
}

/// A photo or video copied out of the library as a file, so large videos never sit in memory.
private struct PickedMedia: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { try copy($0) }
        FileRepresentation(importedContentType: .image) { try copy($0) }
    }

    private static func copy(_ file: ReceivedTransferredFile) throws -> PickedMedia {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let to = folder.appending(path: file.file.lastPathComponent)
        try FileManager.default.copyItem(at: file.file, to: to)
        return PickedMedia(url: to)
    }
}

private struct RemoteBrowser: View {
    let files: FileTransfers
    let home: String
    @State private var path = ""
    @State private var search = ""
    @AppStorage("fileSort") private var sort = RemoteSort.recent

    var body: some View {
        List {
            if let error = files.error ?? files.listing?.error { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
            if path != "/", !path.isEmpty {
                Button { go(URL(fileURLWithPath: path).deletingLastPathComponent().path) } label: { Label("上一级", systemImage: "arrow.turn.left.up") }
            }
            ForEach(files.entries(in: path, matching: search, sortedBy: sort)) { e in
                Button { open(e) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: e.isDirectory ? "folder.fill" : "doc").foregroundStyle(e.isDirectory ? Color.accentColor : .secondary).frame(width: 26)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(e.name).foregroundStyle(Color.primary).lineLimit(2)
                            if !e.isDirectory { Text("\(ByteCountFormatter.string(fromByteCount: e.size, countStyle: .file))  \(e.modified.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary) }
                        }
                        Spacer()
                        Image(systemName: e.isDirectory ? "chevron.right" : "arrow.down.circle").font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .searchable(text: $search, prompt: "在这个文件夹里找")
        .overlay { if files.loading { ProgressView() } }
        .navigationTitle(URL(fileURLWithPath: path.isEmpty ? home : path).lastPathComponent)
        .toolbar {
            Menu("位置", systemImage: "folder") {
                Button("个人") { go(home) }
                Button("桌面") { go(home + "/Desktop") }
                Button("下载") { go(home + "/Downloads") }
                Button("文稿") { go(home + "/Documents") }
                Picker("排序", selection: $sort) { ForEach(RemoteSort.allCases) { Text($0.rawValue).tag($0) } }
            }
        }
        .onAppear { if path.isEmpty { go(home + "/Downloads") } }
    }

    private func go(_ to: String) {
        path = to
        search = ""
        files.list(to)
    }

    private func open(_ e: DirectoryListing.Entry) {
        let full = (path == "/" ? "" : path) + "/" + e.name
        if e.isDirectory { go(full) } else { files.download(full, size: e.size) }
    }
}
