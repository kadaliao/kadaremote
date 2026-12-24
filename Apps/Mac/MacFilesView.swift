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

    @State private var search = ""
    @AppStorage("fileSort") private var sort = RemoteSort.recent

    private var entries: [DirectoryListing.Entry] { files.entries(in: path, matching: search, sortedBy: sort) }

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
                Button("下载选中的文件") { downloadSelected() }.disabled(!entries.contains { selected.contains($0.id) && !$0.isDirectory })
            }
            .padding(12)
            Divider()
            if let error = files.error ?? files.listing?.error { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).padding(8) }
            List(entries, selection: $selected) { e in
                HStack(spacing: 10) {
                    Image(systemName: e.isDirectory ? "folder.fill" : "doc").foregroundStyle(e.isDirectory ? Color.accentColor : .secondary).frame(width: 20)
                    Text(e.name).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if !e.isDirectory { Text(ByteCountFormatter.string(fromByteCount: e.size, countStyle: .file)).foregroundStyle(.secondary).monospacedDigit() }
                    Text(e.modified.formatted(date: .numeric, time: .shortened)).foregroundStyle(.secondary).monospacedDigit().frame(width: 150, alignment: .trailing)
                }
            }
            .contextMenu(forSelectionType: String.self) { _ in Button("下载") { downloadSelected() } } primaryAction: { ids in
                guard let e = entries.first(where: { ids.contains($0.id) }) else { return }
                if e.isDirectory { go(full(e)) } else { files.download(full(e), size: e.size) }
            }
            .dropDestination(for: URL.self) { urls, _ in for u in urls { files.upload(u) }; return !urls.isEmpty }
            if !files.transfers.isEmpty {
                Divider()
                ScrollView {
                    VStack(spacing: 10) { ForEach(files.transfers) { t in TransferRow(transfer: t, retry: { files.retry(t.id) }, cancel: { files.cancel(t.id) }) } }.padding(12)
                }
                .frame(height: 150)
            }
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
        .onAppear { if path.isEmpty { go(home + "/Downloads") } }
    }

    private func full(_ e: DirectoryListing.Entry) -> String { (path == "/" ? "" : path) + "/" + e.name }
    private func downloadSelected() { for e in entries where selected.contains(e.id) && !e.isDirectory { files.download(full(e), size: e.size) } }
    private func go(_ to: String) { path = to; selected = []; search = ""; files.list(to) }
}
