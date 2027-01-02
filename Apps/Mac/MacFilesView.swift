import KadaClientKit
import KadaCore
import SwiftUI
import UniformTypeIdentifiers

struct MacFilesView: View {
    let files: FileTransfers
    let home: String
    @Environment(\.dismiss) private var dismiss
    @State private var path = ""
    @State private var selected: Set<String> = []
    @State private var importing = false
    @State private var looked: RemoteFile?

    @State private var search = ""
    @AppStorage("fileSort") private var sort = RemoteSort.recent

    private var entries: [RemoteFile] { files.entries(in: path, matching: search, sortedBy: sort).map { RemoteFile(path: (path == "/" ? "" : path) + "/" + $0.name, entry: $0) } }
    /// Selected files, without folders.
    private var chosen: [RemoteFile] { entries.filter { selected.contains($0.id) && !$0.entry.isDirectory } }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button { go(URL(fileURLWithPath: path).deletingLastPathComponent().path) } label: { Image(systemName: "chevron.up") }.disabled(path == "/" || path.isEmpty).help("上一级")
                Menu(path.isEmpty ? "位置" : URL(fileURLWithPath: path).lastPathComponent) {
                    Button("个人") { go(home) }
                    Button("桌面") { go(home + "/Desktop") }
                    Button("下载") { go(home + "/Downloads") }
                    Button("文稿") { go(home + "/Documents") }
                }
                .fixedSize()
                if files.loading { ProgressView().controlSize(.small) }
                Picker("排序", selection: $sort) { ForEach(RemoteSort.allCases) { Text($0.rawValue).tag($0) } }.labelsHidden().fixedSize()
                TextField("在这个文件夹里找", text: $search).textFieldStyle(.roundedBorder).frame(maxWidth: 170)
                Spacer()
                Button("发送文件") { importing = true }
                Button("预览") { look() }.disabled(chosen.count != 1).help("看看选中的文件里是什么（空格键）")
                Button("下载") { downloadSelected() }.disabled(chosen.isEmpty).help("下载选中的文件")
            }
            .padding(12)
            Divider()
            if let error = files.error ?? files.listing?.error { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).padding(8) }
            List(entries, selection: $selected) { MacRemoteRow(file: $0, files: files) }
            .contextMenu(forSelectionType: String.self) { ids in
                let picked = entries.filter { ids.contains($0.id) && !$0.entry.isDirectory }
                if picked.count == 1, let file = picked.first {
                    Button("预览") { look(at: file) }
                    if let url = finished(file) {
                        Button("打开") { NSWorkspace.shared.open(url) }
                        Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    }
                }
                if !picked.isEmpty { Button("下载") { for file in picked { files.download(file) } } }
            } primaryAction: { ids in
                guard let file = entries.first(where: { ids.contains($0.id) }) else { return }
                if file.entry.isDirectory { go(file.path) } else if let url = finished(file) { NSWorkspace.shared.open(url) } else { files.download(file) }
            }
            .onKeyPress(.space) { look(); return .handled }
            .dropDestination(for: URL.self) { urls, _ in for u in urls { files.upload(u) }; return !urls.isEmpty }
            MacTransfers(files: files)
            Divider()
            HStack {
                Text("发送的文件放在对方的“下载”文件夹，下载的文件放在这台 Mac 的“下载”文件夹。").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 700, height: 520)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in for url in (try? result.get()) ?? [] { files.upload(url) } }
        .sheet(item: $looked) { file in
            VStack(spacing: 0) {
                FilePage(file: file, files: files) { NSWorkspace.shared.open($0) }
                Divider()
                HStack { Spacer(); Button("关闭") { looked = nil }.keyboardShortcut(.cancelAction) }.padding(12)
            }
            .frame(width: 560, height: 520)
            // As in the Finder, the key that opened it closes it.
            .onKeyPress(.space) { looked = nil; return .handled }
        }
        .onAppear { if path.isEmpty { go(home + "/Downloads") } }
    }

    private func downloadSelected() { for file in chosen { files.download(file) } }
    private func look() { if chosen.count == 1, let file = chosen.first { look(at: file) } }
    private func look(at file: RemoteFile) { looked = file }
    private func finished(_ file: RemoteFile) -> URL? { files.download(of: file).flatMap { $0.state == .done ? $0.local : nil } }
    private func go(_ to: String) { path = to; selected = []; search = ""; files.list(to) }
}

/// A view of its own, so that the list above isn't sorted again with every step.
private struct MacTransfers: View {
    let files: FileTransfers

    var body: some View {
        if !files.transfers.isEmpty {
            Divider()
            ScrollView {
                VStack(spacing: 10) {
                    ForEach(files.transfers) { t in
                        HStack(spacing: 10) {
                            TransferRow(transfer: t, retry: { files.retry(t.id) }, cancel: { files.cancel(t.id) })
                            if t.state == .done, t.direction == .down, let url = t.local {
                                Button("打开") { NSWorkspace.shared.open(url) }
                                Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                            }
                        }
                    }
                }
                .padding(12)
            }
            .frame(height: 150)
        }
    }
}

/// Reads the state of its file by itself, for the same reason.
private struct MacRemoteRow: View {
    let file: RemoteFile
    let files: FileTransfers

    var body: some View {
        HStack(spacing: 10) {
            FileThumbnail(file: file, files: files, side: 26)
            Text(file.entry.name).lineLimit(1).truncationMode(.middle)
            Spacer()
            if !file.entry.isDirectory { Text(bytes(file.entry.size)).foregroundStyle(.secondary).monospacedDigit() }
            Text(file.entry.modified.formatted(date: .numeric, time: .shortened)).foregroundStyle(.secondary).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7).frame(width: 140, alignment: .trailing)
            if file.entry.isDirectory { Color.clear.frame(width: 18, height: 18) } else { DownloadButton(file: file, files: files, size: 18) }
        }
    }
}
