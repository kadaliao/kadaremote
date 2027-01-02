import KadaClientKit
import KadaCore
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// A file in the folder that is shown.
struct RemoteFile: Identifiable, Hashable {
    let path: String
    let entry: DirectoryListing.Entry
    var id: String { path }

    static func == (a: RemoteFile, b: RemoteFile) -> Bool { a.path == b.path && a.entry == b.entry }
    func hash(into hasher: inout Hasher) { hasher.combine(path) }

    var type: UTType? { UTType(filenameExtension: (entry.name as NSString).pathExtension) }

    var symbol: String {
        if entry.isDirectory { return "folder.fill" }
        guard let type else { return "doc" }
        return if type.conforms(to: .image) { "photo" }
        else if type.conforms(to: .movie) { "film" }
        else if type.conforms(to: .audio) { "waveform" }
        else if type.conforms(to: .archive) || type.conforms(to: .diskImage) { "doc.zipper" }
        else if type.conforms(to: .pdf) { "doc.richtext" }
        else if type.conforms(to: .text) { "doc.text" }
        else { "doc" }
    }

    var about: String { "\(bytes(entry.size))  \(entry.modified.formatted(date: .abbreviated, time: .shortened))" }
}

func bytes(_ count: Int64) -> String { ByteCountFormatter.string(fromByteCount: count, countStyle: .file) }

enum Progressing {
    /// "2.1 MB/秒，还剩 13 秒"
    static func pace(_ rate: Double, _ remaining: Double?) -> String {
        guard rate >= 1, let remaining else { return "等待数据" }
        return "\(bytes(Int64(rate)))/秒，还剩 \(time(remaining))"
    }

    static func time(_ seconds: Double) -> String {
        let s = Int(min(seconds, 360_000).rounded(.up))
        if s < 60 { return "\(max(s, 1)) 秒" }
        if s < 3600 { return "\((s + 59) / 60) 分钟" }
        return "\(s / 3600) 小时 \(s % 3600 / 60) 分钟"
    }
}

extension Transfer {
    /// How far it is, in words.
    var detail: String {
        switch state {
        case .waiting: "等待中"
        // All of it is here, but not yet in its place.
        case .running: "\(bytes(moved)) / \(bytes(size))，\(moved >= size ? "马上就好" : Progressing.pace(rate, remaining))"
        case .done: direction == .up ? "已放到电脑的“下载”文件夹，\(bytes(size))" : "已下载，\(bytes(size))"
        case .failed(let why): why
        }
    }

    var isFailed: Bool { if case .failed = state { true } else { false } }
}

extension FileTransfers {
    func download(of file: RemoteFile) -> Transfer? { download(of: file.path, size: file.entry.size) }
    func download(_ file: RemoteFile) { download(file.path, size: file.entry.size) }

    /// Names the way to the files, and how far they are while some are on their way.
    var title: String { overall.map { "传输中 \(Int($0.fraction * 100))%" } ?? "文件传输" }
}

/// A small picture of what is in a file, or a symbol for its kind.
struct FileThumbnail: View {
    let file: RemoteFile
    let files: FileTransfers
    let side: CGFloat
    @State private var picture: CGImage?
    @Environment(\.backgroundProminence) private var behind

    /// The same for every place that shows small ones, so that they share what was loaded.
    static let pixels = 160

    var body: some View {
        ZStack {
            if let picture {
                Image(decorative: picture, scale: 1).resizable().aspectRatio(contentMode: .fill)
                    .frame(width: side, height: side).clipShape(.rect(cornerRadius: side / 7))
                    .overlay { RoundedRectangle(cornerRadius: side / 7).strokeBorder(.primary.opacity(0.12), lineWidth: 0.5) }
            } else {
                Image(systemName: file.symbol).font(.system(size: side * 0.52)).foregroundStyle(file.entry.isDirectory && behind != .increased ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            }
        }
        .frame(width: side, height: side)
        .accessibilityHidden(true)
        .task(id: file) {
            picture = nil
            guard !file.entry.isDirectory else { return }
            // Rows that only fly by while scrolling ask for nothing.
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            picture = await files.preview(of: file.entry, at: file.path, side: Self.pixels).flatMap(CGImage.decode)
        }
    }
}

extension CGImage {
    static func decode(_ data: Data) -> CGImage? {
        CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
    }
}

/// Starts a download and shows how far it is. What a tap does changes with it.
struct DownloadButton: View {
    let file: RemoteFile
    let files: FileTransfers
    var size: CGFloat = 24
    @Environment(\.backgroundProminence) private var behind

    var body: some View {
        let t = files.download(of: file)
        // In a selected row on the Mac, the accent colour is what is behind it.
        let accent = behind == .increased ? AnyShapeStyle(.white) : AnyShapeStyle(.tint)
        Group {
            switch t?.state {
            case .done: Image(systemName: "checkmark.circle.fill").resizable().foregroundStyle(.green).accessibilityLabel("已下载")
            case .waiting, .running:
                Button { files.cancel(t!.id) } label: {
                    ZStack {
                        Circle().stroke(.quaternary, lineWidth: 2.5)
                        Circle().trim(from: 0, to: max(0.03, t!.fraction)).stroke(accent, style: StrokeStyle(lineWidth: 2.5, lineCap: .round)).rotationEffect(.degrees(-90))
                            .animation(.linear(duration: 0.25), value: t!.fraction)
                        RoundedRectangle(cornerRadius: 1.5).fill(accent).frame(width: size * 0.3, height: size * 0.3)
                    }
                    .padding(1.5).contentShape(.rect)
                }
                .accessibilityLabel("取消下载").accessibilityValue("\(Int(t!.fraction * 100))%")
            case .failed: Button { files.retry(t!.id) } label: { Image(systemName: "arrow.clockwise.circle.fill").resizable().foregroundStyle(.orange) }.accessibilityLabel("重新下载")
            case nil: Button { files.download(file) } label: { Image(systemName: "arrow.down.circle").resizable().foregroundStyle(accent) }.accessibilityLabel("下载 \(file.entry.name)")
            }
        }
        .buttonStyle(.borderless)
        .frame(width: size, height: size)
    }
}

/// What is in a file on the computer, and everything that can be done with it.
struct FilePage: View {
    let file: RemoteFile
    let files: FileTransfers
    /// Shows a finished download.
    let open: (URL) -> Void
    @State private var picture: CGImage?
    @State private var looking = true

