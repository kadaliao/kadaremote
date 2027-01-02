import KadaClientKit
import KadaCore
import PhotosUI
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

struct FilesView: View {
    let files: FileTransfers
    let session: RemoteSession
    @Environment(\.dismiss) private var dismiss
    @State private var photos: [PhotosPickerItem] = []
    @State private var importing = false
    @State private var browsing = false
    @State private var opened: URL?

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
                TransferList(files: files, opened: $opened)
            }
            .navigationTitle("文件传输").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成") { dismiss() } }
            .navigationDestination(isPresented: $browsing) { RemoteBrowser(files: files, home: session.info?.home ?? "~", opened: $opened) { browsing = false } }
        }
        .quickLookPreview($opened)
        .background { Arrival(files: files) }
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

/// A view of its own, so that the page around it isn't drawn again with every step.
private struct TransferList: View {
    let files: FileTransfers
    @Binding var opened: URL?

    var body: some View {
        Section {
            if files.transfers.isEmpty { Text("还没有传输记录").foregroundStyle(.secondary) }
            ForEach(files.transfers) { t in
                VStack(alignment: .leading, spacing: 8) {
                    TransferRow(transfer: t, retry: { files.retry(t.id) }, cancel: { files.cancel(t.id) })
                    if t.state == .done, t.direction == .down, let url = t.local {
                        HStack(spacing: 24) {
                            Button { opened = url } label: { Label("打开", systemImage: "eye") }
                            ShareLink(item: url) { Label("分享", systemImage: "square.and.arrow.up") }
                        }
                        .buttonStyle(.borderless).font(.subheadline)
                    }
                }
            }
        } header: { HStack { Text("传输"); Spacer(); if files.transfers.contains(where: { $0.state == .done }) { Button("清除已完成") { files.clearFinished() }.font(.caption) } } } footer: {
            Text("发送的文件在电脑的“下载”文件夹里。下载的文件在“文件”App 的 KadaRemote 文件夹里。")
        }
    }
}

/// Lets the user feel that something has arrived.
private struct Arrival: View {
    let files: FileTransfers
    var body: some View { Color.clear.sensoryFeedback(.success, trigger: files.transfers.count { $0.state == .done }) { $1 > $0 } }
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
    @Binding var opened: URL?
    /// Goes back to the list of transfers.
    let showTransfers: () -> Void
    @State private var path = ""
    @State private var search = ""
    @State private var chosen: RemoteFile?
    @AppStorage("fileSort") private var sort = RemoteSort.recent

    var body: some View {
        List {
            if let error = files.error ?? files.listing?.error { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
            if path != "/", !path.isEmpty {
                Button { go(URL(fileURLWithPath: path).deletingLastPathComponent().path) } label: { Label("上一级", systemImage: "arrow.turn.left.up") }
            }
            ForEach(files.entries(in: path, matching: search, sortedBy: sort)) { e in
                let file = RemoteFile(path: (path == "/" ? "" : path) + "/" + e.name, entry: e)
                RemoteRow(file: file, files: files) { open(file) }
            }
        }
        .navigationDestination(item: $chosen) { file in
            FilePage(file: file, files: files) { opened = $0 }.navigationTitle("预览").navigationBarTitleDisplayMode(.inline)
        }
        .safeAreaInset(edge: .bottom) { Dock(files: files, open: showTransfers) }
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

    private func open(_ file: RemoteFile) {
        if file.entry.isDirectory { go(file.path) }
        else if let t = files.download(of: file), t.state == .done, let url = t.local { opened = url }
        else { chosen = file }
    }
}

/// Stands at the bottom while something is on its way. A view of its own, so that the list isn't sorted again with every step.
private struct Dock: View {
    let files: FileTransfers
    let open: () -> Void

    var body: some View {
        VStack {
            if files.overall != nil {
                Button(action: open) { TransferBar(files: files).padding(.horizontal, 16).padding(.vertical, 12).contentShape(.rect) }
                    .buttonStyle(.plain).background(.regularMaterial, in: .rect(cornerRadius: 18)).padding(.horizontal, 12).padding(.bottom, 6)
                    .accessibilityHint("查看所有传输").transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.default, value: files.overall == nil)
    }
}

/// Reads the state of its file by itself, for the same reason.
private struct RemoteRow: View {
    let file: RemoteFile
    let files: FileTransfers
    let open: () -> Void

    var body: some View {
        let t = file.entry.isDirectory ? nil : files.download(of: file)
        HStack(spacing: 12) {
            Button(action: open) {
                HStack(spacing: 12) {
                    FileThumbnail(file: file, files: files, side: 40)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(file.entry.name).foregroundStyle(Color.primary).lineLimit(2).truncationMode(.middle)
                        if let t, t.isActive || t.isFailed {
                            Text(t.detail).font(.caption).monospacedDigit().foregroundStyle(t.isFailed ? AnyShapeStyle(.red) : AnyShapeStyle(.tint)).lineLimit(1).minimumScaleFactor(0.8)
                        } else if !file.entry.isDirectory { Text(file.about).font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            if file.entry.isDirectory { Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.secondary) } else { DownloadButton(file: file, files: files) }
        }
    }
}