    var body: some View {
        let t = files.download(of: file)
        VStack(spacing: 20) {
            shown.frame(maxWidth: .infinity, maxHeight: .infinity)
            VStack(spacing: 5) {
                Text(file.entry.name).font(.headline).multilineTextAlignment(.center).lineLimit(3).truncationMode(.middle).textSelection(.enabled)
                Text([file.type?.localizedDescription, file.about].compactMap(\.self).joined(separator: "  ")).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            actions(t).frame(maxWidth: 420)
        }
        .padding(20)
        .task(id: file) { await look() }
        .onChange(of: t?.state) { old, new in
            #if os(iOS)
            // Whoever stayed here was waiting for it.
            if old == .running, new == .done, let url = t?.local, QLPreviewController.canPreview(url as NSURL) { open(url) }
            #endif
        }
    }

    @ViewBuilder private var shown: some View {
        if let picture {
            Image(decorative: picture, scale: 1).resizable().aspectRatio(contentMode: .fit)
                .clipShape(.rect(cornerRadius: 10)).shadow(color: .black.opacity(0.18), radius: 10, y: 3)
                .accessibilityLabel("预览").accessibilityAddTraits(.isImage)
        } else {
            VStack(spacing: 14) {
                Image(systemName: file.symbol).font(.system(size: 64, weight: .light)).foregroundStyle(.secondary)
                if looking { ProgressView() } else {
                    Text(files.canPreview == false ? "电脑上的 KadaRemote 更新后，这里能看到文件的内容。" : "这个文件没有预览图，下载后可以打开。")
                        .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
            }
        }
    }

    @ViewBuilder private func actions(_ t: Transfer?) -> some View {
        switch t?.state {
        case .waiting, .running:
            VStack(spacing: 8) {
                ProgressView(value: t!.fraction).progressViewStyle(.linear).animation(.linear(duration: 0.25), value: t!.fraction)
                HStack {
                    Text(t!.detail).font(.footnote).monospacedDigit().foregroundStyle(.secondary)
                    Spacer()
                    Button("取消") { files.cancel(t!.id) }.buttonStyle(.borderless)
                }
            }
        case .done:
            HStack(spacing: 12) {
                if let url = t!.local {
                    Button { open(url) } label: { wide("打开", "eye") }.buttonStyle(.borderedProminent)
                    #if os(iOS)
                    ShareLink(item: url) { Label("分享", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity) }.buttonStyle(.bordered)
                    #else
                    Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: { Label("在访达中显示", systemImage: "folder").frame(maxWidth: .infinity) }
                    #endif
                }
            }
            .controlSize(.large)
        case .failed(let why):
            VStack(spacing: 10) {
                Text("没有下载完：\(why)").font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center)
                Button { files.retry(t!.id) } label: { wide("继续下载", "arrow.clockwise") }.buttonStyle(.borderedProminent).controlSize(.large)
            }
        case nil:
            Button { files.download(file) } label: { wide("下载", "arrow.down") }.buttonStyle(.borderedProminent).controlSize(.large)
        }
    }

    private func wide(_ title: String, _ symbol: String) -> some View { Label(title, systemImage: symbol).frame(maxWidth: .infinity) }

    private func look() async {
        picture = nil
        looking = true
        // The small one may be here already and stands in for the large one.
        picture = await files.preview(of: file.entry, at: file.path, side: FileThumbnail.pixels).flatMap(CGImage.decode)
        if let large = await files.preview(of: file.entry, at: file.path, side: 1400).flatMap(CGImage.decode) { picture = large }
        looking = false
    }
}

/// Leads to the files. A view of its own, so that the page around it isn't drawn again with every step.
struct FilesTile: View {
    let files: FileTransfers?
    let open: () -> Void

    var body: some View {
        Button(action: open) { ActionTile(title: files?.title ?? "文件传输", symbol: "folder", active: files?.overall != nil) }.buttonStyle(.plain)
    }
}

/// Everything that is on its way, in one line.
struct TransferBar: View {
    let files: FileTransfers

    var body: some View {
        if let all = files.overall {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(title(all.count)).font(.subheadline.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 12)
                    Text("\(Int(all.fraction * 100))%").font(.subheadline.weight(.medium))
                }
                ProgressView(value: all.fraction).progressViewStyle(.linear).animation(.linear(duration: 0.25), value: all.fraction)
                Text(Progressing.pace(all.rate, all.remaining)).font(.caption).foregroundStyle(.secondary)
            }
            .monospacedDigit()
            .accessibilityElement(children: .combine)
        }
    }

    private func title(_ count: Int) -> String {
        guard count == 1, let t = files.transfers.first(where: \.isActive) else { return "正在传输 \(count) 个文件" }
        return (t.direction == .up ? "正在发送 " : "正在下载 ") + t.name
    }
}
